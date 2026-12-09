#!/bin/bash

packer build \
      -force \
      -var-file=vars/proxmox/proxmox_vars.pkrvars.hcl \
      -var-file=vars/os/ubuntu26041.pkrvars.hcl  \
      -var-file=vars/k8s/k8s_v1.32.pkrvars.hcl  \
      packer.pkr.hcl
