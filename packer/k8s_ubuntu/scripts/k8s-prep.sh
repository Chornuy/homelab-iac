#!/bin/bash
# Kubernetes golden image: CRI-O + kubeadm/kubelet/kubectl + Cilium/Longhorn
# CLIs and pre-pulled container images.
#
# Versions come from Packer (environment_vars on the k8s-prep provisioner).
# The defaults keep the script runnable on its own and match
# terraform/stacks/k8s (cilium_version / longhorn_version), so the images that
# are pre-pulled here are the ones the cluster actually installs.
set -euo pipefail

# Prevent interactive prompts during installation
export DEBIAN_FRONTEND=noninteractive

# Define versions
K8S_VERSION="${K8S_VERSION:-v1.32}"
CRIO_VERSION="${CRIO_VERSION:-v1.34}"
LONGHORN_VERSION="${LONGHORN_VERSION:-v1.7.2}"
CILIUM_VERSION="${CILIUM_VERSION:-v1.18.16}"
CILIUM_CLI_VERSION="${CILIUM_CLI_VERSION:-v0.19.2}"
LHS_VERSION="${LHS_VERSION:-v1.11.2}"
# crictl is the CRI client; it talks to CRI-O (this image has no containerd).
CRICTL_VERSION="${CRICTL_VERSION:-v1.32.0}"

ARCH=amd64
if [ "$(uname -m)" = "aarch64" ]; then ARCH=arm64; fi

CRIO_SOCKET=unix:///var/run/crio/crio.sock

echo ">>> Disabling Swap (Required for K8s)"
sudo swapoff -a
sudo sed -i '/ swap / s/^\(.*\)$/#\1/g' /etc/fstab

echo ">>> Loading Kernel Modules for CRI-O, K8s, and Longhorn"
cat <<EOF | sudo tee /etc/modules-load.d/k8s.conf
overlay
br_netfilter
iscsi_tcp
nfs
dm_crypt
EOF

sudo modprobe overlay
sudo modprobe br_netfilter
sudo modprobe iscsi_tcp

echo ">>> Setting Sysctl params for Networking"
cat <<EOF | sudo tee /etc/sysctl.d/k8s.conf
net.bridge.bridge-nf-call-iptables = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward = 1
EOF

sudo sysctl --system

echo ">>> Adding Repositories (CRI-O, K8s, and Helm)"
sudo apt-get update
sudo apt-get install -y software-properties-common curl apt-transport-https ca-certificates gpg

# Create keyring directory
sudo mkdir -p -m 755 /etc/apt/keyrings

# 1. CRI-O Repository
curl -fsSL "https://download.opensuse.org/repositories/isv:/cri-o:/stable:/$CRIO_VERSION/deb/Release.key" | \
    sudo gpg --dearmor -o /etc/apt/keyrings/cri-o-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/cri-o-apt-keyring.gpg] https://download.opensuse.org/repositories/isv:/cri-o:/stable:/$CRIO_VERSION/deb/ /" | \
    sudo tee /etc/apt/sources.list.d/cri-o.list

# 2. Kubernetes Repository
curl -fsSL "https://pkgs.k8s.io/core:/stable:/$K8S_VERSION/deb/Release.key" | \
    sudo gpg --dearmor -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
echo "deb [signed-by=/etc/apt/keyrings/kubernetes-apt-keyring.gpg] https://pkgs.k8s.io/core:/stable:/$K8S_VERSION/deb/ /" | \
    sudo tee /etc/apt/sources.list.d/kubernetes.list

# 3. Helm Repository
curl -fsSL https://packages.buildkite.com/helm-linux/helm-debian/gpgkey | \
    sudo gpg --dearmor -o /etc/apt/keyrings/helm.gpg
echo "deb [signed-by=/etc/apt/keyrings/helm.gpg] https://packages.buildkite.com/helm-linux/helm-debian/any/ any main" | \
    sudo tee /etc/apt/sources.list.d/helm-stable-debian.list

echo ">>> Installing Components"
sudo apt-get update
sudo apt-get install -y cri-o kubelet kubeadm kubectl helm open-iscsi nfs-common jq grep sed
sudo apt-mark hold kubelet kubeadm kubectl cri-o

echo ">>> Starting and Enabling CRI-O & iSCSI (Required for Longhorn)"
sudo systemctl daemon-reload
sudo systemctl enable crio --now
sudo systemctl enable iscsid --now

# -----------------------------------------------------------------------------
# CRI client for pre-pulling images
# -----------------------------------------------------------------------------
echo ">>> Configuring crictl to use the CRI-O socket"
sudo tee /etc/crictl.yaml >/dev/null <<EOF
runtime-endpoint: ${CRIO_SOCKET}
image-endpoint: ${CRIO_SOCKET}
timeout: 120
EOF

if ! command -v crictl >/dev/null 2>&1; then
    echo ">>> Installing crictl"
    if ! sudo apt-get install -y cri-tools >/dev/null 2>&1; then
        echo ">>> cri-tools not available, downloading crictl ${CRICTL_VERSION}"
        curl -fsSL "https://github.com/kubernetes-sigs/cri-tools/releases/download/${CRICTL_VERSION}/crictl-${CRICTL_VERSION}-linux-${ARCH}.tar.gz" \
            | sudo tar -xz -C /usr/local/bin crictl
    fi
fi

