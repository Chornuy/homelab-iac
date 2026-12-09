#!/usr/bin/env bash
# First-boot MongoDB bootstrap, driven by cloud-init.
#
# Inputs are read from /etc/mongo-bootstrap.env (written by cloud-init, 0600).
# Steps are guarded so re-runs are safe: disk/keyfile/config are reconciled,
# replica set initialization and user creation are idempotent, and a completed
# node records /etc/mongodb/bootstrap.done.
#
# Managed by Terraform (terraform/stacks/mongodb/files). Do not edit on the node.
set -euo pipefail
umask 077

export HOME="${HOME:-/root}"

ENV_FILE=/etc/mongo-bootstrap.env
DONE_FILE=/etc/mongodb/bootstrap.done
AUTH_MARKER=/var/lib/mongodb/.bootstrap_auth_done
MONGO_CONF_SRC=/opt/mongodb/mongod.conf
MONGO_CONF=/etc/mongod.conf
KEYFILE=/var/lib/mongodb/pve-cluster-keyfile
MONGO_PORT=27017

log() { printf '[mongo-bootstrap] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

[ -r "$ENV_FILE" ] || die "$ENV_FILE missing (did cloud-init finish?)"

# Never source this file: values may contain '=', ';', spaces, or shell chars.
# Parse KEY=value lines, splitting on the first '=' only.
while IFS='=' read -r key value || [ -n "$key" ]; do
  case "$key" in '' | '#'*) continue ;; esac
  export "$key=$value"
done <"$ENV_FILE"

: "${NODE_NAME:?}" "${NODE_IP:?}" "${SEED_NODE_NAME:?}" "${SEED_NODE_IP:?}"
: "${REPLICA_SET_NAME:?}" "${RS_MEMBERS:?}"
: "${MONGO_ADMIN_USER:?}" "${MONGO_ADMIN_PASSWORD:?}"
: "${MONGO_MONITOR_USER:?}" "${MONGO_MONITOR_PASSWORD:?}"
: "${CLUSTER_KEY_B64:?}"
EXPORTER_PORT="${EXPORTER_PORT:-9216}"
LOKI_URL="${LOKI_URL:-}"

# Return 0 when the runtime auth/keyFile phase has completed (or a previous
# run left the runtime config in place). Re-runs must use authenticated mongosh.
auth_is_enabled() {
  [ -f "$AUTH_MARKER" ] && grep -q '^  authorization:[[:space:]]*"enabled"' "$MONGO_CONF" 2>/dev/null
}

mongosh_local() {
  # Unauthenticated connection (only valid during the bootstrap phase).
  mongosh --quiet --norc --host 127.0.0.1 --port "$MONGO_PORT" "$@"
}

mongosh_admin() {
  # Authenticated admin connection for runtime/re-run checks.
  mongosh --quiet --norc --host 127.0.0.1 --port "$MONGO_PORT" \
    --username "$MONGO_ADMIN_USER" --password "$MONGO_ADMIN_PASSWORD" \
    --authenticationDatabase admin "$@"
}

run_mongosh() {
  if auth_is_enabled; then
    mongosh_admin "$@"
  else
    mongosh_local "$@"
  fi
}

wait_for_local_mongod() {
  local tries=${1:-60} i
  for i in $(seq 1 "$tries"); do
    if run_mongosh --eval 'db.adminCommand({ping:1}).ok' >/dev/null 2>&1; then
      return 0
    fi
    log "waiting for local mongod (${i}/${tries})"
    sleep 5
  done
  return 1
}

prepare_data_disk() {
  # Idempotent data disk prep for /dev/sdb mounted at /var/lib/mongodb.
  # Never reformats an existing filesystem/partition.
  local i
  for i in $(seq 1 60); do
    [ -b /dev/sdb ] && break
    log "waiting for /dev/sdb (${i}/60)"
    sleep 1
  done
  [ -b /dev/sdb ] || die "/dev/sdb not present; MongoDB requires a dedicated data disk"

  if ! blkid -p /dev/sdb1 >/dev/null 2>&1; then
    log "partitioning and formatting /dev/sdb"
    parted -s /dev/sdb mklabel gpt
    parted -s -a optimal /dev/sdb mkpart primary xfs 0% 100%
    partprobe /dev/sdb >/dev/null 2>&1 || true
    udevadm settle >/dev/null 2>&1 || true
    mkfs.xfs -f /dev/sdb1
  else
    log "/dev/sdb1 already formatted, skipping partition/format"
  fi

  install -d -m 0750 /var/lib/mongodb
  if ! grep -qE '^[^#[:space:]]+[[:space:]]+/var/lib/mongodb[[:space:]]' /etc/fstab; then
    echo '/dev/sdb1 /var/lib/mongodb xfs defaults,noatime 0 0' >> /etc/fstab
  fi
  mountpoint -q /var/lib/mongodb || mount /var/lib/mongodb
  chown -R mongodb:mongodb /var/lib/mongodb
}

