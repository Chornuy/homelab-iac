# Kubernetes bootstrap via cloud-init

The Kubernetes cluster is assembled by cloud-init on first boot, not by
Terraform `remote-exec`. `terraform apply` creates the VMs, uploads one
user-data snippet per node, and returns; each node then initialises or joins
itself in a systemd unit.

```
terraform apply
  └─ proxmox_vm_qemu ×N + snippets ×N
        │
        ├─ k8s-master-0  cloud-init → k8s-bootstrap.service
        │     kubeadm init → cilium install → kubectl apply -f manifests/
        │     → helm upgrade --install longhorn → label self → done marker
        │
        └─ k8s-worker-*  cloud-init → k8s-bootstrap.service
              wait for https://<master>:6443/healthz → kubeadm join → label self
```

## Files

| Path | Role |
| --- | --- |
| `terraform/stacks/k8s/files/cloud_config.tpl` | user-data: hostname, SSH key, packages, `write_files`, `runcmd` |
| `terraform/stacks/k8s/files/k8s-bootstrap.sh` | the bootstrap script (plain bash, no templating) |
| `terraform/stacks/k8s/files/k8s-bootstrap.service` | oneshot unit with retries, started by cloud-init |
| `terraform/stacks/k8s/files/manifests/cilium-bgp.yaml.tpl` | Cilium BGP + LoadBalancer IP pool, rendered by Terraform |
| `terraform/stacks/k8s/main.tf` | renders the env file, base64-injects script/unit/manifests |

The script, unit and manifests are injected as base64 (`filebase64` /
`base64encode`) so nothing needs escaping between Terraform, YAML and bash.
The only templated value in the YAML is the `0600` env file.

## Idempotency

Every step is guarded, so the script is safe to re-run:

| Step | Guard |
| --- | --- |
| `kubeadm init` | skipped if `/etc/kubernetes/admin.conf` exists |
| `kubeadm join` | skipped if `/etc/kubernetes/kubelet.conf` exists |
| `cilium install` | idempotent (Helm-backed) |
| `kubectl apply -f /opt/k8s/manifests/` | declarative |
| `helm upgrade --install longhorn` | idempotent |
| `/root/.kube/config`, `~/.kube/config` | rewritten from `admin.conf` on every control-plane run |
| node labels | first master re-applies with `kubectl label --overwrite` |
| whole unit | `ConditionPathExists=!/etc/kubernetes/bootstrap.done` |

`k8s-bootstrap.service` retries the script 5× with 30 s gaps, so a worker that
boots before the control plane heals itself. The script also waits up to 15
minutes for `https://<first-master>:6443/healthz`.

## Day-2 operations

```bash
# follow the bootstrap
journalctl -u k8s-bootstrap -f
systemctl status k8s-bootstrap.service
kubectl get nodes -w

# re-run after a transient failure (safe, guarded)
sudo systemctl start k8s-bootstrap.service

# full re-provision of one node (needs /etc/k8s-bootstrap.env, so re-create
# the VM instead once the bootstrap has completed and shredded it)
sudo kubeadm reset -f
sudo rm -f /etc/kubernetes/bootstrap.done
sudo systemctl start k8s-bootstrap.service

# inspect what will actually be sent to a node (rendered by Terraform)
cat .generated/k8s-worker-0-cloud_init.cfg
```

## Environment

`/etc/k8s-bootstrap.env` is **parsed, not sourced**: the script reads
`KEY=value` lines and splits on the first `=`, so values may contain `=`, `;`
and spaces (`NODE_LABEL_SPEC` uses `=` and `;`). Do not shell-quote values in
`main.tf` and do not change the script to `.` the file — `NODE_LABEL_SPEC=k8s-master-0=;k8s-master-1=;…`
would try to execute `k8s-master-1=` as a command.

