token_id      = ""
token_secret  = ""
proxmox_host  = ""
template_name = "mongo-8-ubuntu2604-template"

mongo_seed_node     = "mongo-node-0"
mongo_root_user     = "siteAdmin"
mongo_root_password = ""

# Dedicated least-privilege user for mongodb_exporter (clusterMonitor).
mongo_monitor_user     = "mongodb_exporter"
mongo_monitor_password = ""

# Optional: set when Loki is deployed to enable Grafana Alloy log shipping.
# mongo_loki_url = "http://192.168.0.236:3100/loki/api/v1/push"

# Firewall sources. mongo_admin_cidrs is required before enabling the firewall.
# mongo_admin_cidrs     = ["192.168.0.0/24"]
# mongo_db_client_cidrs = []
# prometheus_cidrs      = ["192.168.0.236/32"]

# Override cluster shape here if needed.
# mongo_nodes = {
#   "mongo-node-0" = { ip = "192.168.20.100/24", cpu = 2, ram = 4096, deploy_host = "proxmox-pve-node-1", network_id = 0 }
#   "mongo-node-1" = { ip = "192.168.20.101/24", cpu = 2, ram = 4096, deploy_host = "proxmox-pve-node-2", network_id = 0 }
#   "mongo-node-2" = { ip = "192.168.20.102/24", cpu = 2, ram = 4096, deploy_host = "proxmox-pve-node-1", network_id = 0 }
# }