write_keyfile() {
  install -d -m 0750 -o mongodb -g mongodb /var/lib/mongodb
  # MongoDB keyfiles must contain base64 *text*, not decoded binary.
  printf '%s' "$CLUSTER_KEY_B64" > "$KEYFILE"
  chown mongodb:mongodb "$KEYFILE"
  chmod 0400 "$KEYFILE"
}

# mode: bootstrap (no security/auth yet) | runtime (keyFile + authorization)
write_mongod_conf() {
  local mode=${1:-bootstrap}
  [ -f "$MONGO_CONF_SRC" ] || die "$MONGO_CONF_SRC missing"
  install -m 0644 "$MONGO_CONF_SRC" "$MONGO_CONF"

  # Strip any security block from the rendered source just in case the template
  # was changed; the bootstrap owns security configuration entirely.
  sed -i '/^security:/,$d' "$MONGO_CONF" || true

  if [ "$mode" = runtime ]; then
    cat >> "$MONGO_CONF" <<EOF
security:
  keyFile: ${KEYFILE}
  authorization: "enabled"
EOF
  fi

  install -d -o mongodb -g mongodb -m 0755 /var/log/mongodb
  chown root:root "$MONGO_CONF"
}

start_mongod() {
  systemctl daemon-reload
  systemctl enable mongod.service
  systemctl restart mongod.service
  wait_for_local_mongod 60 || die "local mongod did not become ready"
}

rs_is_initialized() {
  run_mongosh --eval 'try{quit(rs.status().ok?0:1)}catch(e){quit(1)}' >/dev/null 2>&1
}

primary_host() {
  # Ask the local node who the primary is. Works even when this node is a
  # SECONDARY, which matters when the configured seed was not elected primary.
  run_mongosh --eval 'try{const h=db.hello(); print(h.primary||"")}catch(e){print("")}' 2>/dev/null | tail -1
}

wait_for_primary() {
  local tries=${1:-90} i primary
  for i in $(seq 1 "$tries"); do
    primary="$(primary_host)"
    if [ -n "$primary" ]; then
      log "primary is elected: ${primary}"
      printf '%s\n' "$primary"
      return 0
    fi
    log "waiting for PRIMARY election (${i}/${tries})"
    sleep 5
  done
  return 1
}

wait_for_replica_set_users() {
  # Joiners must not enable authorization before the seed has created users
  # and those users have replicated. Check both locally: rs.status() proves the
  # RS config arrived, and an authenticated ping proves the user store arrived.
  # This node still runs without auth, so mongosh_admin can validate the
  # replicated credentials before we switch the local server into auth mode.
  local tries=${1:-360} i
  for i in $(seq 1 "$tries"); do
    if mongosh_local --eval 'try{quit(rs.status().ok?0:1)}catch(e){quit(1)}' >/dev/null 2>&1 \
      && mongosh_admin --eval 'db.adminCommand({ping:1}).ok' >/dev/null 2>&1; then
      log "replica config and admin user available on ${NODE_NAME}"
      return 0
    fi
    log "waiting for replica config/admin user on ${NODE_NAME} (${i}/${tries})"
    sleep 5
  done
  return 1
}

wait_for_all_members_healthy() {
  # The seed must be the LAST node to enable auth. A member with keyFile
  # requires authenticated replication from its peers; if the primary switches
  # on auth while joiners are still down/unconfigured, those joiners can never
  # sync the users. This gate runs *after* rs.initiate/user creation, so it
  # cannot reproduce the original "seed never initialized" failure.
  local tries=${1:-360} i result
  for i in $(seq 1 "$tries"); do
    result="$(run_mongosh --eval '
      try {
        const bad = rs.status().members.filter(m => m.state !== 1 && m.state !== 2);
        print(bad.length === 0 ? "ok" : "waiting");
      } catch (e) { print("waiting"); }
    ' 2>/dev/null | tail -1)"
    [ "$result" = "ok" ] && return 0
    log "waiting for all replica set members to be healthy (${i}/${tries})"
    sleep 5
  done
  return 1
}

