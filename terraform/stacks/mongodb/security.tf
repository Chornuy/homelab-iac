locals {
  firewall_mongo_ips = [
    for name in sort(keys(var.mongo_nodes)) :
    split("/", var.mongo_nodes[name].ip)[0]
  ]

  firewall_mongo_ip_csv   = join(",", local.firewall_mongo_ips)
  firewall_admin_csv      = join(",", var.mongo_admin_cidrs)
  firewall_db_client_csv  = join(",", var.mongo_db_client_cidrs)
  firewall_prometheus_csv = join(",", var.prometheus_cidrs)
}

# Cluster-scoped rules scoped to the MongoDB IPs. Cluster rules avoid a
# dependency loop with the VM resources, which do not exist until created.
resource "proxmox_virtual_environment_firewall_rules" "mongodb_cluster" {
  provider = proxmoxve

  rule {
    type    = "in"
    action  = "ACCEPT"
    comment = "MongoDB replica set replication from peers"
    source  = local.firewall_mongo_ip_csv
    dest    = local.firewall_mongo_ip_csv
    dport   = "27017"
    proto   = "tcp"
  }

  rule {
    type    = "out"
    action  = "ACCEPT"
    comment = "MongoDB replica set replication to peers"
    dest    = local.firewall_mongo_ip_csv
    dport   = "27017"
    proto   = "tcp"
  }

  dynamic "rule" {
    for_each = length(var.prometheus_cidrs) > 0 ? [1] : []

    content {
      type    = "in"
      action  = "ACCEPT"
      comment = "Prometheus mongodb_exporter"
      source  = local.firewall_prometheus_csv
      dest    = local.firewall_mongo_ip_csv
      dport   = "9216"
      proto   = "tcp"
    }
  }

  dynamic "rule" {
    for_each = length(var.mongo_admin_cidrs) > 0 ? [1] : []

    content {
      type    = "in"
      action  = "ACCEPT"
      comment = "SSH admin access"
      source  = local.firewall_admin_csv
      dest    = local.firewall_mongo_ip_csv
      dport   = "22"
      proto   = "tcp"
    }
  }

  dynamic "rule" {
    for_each = length(var.mongo_db_client_cidrs) > 0 ? [1] : []

    content {
      type    = "in"
      action  = "ACCEPT"
      comment = "MongoDB client access"
      source  = local.firewall_db_client_csv
      dest    = local.firewall_mongo_ip_csv
      dport   = "27017"
      proto   = "tcp"
    }
  }
}

# Enable the VM-level firewall only after the rules exist. The NIC firewall
# flag is set by the proxmox-vm module in the same apply.
resource "proxmox_virtual_environment_firewall_options" "mongodb" {
  provider = proxmoxve

  for_each = module.mongo_node

  node_name = var.mongo_nodes[each.key].deploy_host
  vm_id     = each.value.vmid

  enabled       = true
  input_policy  = "DROP"
  output_policy = "ACCEPT"

  macfilter = true
  ipfilter  = false

  depends_on = [
    proxmox_virtual_environment_firewall_rules.mongodb_cluster,
    module.mongo_node,
  ]

  lifecycle {
    precondition {
      condition     = length(var.mongo_admin_cidrs) > 0
      error_message = "Set mongo_admin_cidrs before enabling the MongoDB firewall to avoid locking out SSH."
    }
  }
}