`k8s-bootstrap.service` runs the script with `HOME=/root` and
`XDG_CACHE_HOME=/root/.cache`. systemd starts units with a near-empty
environment, and `cilium-cli`, `helm` and `kubectl` all need `$HOME`: without it
Go's `os.UserCacheDir()` aborts with `neither $XDG_CACHE_HOME nor $HOME are
defined`, and `kubectl` cannot find `/root/.kube/config`. This is the difference
between `systemctl start k8s-bootstrap` and running the script by hand as root.
The script sets the same defaults again so manual runs behave identically.

## Kubeconfig for the default user

Control-plane nodes install `admin.conf` twice: `/root/.kube/config` (used by
the bootstrap itself) and `~/.kube/config` for `k8s_user` (default `ubuntu`),
owned by that user and `0600`. Workers get neither — `admin.conf` only exists on
control-plane nodes, so `install_kubeconfigs` is a no-op there.

This is a convenience, not a privilege change: the default user already has
passwordless sudo. `k8s-prep.sh` exports `KUBECONFIG=~/.kube/config` in its
shell profile, which is what makes that file land in the right place.

Both copies are snapshots of the `kubernetes-admin` client certificate (1 year).
After `kubeadm certs renew` they go stale and need refreshing from
`/etc/kubernetes/admin.conf` (or a re-run of `kubeadm init phase kubeconfig
admin`).

## Node labels

Labels come from `NODE_LABEL_SPEC` (`name=label1,label2;…`, rendered from
`cluster_nodes[*].labels`). The **first master** applies them with
`kubectl label --overwrite` from `admin.conf`, because NodeRestriction rejects
`node-role.kubernetes.io/*` from a kubelet's own credentials — both on `label
node` and on registration via `--node-labels`. Joiners therefore never label
themselves.

The master waits up to 5 minutes per node for it to register and otherwise logs
a warning instead of failing: a node that boots later stays unlabelled until you
apply its labels by hand:

```bash
kubectl label node k8s-worker-0 node-role.kubernetes.io/worker=true --overwrite
```

## Secrets

cloud-init is **not** a secret store. The rendered snippet contains the kubeadm
bootstrap token and certificate key:

- token TTL is 24 h (kubeadm default), certificate key is only valid for
  `--upload-certs` (2 h);
- the node keeps them in `/etc/k8s-bootstrap.env` (root, `0600`) and the script
  shreds that file plus the rendered user-data on success;
- the Proxmox snippet store still holds the rendered snippet — treat
  `/mnt/pve/*/snippets/*-cloud_init.yml` as secret and delete stale files;
- Terraform state still holds the same values, because `random_id` generates
  them. Nothing here changes that; use an encrypted backend.

Anything **long-lived** (the MongoDB keyfile in `stacks/mongodb`, for example)
does not belong in user-data at all: it survives on disk and is served from
`169.254.169.254` inside the VM. Fetch it from OpenBao at first boot or inject
it with Ansible after the VM is up. When it did travel through user-data, the
MongoDB bootstrap writes the base64 **text** to
`/var/lib/mongodb/pve-cluster-keyfile` (mode `0400`, `mongodb:mongodb`) —
decoding it to raw bytes makes `mongod` fail at startup with `Unable to acquire
security key[s]` / `invalid char in key file`.

`--discovery-token-unsafe-skip-ca-verification` is still used for joins: the CA
hash only exists after the first master initialises. With a 24 h token on a
trusted L2 segment this is acceptable; pinning
`--discovery-token-ca-cert-hash sha256:...` would require publishing the hash
after init.

## Version pinning

| Component | Where |
| --- | --- |
| Cilium | `cilium_version` in `stacks/k8s/variables.tf` **and** in `packer/k8s_ubuntu/packer.pkr.hcl` (same value; must match the k8s minor version) |
| Cilium CLI | `cilium_cli_version` in `packer/k8s_ubuntu/packer.pkr.hcl` (bump with the chart) |
| Longhorn | `longhorn_version` in `stacks/k8s/variables.tf` **and** in `packer/k8s_ubuntu/packer.pkr.hcl` (images are pre-pulled at build time) |
| Kubernetes / CRI-O | `k8s_version` / `crio_version` in `packer/k8s_ubuntu/packer.pkr.hcl` (the image), not the stack |

Bump Cilium and Kubernetes together: k8s 1.32 → Cilium 1.18.x.

Packer passes the versions to `scripts/k8s-prep.sh` as `environment_vars`
(`K8S_VERSION`, `CRIO_VERSION`, `LONGHORN_VERSION`, `CILIUM_VERSION`,
`CILIUM_CLI_VERSION`, `LHS_VERSION`); the script's own defaults only apply when
it is run by hand. A mismatch does not fail the build — it just pre-pulls
images the cluster never asks for.

## Image pre-pull

The image ships CRI-O, not containerd, so images are pulled through
`crictl` (`/etc/crictl.yaml` → `unix:///var/run/crio/crio.sock`) into
`/var/lib/containers/storage`. `ctr` would talk to a socket that does not exist.

Both lists are derived from the charts, not hardcoded:

```bash
# Cilium: quoted image refs (3)
helm template cilium cilium/cilium --version v1.18.16 \
  | grep -oE 'image: "[^"]+"' | awk -F'"' '{print $2}' | sort -u

# Longhorn: unquoted refs, some only in env values (13)
helm template longhorn longhorn/longhorn --version 1.7.2 \
  | grep -oE '(longhornio|registry\.k8s\.io|docker\.io|quay\.io|ghcr\.io)/[A-Za-z0-9._/-]+(:[A-Za-z0-9._-]+)?' | sort -u
```

`set -euo pipefail` plus a hard error on an empty or untagged list means a
broken render fails the Packer build instead of silently pre-pulling nothing.

The Longhorn repository is registered twice: as `ubuntu` (used by the
`helm template` calls above) and as `root` via `sudo -H helm repo add …`.
`k8s-bootstrap.service` runs as root, so it reads `/root/.config/helm`; baking
the repo in there is what lets a first boot with no internet skip
`helm repo add longhorn` and still install the chart.


## Troubleshooting

| Symptom | Check |
| --- | --- |
| `apply` succeeded but no nodes | `journalctl -u k8s-bootstrap`, `cat /etc/k8s-bootstrap.env` (if it still exists) |
| Worker stuck waiting for the API | first master failed: `journalctl -u kubelet`, `crictl ps` |
| All nodes `NotReady` after `apply` | CNI never installed: `journalctl -u k8s-bootstrap` on the first master, then `cilium status` |
| `neither $XDG_CACHE_HOME nor $HOME are defined` | the unit on the node lacks `Environment=HOME=/root` (unit older than the repo); re-apply or add it by hand |
| `/etc/k8s-bootstrap.env: line N: <node>=: command not found` | an old script that *sources* the env file; the current one parses it |
| `Forbidden ... is not allowed to modify labels: node-role.kubernetes.io/worker` | NodeRestriction: a joiner tried to label itself. Only the first master may label nodes; re-run it or label by hand |
| `kubeadm init` fails on token format | token must be `[a-z0-9]{6}.[a-z0-9]{16}` — `random_id` hex satisfies this |
| Longhorn pods Pending | `/var/lib/longhorn` mount, `kubectl -n longhorn-system get pods`, node disk tags |
| BGP sessions down | `kubectl -n kube-system exec ds/cilium -- cilium-dbg bgp peers`, MikroTik ASN/peer IP |
| Node joins but has no labels | `NODE_LABEL_SPEC` empty for that node in the env file, or the first master ran before the node registered |
| Unit exits immediately after reboot | expected: `/etc/kubernetes/bootstrap.done` exists, nothing to do |

## Why not `remote-exec`

`terraform_data` + `remote-exec` has no state of its own: a partial failure
needs manual cleanup, a lost state file means a broken cluster, the token
appears in `ps aux` on the node, and the manifests are invisible to
`kubectl`/`kubeconform` because they live in an HCL heredoc. Cloud-init moves
the bootstrap to the place that already knows how to run first-boot work, and
systemd gives retries, logs and a clear done marker.
