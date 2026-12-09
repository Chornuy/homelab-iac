# MongoDB 8.0 replica set (Terraform + Packer)

The MongoDB stack builds a Proxmox template with Packer
(`packer/mongodb_ubuntu`) and provisions a 3-node replica set with Terraform
(`terraform/stacks/mongodb`).

## Bootstrap contract

`cloud-init` renders `/etc/mongo-bootstrap.env` (mode `0600`) and drops
`mongo-bootstrap.sh` + `mongo-bootstrap.service` on each node. The unit starts
once; the script is safe to re-run.

**The env file is parsed, never sourced:** `IFS='=' read -r key value` splits on
the first `=`, so passwords/key material may contain `=`, `;`, spaces, etc.
No shell quoting is added in `main.tf` — quotes would become literal value
characters. The file is shredded on success.

## Keyfile format (important)

`CLUSTER_KEY_B64` from Terraform is a base64 **string**. The bootstrap writes it
to `/var/lib/mongodb/pve-cluster-keyfile` as text — it must **not** be decoded
with `base64 -d`. MongoDB parses the keyfile contents as base64; raw decoded
bytes make `mongod` exit with `invalid char in key file` / `Unable to acquire
security key[s]`.

Expected: mode `0400`, owner `mongodb:mongodb`, content matching
`^[A-Za-z0-9+/=]+$` (no whitespace).

## Two-phase authentication

MongoDB treats `security.keyFile` as authorization being enabled. Therefore the
initial config has **no** `security:` block:

1. `mongod` starts on all nodes without auth.
2. The seed node (`mongo_seed_node`) waits for all members, runs `rs.initiate`,
   elects a PRIMARY, and creates/updates the admin and `clusterMonitor` users.
3. The bootstrap appends `security.keyFile` + `authorization: "enabled"` to
   `/etc/mongod.conf`, restarts `mongod`, and writes
   `/var/lib/mongodb/.bootstrap_auth_done`.
4. Re-runs use authenticated `mongosh` and keep the runtime config.

Do not put `security:` back into `mongod.conf.tpl`; the bootstrap owns it.

## Exporter and log shipping

- `mongodb_exporter` is installed in the image. The bootstrap writes
  `/etc/default/mongodb_exporter` (mode `0640`, `root:mongodb_exporter`) and a
  systemd drop-in passing `--mongodb.uri`; the exporter authenticates as the
  dedicated monitoring user (`clusterMonitor`, `read` on `local`).
- Grafana Alloy is installed but disabled unless `mongo_loki_url` is set. When
  set, the bootstrap renders `/etc/alloy/config.alloy` to ship
  `/var/log/mongodb/mongod.log` to Loki.

## Proxmox firewall

The MongoDB stack owns the Proxmox firewall configuration in Terraform via the
`bpg/proxmox` provider. The VM NIC firewall flag is enabled by the shared
`proxmox-vm` module only for MongoDB nodes; the K8s stack leaves it disabled.

Rules are cluster-scoped but matched by the MongoDB IPs, so they do not depend
on VM IDs:

| Port | Source | Purpose |
| --- | --- | --- |
| `22/tcp` | `mongo_admin_cidrs` | SSH/Ansible access; must be non-empty |
| `27017/tcp` | MongoDB peer IPs | replica-set replication |
| `27017/tcp` | `mongo_db_client_cidrs` | optional `mongosh`/Compass access |
| `9216/tcp` | `prometheus_cidrs` | Prometheus exporter scraping |

The VM firewall uses `input_policy = "DROP"` and `output_policy = "ACCEPT"`.
Set `mongo_admin_cidrs` before applying; a precondition blocks the apply if it
is empty so the nodes cannot be locked out of SSH.

The Proxmox API token needs firewall privileges (`Sys.Audit` and `Sys.Modify`).

## Verification

```bash
systemctl status mongod mongo-bootstrap mongodb_exporter
test -f /etc/mongodb/bootstrap.done && echo bootstrap-ok
mongosh --quiet --host 127.0.0.1 --username siteAdmin \
  --password "$MONGO_ROOT_PASSWORD" --authenticationDatabase admin \
  --eval 'rs.status().ok'
```

The replica-set keyfile and root password are still rendered into user-data and
Terraform state; OpenBao-at-boot is the intended follow-up.