build_rs_members_js() {
  # RS_MEMBERS format: name=ip:port,name=ip:port,... in deterministic order.
  local IFS=',' entry name host id=0 out=""
  for entry in $RS_MEMBERS; do
    name="${entry%%=*}"
    host="${entry#*=}"
    [ -n "$name" ] && [ -n "$host" ] || continue
    [ -n "$out" ] && out+=","
    out+="{ _id: ${id}, host: \"${host}\" }"
    id=$((id + 1))
  done
  printf '%s' "$out"
}

init_replica_set() {
  [ "$NODE_NAME" = "$SEED_NODE_NAME" ] || return 0

  # MongoDB's rs.initiate() runs its own quorum check and requires every
  # proposed member to respond, so it fails while joiners are still booting.
  # Retry the initiate call itself (not a pre-gate before it) until it works.
  if rs_is_initialized; then
    log "replica set already initialized"
    return 0
  fi

  local tries=${1:-240} i out members
  members="$(build_rs_members_js)"
  for i in $(seq 1 "$tries"); do
    if rs_is_initialized; then
      log "replica set already initialized"
      return 0
    fi
    if out="$(run_mongosh --eval "rs.initiate({_id: \"${REPLICA_SET_NAME}\", members: [${members}]})" 2>&1)"; then
      log "replica set initiated"
      return 0
    fi
    if printf '%s' "$out" | grep -qi 'already initialized'; then
      log "replica set already initialized"
      return 0
    fi
    if [ "$i" -eq 1 ] || [ $((i % 12)) -eq 0 ]; then
      log "rs.initiate attempt ${i}/${tries} failed: $(printf '%s' "$out" | tail -1)"
    fi
    sleep 5
  done
  die "could not initiate replica set after ${tries} attempts"
}

js_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'
}

ensure_users() {
  [ "$NODE_NAME" = "$SEED_NODE_NAME" ] || return 0
  # A 3-member set needs a quorum to elect a primary. Joiners can boot minutes
  # later, so wait long enough instead of failing before users are created.
  # Connect to the elected primary (not necessarily this seed node).
  local primary
  primary="$(wait_for_primary 180)" || die "PRIMARY required to ensure users"

  local admin_u admin_p mon_u mon_p
  admin_u="$(js_escape "$MONGO_ADMIN_USER")"
  admin_p="$(js_escape "$MONGO_ADMIN_PASSWORD")"
  mon_u="$(js_escape "$MONGO_MONITOR_USER")"
  mon_p="$(js_escape "$MONGO_MONITOR_PASSWORD")"

  local -a mongo_cmd
  if auth_is_enabled; then
    mongo_cmd=(mongosh --quiet --norc --host "$primary" --username "$MONGO_ADMIN_USER" --password "$MONGO_ADMIN_PASSWORD" --authenticationDatabase admin)
  else
    mongo_cmd=(mongosh --quiet --norc --host "$primary")
  fi

  log "ensuring admin and monitoring users on ${primary}"
  "${mongo_cmd[@]}" admin <<MONGOSH
(function() {
  const adminUser = "${admin_u}";
  const adminPwd = "${admin_p}";
  const monUser = "${mon_u}";
  const monPwd = "${mon_p}";

  if (db.getUser(adminUser) == null) {
    db.createUser({
      user: adminUser, pwd: adminPwd,
      roles: [
        { role: "userAdminAnyDatabase", db: "admin" },
        { role: "readWriteAnyDatabase", db: "admin" },
        { role: "dbAdminAnyDatabase",   db: "admin" },
        { role: "clusterAdmin",         db: "admin" }
      ]
    });
  } else {
    db.updateUser(adminUser, { pwd: adminPwd });
  }

  if (db.getUser(monUser) == null) {
    db.createUser({
      user: monUser, pwd: monPwd,
      roles: [
        { role: "clusterMonitor", db: "admin" },
        { role: "read", db: "local" }
      ]
    });
  } else {
    db.updateUser(monUser, { pwd: monPwd });
  }
})();
MONGOSH
}

