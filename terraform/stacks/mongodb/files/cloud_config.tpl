#cloud-config
# Rendered by Terraform (terraform/stacks/mongodb). This file contains MongoDB
# credentials and the replica-set key: the rendered copy must stay gitignored.
# Bootstrap runs in mongo-bootstrap.service, not in runcmd.
hostname: ${hostname}
fqdn: ${hostname}
manage_etc_hosts: true

users:
  - name: ${mongo_user}
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: sudo
    shell: /bin/bash
    ssh_authorized_keys:
      - ${ssh_key}

ssh_authorized_keys:
  - ${ssh_key}

packages:
  - curl
  - apt-transport-https
  - parted
  - xfsprogs
  - jq

write_files:
  # Bootstrap inputs (credentials + cluster parameters). Shredded on success.
  - path: /etc/mongo-bootstrap.env
    owner: root:root
    permissions: '0600'
    content: |
      ${indent(6, bootstrap_env)}

  - path: /usr/local/sbin/mongo-bootstrap.sh
    owner: root:root
    permissions: '0700'
    encoding: b64
    content: ${bootstrap_script_b64}

  - path: /etc/systemd/system/mongo-bootstrap.service
    owner: root:root
    permissions: '0644'
    encoding: b64
    content: ${bootstrap_unit_b64}

  # Base mongod.conf rendered by Terraform; bootstrap applies it (and toggles
  # authorization after initial user creation).
  - path: /opt/mongodb/mongod.conf
    owner: root:root
    permissions: '0644'
    encoding: b64
    content: ${mongod_conf_b64}

runcmd:
  - netplan apply
  - systemctl enable --now qemu-guest-agent || true
  - systemctl daemon-reload
  - systemctl --no-block start mongo-bootstrap.service
