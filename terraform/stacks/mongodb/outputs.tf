output "nodes" {
  description = "Replica set members with their Proxmox VMID and IP"
  value = {
    for name, node in module.mongo_node : name => {
      vmid = node.vmid
      ip   = node.default_ipv4_address
    }
  }
}

output "replica_set" {
  description = "Replica set name and seed node"
  value = {
    name      = var.mongo_replica_set_name
    seed_node = var.mongo_seed_node
    seed_ip   = local.seed_node_ip
    members   = local.rs_members
  }
}

output "prometheus_cluster_label" {
  description = "Value to use for the Prometheus cluster label on MongoDB targets"
  value       = local.mongo_cluster_label
}

output "prometheus_labels" {
  description = "Base Prometheus labels for MongoDB exporter targets"
  value = {
    cluster     = local.mongo_cluster_label
    environment = "homelab"
  }
}
