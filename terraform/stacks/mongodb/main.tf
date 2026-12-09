locals {
  # Deterministic replica-set member order and host:port list for rs.initiate.
  mongo_member_names = sort(keys(var.mongo_nodes))
  mongo_member_ips = {
    for name, node in var.mongo_nodes : name => split("/", node.ip)[0]
  }
  rs_members = join(",", [
    for name in local.mongo_member_names :
    "${name}=${local.mongo_member_ips[name]}:27017"
  ])

  seed_node_ip = local.mongo_member_ips[var.mongo_seed_node]

  # Observability label only. MongoDB's replica set identity remains
  # var.mongo_replica_set_name; this value is exposed for Prometheus targets.
  mongo_cluster_label = var.mongo_cluster_label != "" ? var.mongo_cluster_label : var.mongo_replica_set_name

  mongod_conf = templatefile("${path.module}/files/mongod.conf.tpl", {
    repl_set_name = var.mongo_replica_set_name
  })
}

# Stable replica-set keyfile material. Keepers prevent rotation on routine
# applies; rotate deliberately (and re-bootstrap the cluster) if compromised.
resource "random_id" "mongo_cluster_key" {
  byte_length = 48

  keepers = {
    replica_set = var.mongo_replica_set_name
  }
}

module "cloud_init" {
  source   = "../../modules/cloud-init-snippet"
  for_each = var.mongo_nodes

  template_path = "${path.module}/files/cloud_config.tpl"
  template_vars = {
    hostname   = each.key
    mongo_user = var.mongo_user
    ssh_key    = file(pathexpand(var.ssh_key_path))

    bootstrap_script_b64 = filebase64("${path.module}/files/mongo-bootstrap.sh")
    bootstrap_unit_b64   = filebase64("${path.module}/files/mongo-bootstrap.service")
    mongod_conf_b64      = base64encode(local.mongod_conf)

    # Parsed by mongo-bootstrap.sh at first boot (KEY=value, split on first '='),
    # never sourced. Contains credentials/key material; shredded on success.
    bootstrap_env = join("\n", [
      "NODE_NAME=${each.key}",
      "NODE_IP=${local.mongo_member_ips[each.key]}",
      "SEED_NODE_NAME=${var.mongo_seed_node}",
      "SEED_NODE_IP=${local.seed_node_ip}",
      "REPLICA_SET_NAME=${var.mongo_replica_set_name}",
      "RS_MEMBERS=${local.rs_members}",
      "MONGO_ADMIN_USER=${var.mongo_root_user}",
      "MONGO_ADMIN_PASSWORD=${var.mongo_root_password}",
      "MONGO_MONITOR_USER=${var.mongo_monitor_user}",
      "MONGO_MONITOR_PASSWORD=${var.mongo_monitor_password}",
      "CLUSTER_KEY_B64=${random_id.mongo_cluster_key.b64_std}",
      "EXPORTER_PORT=9216",
      "LOKI_URL=${var.mongo_loki_url}",
    ])
  }

  snippet_name          = "${each.key}-cloud_init.yml"
  filename              = "${path.module}/.generated/${each.key}-cloud_init.cfg"
  proxmox_host          = var.proxmox_host
  proxmox_snippets_path = var.proxmox_snippets_path
  ssh_private_key_path  = var.ssh_private_key_path
}

module "mongo_node" {
  source   = "../../modules/proxmox-vm"
  for_each = var.mongo_nodes

  name        = each.key
  target_node = each.value.deploy_host
  description = "MongoDB 8.0 replica set member (${each.key})"

  template_name = var.template_name
  cores         = each.value.cpu
  memory        = each.value.ram

  disk_size      = var.mongo_node_root_disk_size
  data_disk_size = var.mongo_node_data_disk_size
  storage        = var.mongo_node_disk_storage

  ip_address        = each.value.ip
  gateway           = var.mongo_gateway
  network_id        = each.value.network_id
  bridge            = var.nic_name
  cloudinit_storage = var.cloudinit_storage
  cloudinit_snippet = "user=${var.cloudinit_storage}:snippets/${each.key}-cloud_init.yml"
  mac_prefix        = "52:54:00:22:34"
  tags              = ["database", "mongodb", "mongocluster", each.key]
  firewall          = true

  depends_on = [
    module.cloud_init,
    proxmox_virtual_environment_firewall_rules.mongodb_cluster,
  ]
}
