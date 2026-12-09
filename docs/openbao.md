# OpenBao on ODROID-C2 with TrueNAS snapshot backups

OpenBao (the fully open-source fork of HashiCorp Vault) runs on **odroid-c2-1**
(`192.168.0.69`), with:

| Item | Location |
| --- | --- |
| Raft data (live store) | `/var/lib/openbao/data` — **local eMMC only** |
| Configuration | `/etc/openbao/bao.hcl` |
| TLS cert/key | `/etc/openbao/tls/openbao.{crt,key}` (self-signed) |
| Snapshot script | `/usr/local/sbin/openbao-snapshot.sh` |
| Snapshot destination | `/mnt/openbao-backups` → TrueNAS `192.168.0.236:/mnt/tank/openbao-backups` |
| Backup credentials | `/etc/openbao/backup.env` (root, `0600`) |
| Ansible role | `home_lab/roles/openbao` |
| Playbook | `home_lab/openbao.yml` |

## Why the C2 and not the XU4

The XU4 (Exynos 5422) is 32-bit ARMv7 only. OpenBao publishes 32-bit builds as
**`linux_armv6` / `arm/v6`** (GOARM=6): no NEON/VFP, no hardware AES/SHA, so all
TLS and AES-GCM work is slow. The C2 is aarch64, gets the native `linux_arm64`
build, supports ARMv8 crypto extensions, and stays on a supported distro target.
The XU4's faster cores are not worth the 32-bit dead end for a secrets service.

## Design rule: never put Raft on NFS

OpenBao's integrated storage uses bbolt, which requires POSIX file locks and
`mmap`. NFS does not provide reliable semantics for either, and network
filesystems are unsupported for live storage — you risk corrupting the entire
store. NFS is used **only** for Raft snapshots (and optionally audit copies).
The mount is `nofail` so a NAS outage cannot block boot; the snapshot timer
fails loudly instead of writing to local disk.

## 1. TrueNAS prerequisites

1. Create a dataset, e.g. `tank/openbao-backups` → `/mnt/tank/openbao-backups`.
2. Export it over NFSv4 to `192.168.0.0/24` (Shares → Unix (NFS) Shares).
3. Ensure root can write: set the dataset's NFS **Maproot/Root Squash to root**
   (no squash), or the snapshot job will fail with `Permission denied`.
   Dataset owner `root:root`, mode `0700`, is sufficient.
4. Allow NFS (2049/tcp) from the C2 through the TrueNAS firewall.

The export path and server are set in `home_lab/openbao.yml`:
`openbao_nfs_server: "192.168.0.236"`, `openbao_nfs_export: "/mnt/tank/openbao-backups"`.

## 2. Deploy

```bash
cd home_lab
ansible-playbook openbao.yml --check --diff   # dry run
ansible-playbook openbao.yml
```

The role installs `openbao 2.7.2` (SHA256-verified arm64 `.deb`), creates the
`openbao` system user, generates a self-signed TLS cert with SANs for
`odroid-c2-1` and `192.168.0.69`, mounts the NFS export, and installs the
hardened systemd unit.

## 3. Initialise (once only)

Run on the C2 (or copy the cert to your workstation and set `BAO_CACERT`):

```bash
export BAO_ADDR="https://192.168.0.69:8200"
export BAO_CACERT=/etc/openbao/tls/openbao.crt

bao status
bao operator init -key-shares=5 -key-threshold=3
```

Store the 5 unseal keys and the initial root token **off the device** (password
manager + a sealed paper copy). Do not put them in this repository. Afterwards,
revoke the root token and use scoped tokens/policies.

## 4. Unseal after every reboot

There is no auto-unseal (that would require a second KMS), so OpenBao comes up
**sealed** after a reboot or a config change:

```bash
export BAO_ADDR="https://192.168.0.69:8200"
export BAO_CACERT=/etc/openbao/tls/openbao.crt

for i in 1 2 3; do bao operator unseal; done
bao status
```

`Sealed: false`, `HA Mode: standalone` is the expected healthy state.

## 5. Enable the snapshot timer

The timer is only installed once a token is provided, so no token ever sits in
plaintext in Git or in the play. One-time steps:

```bash
# on the C2, as an admin token
bao policy write raft-snapshot /etc/openbao/policies/raft-snapshot.hcl
bao token create -policy=raft-snapshot -period=720h -display-name=openbao-backup
```

Policy (least privilege, no root token on disk):

```hcl
path "sys/storage/raft/snapshot" {
  capabilities = ["read", "sudo"]
}
```

Put the token in `home_lab/vars/openbao/vault.yml` (git-ignored), then encrypt
and re-run the play:

```bash
cd home_lab
cp vars/openbao/vault.example.yml vars/openbao/vault.yml
# edit openbao_backup_token: "..."
ansible-vault encrypt vars/openbao/vault.yml
ansible-playbook openbao.yml --ask-vault-pass
```

Verify immediately:

```bash
systemctl start openbao-backup.service
journalctl -u openbao-backup.service -n 30
ls -l /mnt/openbao-backups
bao operator raft snapshot inspect /mnt/openbao-backups/openbao-*.snap
findmnt /mnt/openbao-backups
systemctl list-timers openbao-backup.timer
```

Defaults: daily at 02:30 with a 15-minute randomized delay, 14-day retention.
Override with `openbao_backup_on_calendar`, `openbao_backup_retention_days`.

Snapshots are encrypted with the cluster's master key, but they are still
secret material: keep `0600`, restrict the NFS export, and copy them off-site
(e.g. `restic` to storage that does not hold the unseal keys).

## 6. Restore drill

Do not test restore on the production node. On a throwaway VM/container with an
**empty** OpenBao install of the same version:

```bash
bao operator init -key-shares=1 -key-threshold=1   # temporary, throwaway only
bao operator unseal
bao operator raft snapshot restore -force /path/to/openbao-2026....snap
```

Restoring requires unseal keys and a quorum-capable cluster; document the result
of the drill (date, snapshot, duration) in this file or the PR. The live node is
not a valid restore target while it holds the only copy of the store.

## 7. Operating notes

- **Upgrades:** bump `openbao_version` in `roles/openbao/defaults/main.yml`,
  re-run the play, then unseal. Take a manual snapshot first:
  `bao operator raft snapshot save /mnt/openbao-backups/pre-upgrade-$(date -u +%F).snap`.
- **TLS renewal:** the role creates a self-signed cert only if absent. Delete
  `/etc/openbao/tls/openbao.{crt,key}` and re-run to regenerate; update the CA
  copy on every client (`BAO_CACERT`). Replace with your internal CA when ready.
- **Clients** must trust the cert: copy `openbao.crt` to the client and set
  `BAO_CACERT`. Avoid `-tls-skip-verify`.
- **Exposure:** bind is `0.0.0.0:8200`; firewall it to the LAN. Never expose it
  to the internet. `8201` is cluster traffic only (single node today).
- **Time:** both the C2 and TrueNAS lack RTC batteries; ensure
  `systemd-timesyncd`/chrony is healthy, otherwise TTLs and token expiry drift.
- **Swap:** keep swap disabled on the C2 (`dphys-swapfile swapoff` on DietPi) so
  secret material cannot be swapped out; `disable_mlock = true` is set because
  DietPi restricts `memlock`.
- **Audit devices** are not enabled (they add write latency over eMMC). If you
  want them, log to `/var/log/openbao/audit.log` locally and ship copies, not to
  the NFS mount.
- **HA:** a single node has no quorum. A future 3-node cluster can mix C2 nodes
  (same OpenBao version); `cluster_addr` is already configured.

## 8. Troubleshooting

| Symptom | Check |
| --- | --- |
| `bao status` → `Sealed: true` | Expected after boot; unseal with 3 keys |
| TLS handshake / x509 errors | SAN must contain the IP used in `BAO_ADDR`; set `BAO_CACERT` |
| `Permission denied` writing snapshot | TrueNAS dataset root squash / dataset permissions |
| Timer failed | `findmnt /mnt/openbao-backups`; NFS is `nofail`, so the job fails if unmounted |
| `Error initializing listener ... mlock` | `disable_mlock = true` is set; check `LimitMEMLOCK` |
| Service won't start | `journalctl -u openbao`, `bao server -config=/etc/openbao/bao.hcl` manually |
| 503 standby | Single node should report `standalone`, not `standby`; check `cluster_addr` |