pull_images() {
    local img
    while read -r img; do
        [ -n "$img" ] || continue
        echo "  -> ${img}"
        sudo crictl pull "${img}" </dev/null
    done
}

# The Cilium chart renders quoted images (including digests), so the quoted
# match is correct here.
prepull_cilium() {
    echo ">>> Pre-pulling Cilium ${CILIUM_VERSION} images into CRI-O"
    local rendered images
    rendered=$(helm template cilium cilium/cilium --version "${CILIUM_VERSION}" \
        --set kubeProxyReplacement=true)
    images=$(printf '%s\n' "$rendered" \
        | grep -oE 'image: "[^"]+"' | awk -F'"' '{print $2}' | sort -u || true)
    [ -n "$images" ] || { echo "ERROR: no Cilium images rendered"; exit 1; }
    printf '%s\n' "$images" | pull_images
}

# The Longhorn chart renders *unquoted* images (longhornio/...) and several of
# them only appear in env values, so match the registry prefixes instead of
# `image:` lines.
prepull_longhorn() {
    echo ">>> Pre-pulling Longhorn ${LONGHORN_VERSION} images into CRI-O"
    local rendered images untagged
    rendered=$(helm template longhorn longhorn/longhorn --version "${LONGHORN_VERSION#v}")
    images=$(printf '%s\n' "$rendered" \
        | grep -oE '(longhornio|registry\.k8s\.io|docker\.io|quay\.io|ghcr\.io)/[A-Za-z0-9._/-]+(:[A-Za-z0-9._-]+)?' \
        | sort -u || true)
    [ -n "$images" ] || { echo "ERROR: no Longhorn images rendered"; exit 1; }

    untagged=$(printf '%s\n' "$images" | grep -vE ':[A-Za-z0-9._-]+$' || true)
    if [ -n "$untagged" ]; then
        echo "ERROR: refusing to pull untagged image refs:"
        echo "$untagged"
        exit 1
    fi

    printf '%s\n' "$images" | pull_images
}

echo ">>> Installing Cilium CLI"
curl -L --fail --remote-name-all "https://github.com/cilium/cilium-cli/releases/download/${CILIUM_CLI_VERSION}/cilium-linux-${ARCH}.tar.gz"{,.sha256sum}
sha256sum --check "cilium-linux-${ARCH}.tar.gz.sha256sum"
sudo tar xzvfC "cilium-linux-${ARCH}.tar.gz" /usr/local/bin
rm -f "cilium-linux-${ARCH}.tar.gz"{,.sha256sum}

echo ">>> Adding Cilium Helm repository for image extraction"
helm repo add --force-update cilium https://helm.cilium.io/
helm repo update cilium

prepull_cilium

echo ">>> Installing Longhorn CLI (longhornctl)"
curl -fL "https://github.com/longhorn/cli/releases/download/${LHS_VERSION}/longhornctl-linux-${ARCH}" -o longhornctl
sudo chmod +x longhornctl
sudo mv longhornctl /usr/local/bin/longhornctl
echo 'export KUBECONFIG=~/.kube/config' >> ~/.bashrc

echo ">>> Adding Longhorn Helm repository"
helm repo add --force-update longhorn https://charts.longhorn.io
helm repo update longhorn
# k8s-bootstrap.service runs as root, so it reads /root/.config/helm rather
# than /home/ubuntu. Register the repo for root too, otherwise the first
# `helm upgrade --install longhorn` has to reach charts.longhorn.io itself.
sudo -H helm repo add --force-update longhorn https://charts.longhorn.io
sudo -H helm repo update longhorn

prepull_longhorn

echo ">>> Generating Unique iSCSI Initiator Name"
# Generate the name into a variable first to avoid read/write race conditions
NEW_INITIATOR_NAME=$(sudo iscsi-iname)

# Use sudo tee to write the file properly
echo "InitiatorName=${NEW_INITIATOR_NAME}" | sudo tee /etc/iscsi/initiatorname.iscsi

# Restart the service to pick up the new name
sudo systemctl restart iscsid

echo ">>> NOTE: Longhorn cluster components require 'kubeadm init' to be finished first."
echo ">>> After control plane is ready, the bootstrap installs it with:"
echo "    helm upgrade --install longhorn longhorn/longhorn --namespace longhorn-system --create-namespace --version ${LONGHORN_VERSION#v}"

echo ">>> Pre-flight check: Environment Readiness"
crio_status=$(systemctl is-active crio || true)
iscsid_status=$(systemctl is-active iscsid || true)
helm_version=$(helm version --short 2>/dev/null || echo "Not Found")
lhctl_version=$(longhornctl version 2>/dev/null | head -1 || echo "Installed at /usr/local/bin/longhornctl")
image_count=$(sudo crictl images -q 2>/dev/null | wc -l || echo 0)

echo "--- Summary ---"
echo "CRI-O is: ${crio_status}"
echo "iSCSI Service: ${iscsid_status}"
echo "Helm version: ${helm_version}"
echo "Longhorn CLI: ${lhctl_version}"
echo "Pre-pulled images: ${image_count}"
echo "--- Longhorn Deps Check ---"
if command -v iscsiadm >/dev/null && command -v mount.nfs >/dev/null; then
    echo "SUCCESS: Longhorn host dependencies (iscsi/nfs) are installed."
else
    echo "WARNING: Longhorn host dependencies might be missing."
fi

echo ">>> DONE. You can now run 'kubeadm init' on the control plane."
