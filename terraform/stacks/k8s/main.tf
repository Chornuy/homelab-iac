locals {
  first_master    = "k8s-master-0"
  first_master_ip = split("/", var.cluster_nodes[local.first_master].ip)[0]

  total_node_count            = length(var.cluster_nodes)
  longhorn_replica_count      = local.total_node_count >= 3 ? 3 : local.total_node_count
  longhorn_soft_anti_affinity = local.total_node_count < 3 ? "true" : "false"

  k8s_token = "${random_id.k8s_token_id.hex}.${random_id.k8s_token_secret.hex}"

  # node-name=label1,label2;... Entries with no labels are skipped by the script.
  node_label_spec = join(";", [
    for name, node in var.cluster_nodes :
    "${name}=${join(",", compact(node.labels))}"
  ])

  cilium_manifests = templatefile("${path.module}/files/manifests/cilium-bgp.yaml.tpl", {
    bgp_hold_time      = var.bgp_hold_time
    bgp_keepalive_time = var.bgp_keepalive_time
    bgp_local_asn      = var.bgp_local_asn
    bgp_peer_asn       = var.bgp_peer_asn
    bgp_peer_ip        = var.bgp_peer_ip
    k8s_lb_cidr        = var.k8s_lb_cidr
  })
}

resource "random_id" "k8s_token_id" {
  byte_length = 3
}

resource "random_id" "k8s_token_secret" {
  byte_length = 8
}

resource "random_id" "k8s_cert_key" {
  byte_length = 32
}

module "cloud_init" {
  source   = "../../modules/cloud-init-snippet"
  for_each = var.cluster_nodes

  template_path = "${path.module}/files/cloud_config.tpl"
  template_vars = {
    hostname = each.key
    ssh_key  = file(pathexpand(var.ssh_public_key_path))

    # Shipped as base64: no escaping between Terraform, YAML and bash.
    bootstrap_script_b64 = filebase64("${path.module}/files/k8s-bootstrap.sh")
    bootstrap_unit_b64   = filebase64("${path.module}/files/k8s-bootstrap.service")
    cilium_manifests_b64 = base64encode(local.cilium_manifests)

    # Read by k8s-bootstrap.sh at first boot, then shredded.
    bootstrap_env = join("\n", [
      "NODE_NAME=${each.key}",
      "NODE_ROLE=${each.value.type}",
      # Read by the first master only: NodeRestriction blocks kubelets from
      # setting node-role.kubernetes.io/* on themselves, so it labels every
      # node from admin.conf. Format: name=label1,label2;name=...
      # The script parses this file (KEY=value, split on the first '='), it does
      # not source it, so values may contain '=', ';' and spaces. Never add
      # shell quoting here: it would become part of the value.
      "NODE_LABEL_SPEC=${local.node_label_spec}",
      "DEFAULT_USER=${var.k8s_user}",
      "FIRST_MASTER_NAME=${local.first_master}",
      "FIRST_MASTER_IP=${local.first_master_ip}",
      "POD_CIDR=${var.k8s_pod_cidr}",
      "K8S_TOKEN=${local.k8s_token}",
      "K8S_CERT_KEY=${random_id.k8s_cert_key.hex}",
      "CILIUM_VERSION=${var.cilium_version}",
      "LONGHORN_VERSION=${var.longhorn_version}",
      "LONGHORN_REPLICA_COUNT=${local.longhorn_replica_count}",
      "LONGHORN_SOFT_ANTI_AFFINITY=${local.longhorn_soft_anti_affinity}",
    ])
  }

  snippet_name          = "${each.key}-cloud_init.yml"
  filename              = "${path.module}/.generated/${each.key}-cloud_init.cfg"
  proxmox_host          = var.proxmox_host
  proxmox_snippets_path = var.proxmox_snippets_path
  ssh_private_key_path  = var.ssh_private_key_path
}

module "k8s_node" {
  source   = "../../modules/proxmox-vm"
  for_each = var.cluster_nodes

  name        = each.key
  target_node = each.value.deploy_host
  description = "K8S ${upper(each.value.type)} Node"

  template_name = var.k8s_template_name
  cores         = each.value.cpu
  memory        = each.value.ram

  disk_size      = var.k8s_node_root_disk_size
  data_disk_size = var.k8s_node_data_disk_size
  storage        = var.k8s_node_disk_storage

  ip_address        = each.value.ip
  gateway           = var.k8s_gateway
  network_id        = each.value.network_id
  bridge            = var.nic_name
  cloudinit_storage = var.cloudinit_storage
  cloudinit_snippet = "user=${var.cloudinit_storage}:snippets/${each.key}-cloud_init.yml"
  mac_prefix        = "52:54:00:12:34"
  tags              = ["k8s", "ubuntu", "k8s_${each.value.type}"]

  depends_on = [module.cloud_init]
}
