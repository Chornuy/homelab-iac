#cloud-config
# Rendered by Terraform (terraform/stacks/k8s). This file contains the kubeadm
# bootstrap token and certificate key: the rendered copy must stay gitignored.
# Bootstrap itself runs in k8s-bootstrap.service, not in runcmd, so cloud-init
# finishes in seconds and the cluster assembles in the background.
hostname: ${hostname}
fqdn: ${hostname}
manage_etc_hosts: true

ssh_authorized_keys:
  - ${ssh_key}

packages:
  - curl
  - apt-transport-https
  - parted
  - xfsprogs

write_files:
  # Bootstrap inputs. The only file on the node that holds a token.
  - path: /etc/k8s-bootstrap.env
    owner: root:root
    permissions: '0600'
    content: |
      ${indent(6, bootstrap_env)}

  # Script and unit are shipped base64-encoded so the YAML stays readable and
  # no escaping is needed between Terraform, YAML and bash.
  - path: /usr/local/sbin/k8s-bootstrap.sh
    owner: root:root
    permissions: '0700'
    encoding: b64
    content: ${bootstrap_script_b64}

  - path: /etc/systemd/system/k8s-bootstrap.service
    owner: root:root
    permissions: '0644'
    encoding: b64
    content: ${bootstrap_unit_b64}

  # Cilium BGP / LB manifests, rendered from files/manifests/*.tpl.
  - path: /opt/k8s/manifests/cilium-bgp.yaml
    owner: root:root
    permissions: '0600'
    encoding: b64
    content: ${cilium_manifests_b64}

runcmd:
  - netplan apply

  # Longhorn data disk. Bounded wait so a node without a data disk still
  # bootstraps, and no reformat if the partition already exists.
  - [bash, -c, 'for i in $(seq 1 60); do [ -b /dev/sdb ] && exit 0; echo "waiting for /dev/sdb"; sleep 1; done; echo "/dev/sdb missing, skipping the Longhorn data disk"; exit 0']
  - [bash, -c, '[ -b /dev/sdb ] || exit 0; blkid -p /dev/sdb1 >/dev/null 2>&1 || { parted -s /dev/sdb mklabel gpt && parted -s -a optimal /dev/sdb mkpart primary xfs 0% 100% && mkfs.xfs -f /dev/sdb1; }']
  - [bash, -c, '[ -b /dev/sdb1 ] || exit 0; mkdir -p /var/lib/longhorn; grep -q " /var/lib/longhorn " /etc/fstab || echo "/dev/sdb1 /var/lib/longhorn xfs defaults,noatime 0 0" >> /etc/fstab']
  - mount -a

  # Longhorn / Kubernetes dependencies
  - systemctl enable --now qemu-guest-agent
  - systemctl disable --now multipathd || true
  - systemctl enable --now iscsid

  # Start the bootstrap without blocking cloud-init (it can take 10+ minutes).
  - systemctl daemon-reload
  - systemctl --no-block start k8s-bootstrap.service
