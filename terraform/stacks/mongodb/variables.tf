variable "pm_tls_insecure" {
  description = "Set to true to ignore certificate errors"
  type        = bool
  default     = true
}

variable "proxmox_host" {
  description = "Proxmox API/SSH host reachable from where Terraform runs"
  type        = string
}

variable "token_id" {
  type = string
}

variable "token_secret" {
  type      = string
  sensitive = true
}

variable "proxmox_snippets_path" {
  description = "Datastore mount path on the Proxmox node where snippets are stored"
  type        = string
  default     = "/mnt/pve/nas_nfs_hdd"
}

variable "ssh_private_key_path" {
  type    = string
  default = "~/.ssh/id_ed25519"
}

variable "ssh_key_path" {
  type    = string
  default = "~/.ssh/id_ed25519.pub"
}

variable "mongo_user" {
  description = "Default SSH user created on MongoDB nodes"
  type        = string
  default     = "ubuntu"
}

variable "template_name" {
  description = "Proxmox VM template name for MongoDB nodes"
  type        = string
  default     = "mongo-8-ubuntu2604-template"
}

variable "cloudinit_storage" {
  type    = string
  default = "nas_nfs_hdd"
}

variable "mongo_gateway" {
  type    = string
  default = "192.168.20.1"
}

variable "nic_name" {
  type    = string
  default = "vmbr0"
}

variable "mongo_node_root_disk_size" {
  type    = string
  default = "20G"
}

variable "mongo_node_data_disk_size" {
  type    = string
  default = "40G"
}

variable "mongo_node_disk_storage" {
  type    = string
  default = "nvme-zfs"
}

variable "mongo_replica_set_name" {
  type    = string
  default = "rs-homelab"
}

variable "mongo_cluster_label" {
  description = "Prometheus/Grafana cluster label. Empty means use mongo_replica_set_name."
  type        = string
  default     = ""
}

variable "mongo_admin_cidrs" {
  description = "CIDRs allowed to SSH to MongoDB nodes. Must be non-empty before enabling the firewall."
  type        = list(string)
  default     = []
}

variable "mongo_db_client_cidrs" {
  description = "Optional CIDRs allowed to connect to MongoDB on 27017 for mongosh/Compass."
  type        = list(string)
  default     = []
}

variable "prometheus_cidrs" {
  description = "CIDRs allowed to scrape mongodb_exporter on 9216."
  type        = list(string)
  default     = ["192.168.0.236/32"]
}

variable "mongo_seed_node" {
  description = "Node name that runs rs.initiate and initial user creation"
  type        = string
  default     = "mongo-node-0"
}

variable "mongo_nodes" {
  type = map(object({
    ip          = string
    cpu         = number
    ram         = number
    deploy_host = string
    network_id  = number
  }))
  default = {
    "mongo-node-0" = { ip = "192.168.20.100/24", cpu = 2, ram = 4096, deploy_host = "proxmox-pve-node-1", network_id = 0 }
    "mongo-node-1" = { ip = "192.168.20.101/24", cpu = 2, ram = 4096, deploy_host = "proxmox-pve-node-2", network_id = 0 }
    "mongo-node-2" = { ip = "192.168.20.102/24", cpu = 2, ram = 4096, deploy_host = "proxmox-pve-node-1", network_id = 0 }
  }
}

variable "mongo_root_user" {
  description = "Database administrator username"
  type        = string
  default     = "siteAdmin"
}

variable "mongo_root_password" {
  description = "Database administrator password"
  type        = string
  sensitive   = true
}

variable "mongo_monitor_user" {
  description = "Least-privilege user for mongodb_exporter (clusterMonitor)"
  type        = string
  default     = "mongodb_exporter"
}

variable "mongo_monitor_password" {
  description = "Password for the monitoring user; required for exporter auth"
  type        = string
  sensitive   = true
}

variable "mongo_loki_url" {
  description = "Loki push endpoint for Grafana Alloy (e.g. http://192.168.0.236:3100/loki/api/v1/push). Leave empty to keep log shipping disabled."
  type        = string
  default     = ""
}
