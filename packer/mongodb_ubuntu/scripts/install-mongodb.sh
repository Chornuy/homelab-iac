#!/bin/bash
set -euo pipefail

# Installs MongoDB 8.0 and observability agents into the image. Runtime
# configuration (keyfile, users, replica set, exporter credentials, log
# shipping endpoint) is applied on first boot by mongo-bootstrap.service,
# which is delivered and started by cloud-init/Terraform.

MONGODB_EXPORTER_VERSION="0.44.0"
ALLOY_VERSION="1.12.0"

echo "=== Updating system packages ==="
sudo apt-get update -y
sudo apt-get install -y --no-install-recommends \
  ca-certificates curl gnupg jq lsb-release unzip xfsprogs parted

echo "=== Installing MongoDB 8.0 ==="
# MongoDB publishes packages per Ubuntu LTS. If/when a dedicated 26.04 repo is
# unavailable, the noble (24.04) repo is the documented fallback; verify during
# image build and adjust if MongoDB publishes a 26.04-specific repository.
. /etc/os-release
MONGO_REPO_CODENAME="${VERSION_CODENAME:-noble}"
case "$MONGO_REPO_CODENAME" in
  noble|jammy) ;;
  *) MONGO_REPO_CODENAME="noble" ;;
esac

curl -fsSL https://www.mongodb.org/static/pgp/server-8.0.asc |
  sudo gpg --dearmor --yes -o /usr/share/keyrings/mongodb-server-8.0.gpg

echo "deb [ arch=amd64,arm64 signed-by=/usr/share/keyrings/mongodb-server-8.0.gpg ] https://repo.mongodb.org/apt/ubuntu ${MONGO_REPO_CODENAME}/mongodb-org/8.0 multiverse" |
  sudo tee /etc/apt/sources.list.d/mongodb-org-8.0.list >/dev/null

sudo apt-get update -y
sudo apt-get install -y mongodb-org

echo "=== Disable Transparent HugePages (THP) for MongoDB ==="
sudo tee /etc/systemd/system/disable-thp.service >/dev/null <<'EOF'
[Unit]
Description=Disable Transparent Huge Pages (THP) for MongoDB
DefaultDependencies=no
After=sysinit.target local-fs.target
Before=mongod.service

[Service]
Type=oneshot
ExecStart=/bin/sh -c 'echo never > /sys/kernel/mm/transparent_hugepage/enabled && echo never > /sys/kernel/mm/transparent_hugepage/defrag'

[Install]
WantedBy=basic.target
EOF

echo "=== Installing Percona MongoDB Exporter ==="
EXPORTER_ARCHIVE="mongodb_exporter-${MONGODB_EXPORTER_VERSION}.linux-amd64.tar.gz"
curl -fsSL "https://github.com/percona/mongodb_exporter/releases/download/v${MONGODB_EXPORTER_VERSION}/${EXPORTER_ARCHIVE}" \
  -o "/tmp/${EXPORTER_ARCHIVE}"
tar -xzf "/tmp/${EXPORTER_ARCHIVE}" -C /tmp
sudo install -m 0755 "/tmp/mongodb_exporter-${MONGODB_EXPORTER_VERSION}.linux-amd64/mongodb_exporter" /usr/local/bin/mongodb_exporter
rm -rf "/tmp/${EXPORTER_ARCHIVE}" "/tmp/mongodb_exporter-${MONGODB_EXPORTER_VERSION}.linux-amd64"
sudo useradd --system --no-create-home --shell /usr/sbin/nologin mongodb_exporter 2>/dev/null || true

sudo tee /etc/systemd/system/mongodb_exporter.service >/dev/null <<'EOF'
[Unit]
Description=Prometheus MongoDB Exporter
After=network-online.target mongod.service
Wants=network-online.target

[Service]
User=mongodb_exporter
Group=mongodb_exporter
Type=simple
EnvironmentFile=-/etc/default/mongodb_exporter
ExecStart=/usr/local/bin/mongodb_exporter --collect-all --mongodb.uri=${MONGODB_URI}
Restart=on-failure
RestartSec=10s

[Install]
WantedBy=multi-user.target
EOF

# Placeholder; mongo-bootstrap.sh writes a real URI (with monitoring creds)
# when the replica set is initialized. Leaving it absent keeps the unit from
# starting successfully until bootstrap configures it.
sudo rm -f /etc/default/mongodb_exporter

echo "=== Installing Grafana Alloy (log shipping agent) ==="
ALLOY_ARCHIVE="alloy-linux-amd64.zip"
curl -fsSL "https://github.com/grafana/alloy/releases/download/v${ALLOY_VERSION}/${ALLOY_ARCHIVE}" \
  -o "/tmp/${ALLOY_ARCHIVE}"
unzip -q -o "/tmp/${ALLOY_ARCHIVE}" -d /tmp
sudo install -m 0755 /tmp/alloy-linux-amd64 /usr/local/bin/alloy
rm -rf "/tmp/${ALLOY_ARCHIVE}" /tmp/alloy-linux-amd64

sudo mkdir -p /etc/alloy
sudo tee /etc/alloy/config.alloy >/dev/null <<'EOF'
// Placeholder config. mongo-bootstrap.sh renders a real config (including the
// Loki endpoint) when LOKI_URL is provided; otherwise the alloy service stays
// disabled.
logging {
  level = "info"
}
EOF

sudo tee /etc/systemd/system/alloy.service >/dev/null <<'EOF'
[Unit]
Description=Grafana Alloy
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/alloy run /etc/alloy/config.alloy
Restart=on-failure
RestartSec=10s

[Install]
WantedBy=multi-user.target
EOF

echo "=== Preparing bootstrap handoff ==="
sudo systemctl daemon-reload
sudo systemctl enable disable-thp.service
# Runtime enable/start is owned by mongo-bootstrap.service (cloud-init).
sudo systemctl disable mongod.service || true
sudo systemctl disable mongodb_exporter.service || true
sudo systemctl disable alloy.service || true

# Ensure mongod can read its log path after cloud-init/bootstrap manages it.
sudo install -d -o mongodb -g mongodb -m 0755 /var/log/mongodb
sudo install -d -o mongodb -g mongodb -m 0750 /var/lib/mongodb

echo "=== MongoDB image preparation complete ==="