enable_authorization() {
  if auth_is_enabled; then
    log "authorization already enabled"
    return 0
  fi
  log "enabling MongoDB authorization with keyFile"
  write_mongod_conf runtime
  systemctl restart mongod.service
  # The server now requires auth, but auth_is_enabled() is still false until
  # the marker below is written. Verify with the admin user explicitly.
  local i
  for i in $(seq 1 60); do
    if mongosh_admin --eval 'db.adminCommand({ping:1}).ok' >/dev/null 2>&1; then
      break
    fi
    [ "$i" -eq 60 ] && die "mongod did not restart with authorization"
    log "waiting for authenticated mongod (${i}/60)"
    sleep 5
  done
  install -d -m 0750 -o mongodb -g mongodb "$(dirname "$AUTH_MARKER")"
  date -u +%FT%TZ > "$AUTH_MARKER"
  chown mongodb:mongodb "$AUTH_MARKER"
}

configure_exporter() {
  # The baked unit calls mongodb_exporter with --collect-all but no URI, so
  # write a drop-in that passes the credentials from a root-readable env file.
  local mon_u mon_p uri
  mon_u="$(printf '%s' "$MONGO_MONITOR_USER" | jq -sRr @uri)"
  mon_p="$(printf '%s' "$MONGO_MONITOR_PASSWORD" | jq -sRr @uri)"
  uri="mongodb://${mon_u}:${mon_p}@127.0.0.1:${MONGO_PORT}/admin?authSource=admin"
  printf 'MONGODB_URI=%s\n' "$uri" > /etc/default/mongodb_exporter
  chown root:mongodb_exporter /etc/default/mongodb_exporter 2>/dev/null || chown root:root /etc/default/mongodb_exporter
  chmod 0640 /etc/default/mongodb_exporter
  install -d -m 0755 /etc/systemd/system/mongodb_exporter.service.d
  cat > /etc/systemd/system/mongodb_exporter.service.d/10-uri.conf <<'EOF'
[Service]
EnvironmentFile=/etc/default/mongodb_exporter
ExecStart=
ExecStart=/usr/local/bin/mongodb_exporter --collect-all --mongodb.uri=${MONGODB_URI}
EOF
  systemctl daemon-reload
  systemctl enable --now mongodb_exporter.service || log "WARN: failed to start mongodb_exporter"
}

configure_alloy() {
  if [ -z "$LOKI_URL" ]; then
    log "LOKI_URL not set; leaving alloy disabled (log shipping not configured)"
    systemctl disable --now alloy.service >/dev/null 2>&1 || true
    return 0
  fi

  cat > /etc/alloy/config.alloy <<ALLOY
logging {
  level = "info"
}

local.file_match "mongodb" {
  path_targets = [{
    __path__ = "/var/log/mongodb/mongod.log",
    job      = "mongodb",
    host     = "${NODE_NAME}",
    instance = "${NODE_IP}",
  }]
}

loki.source.file "mongodb" {
  targets    = local.file_match.mongodb.targets
  forward_to = [loki.write.default.receiver]
}

loki.write "default" {
  endpoint {
    url = "${LOKI_URL}"
  }
}
ALLOY
  systemctl enable --now alloy.service || log "WARN: failed to start alloy"
}

# --- main ---
prepare_data_disk
write_keyfile

if auth_is_enabled; then
  log "runtime auth already configured; keeping runtime config"
  write_mongod_conf runtime
else
  # Initial bring-up WITHOUT security/keyFile so the seed can initiate the RS
  # and create users. keyFile must not be present here: in MongoDB it implies
  # authorization and would block unauthenticated setup.
  write_mongod_conf bootstrap
fi
start_mongod

if ! auth_is_enabled; then
  if [ "$NODE_NAME" = "$SEED_NODE_NAME" ]; then
    # Seed: initiate the set, create users, wait for all peers to join/sync,
    # then turn on auth last so replication never breaks on a mixed-auth set.
    init_replica_set
    ensure_users
    wait_for_all_members_healthy 360 || die "not all replica set members became healthy; refusing to enable auth early"
    enable_authorization
  else
    # Joiners: never enable auth before users exist. Wait until the RS config
    # and the seed-created admin user have replicated, then enable locally.
    wait_for_replica_set_users 360 || die "admin user did not replicate to ${NODE_NAME}; leaving authorization disabled"
    enable_authorization
  fi
fi

configure_exporter
configure_alloy

install -d -m 0755 /etc/mongodb
date -u +%FT%TZ > "$DONE_FILE"
log "bootstrap complete"

# Contains credentials; remove after successful bootstrap.
shred -u "$ENV_FILE" 2>/dev/null || rm -f "$ENV_FILE"
rm -f /var/lib/cloud/instance/user-data.txt /var/lib/cloud/instance/cloud-config.txt 2>/dev/null || true
