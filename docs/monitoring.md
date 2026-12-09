# Monitoring: Prometheus metrics and Loki logs

Prometheus and Loki serve different purposes:

| Tool | Data | Model | Used for |
| --- | --- | --- | --- |
| Prometheus | numeric time series | pull (`/metrics`) | metrics, dashboards, alerts |
| Loki | log lines with labels | push (agent → Loki) | log search and correlation |
| Grafana | visualization | queries both | dashboards, Explore, alerts |

Grafana is already installed as a TrueNAS app, as is Prometheus. Loki is the
missing piece for logs. MongoDB metrics do **not** require Loki.

## Current MongoDB state

`mongodb_exporter` (Percona) is baked into the Packer image and started by
`mongo-bootstrap.service` on every node. It listens on port `9216` and connects
to local `mongod` as the dedicated `clusterMonitor` user from
`/etc/default/mongodb_exporter`, so `/metrics` itself needs no HTTP auth.

Grafana Alloy is also baked into the image but stays disabled until a Loki
endpoint is configured.

## 1. Prometheus metrics

### TrueNAS Prometheus app

Add the job from `monitoring/prometheus/mongodb-scrape.yml` to the Prometheus
configuration in the TrueNAS app. Replace `CLUSTER_LABEL` in the snippet with
the Terraform-controlled value:

```bash
terraform -chdir=terraform/stacks/mongodb output -raw prometheus_cluster_label
```

```yaml
  - job_name: mongodb
    scrape_interval: 15s
    static_configs:
      - targets:
          - 192.168.20.100:9216
          - 192.168.20.101:9216
          - 192.168.20.102:9216
        labels:
          cluster: CLUSTER_LABEL
          environment: homelab
```

`mongo_cluster_label` in `terraform/stacks/mongodb/variables.tf` controls this
value. When it is empty, Terraform uses `mongo_replica_set_name`, so the current
value is `rs-homelab`.

Keep the snippet in Git: TrueNAS app upgrades can overwrite app-provided config.
If you later switch back to the Ansible-managed Prometheus, set
`mongodb_exporter_targets` in `home_lab/roles/monitoring_stack/defaults/main.yml`
(or group vars) — `prometheus.yml.j2` already has a conditional MongoDB job.

Verify:

```bash
# From TrueNAS (or any host that can reach 192.168.20.0/24):
curl -s http://192.168.20.100:9216/metrics | head
```

Then check **Prometheus → Status → Targets**: all three `mongodb` targets must
be `UP`.

### Grafana cluster variable

If a MongoDB dashboard has a `cluster` dropdown that is empty, edit the dashboard
variable query to:

```promql
label_values(mongodb_up{job="mongodb"}, cluster)
```

This replica set does not expose PMM-only metrics such as
`mongodb_mongos_sharding_shards_total` or `mongodb_mongod_replset_my_state`, so
queries based on those metrics return no values.

### Grafana dashboards and alerts

- Prometheus datasource: `http://<prometheus-app-host>:9090`.
- Import a MongoDB exporter dashboard from grafana.com (search for
  "Percona MongoDB Exporter" / "MongoDB exporter"; confirm the current
  dashboard ID before importing).
- Suggested alerts: no PRIMARY, member state outside `1`/`2`, replication lag,
  connections near `maxConnections`, low WiredTiger cache hit ratio.

Alert delivery can use Grafana Alerting (simplest here) or Alertmanager if you
deploy it later.

### Network exposure

The exporter binds `0.0.0.0:9216`. The MongoDB Terraform stack enables the
Proxmox VM firewall and allows TCP/9216 only from `prometheus_cidrs` (default
`192.168.0.236/32`). See `docs/mongodb.md` for the full firewall matrix.

## 2. Loki for logs (TrueNAS Custom App)

Loki is **not** in the TrueNAS app catalog on this system (TrueNAS 25.10.8), so
deploy it as a Custom App instead. Repo assets:

- `monitoring/loki/custom-app.yml` — the single file to paste/upload; Compose
  YAML with the Loki config embedded via `configs.content`, pinned
  `grafana/loki:3.7.10`, port `3100`, data mount, and 512 MiB memory cap.
- `monitoring/loki/config.yaml` — reference copy of the embedded Loki config
  (single-node, TSDB schema, filesystem storage, 7-day retention). Not uploaded
  separately.

Steps:

1. Create the data directory on the SSD pool and make it writable by the
   TrueNAS `apps` user (uid/gid 568):

   ```bash
   mkdir -p /mnt/ssd_disk_280gb/app_data/loki
   chown -R 568:568 /mnt/ssd_disk_280gb/app_data/loki
   ```

2. In TrueNAS: **Apps → Custom App**. Name it `loki` and paste/upload
   `monitoring/loki/custom-app.yml` into the Custom App YAML field. TrueNAS
   stores this as its internal Compose file; no second config file is needed.
   Keep the host port `3100` and the memory limit (TrueNAS has 15 GiB RAM with
   ~11.7 GiB in ZFS ARC, so do not remove the cap). Bind the published port to
   `192.168.0.236` if you want to limit exposure.
3. Verify from TrueNAS:

   ```bash
   curl -s http://127.0.0.1:3100/ready
   curl -s http://127.0.0.1:3100/metrics | head
   ```

4. In Grafana add a Loki datasource: `http://192.168.0.236:3100`.

Because the MongoDB bootstrap shreds `/etc/mongo-bootstrap.env` after success,
changing `mongo_loki_url` in Terraform will not reconfigure existing nodes.
Enable Alloy with the Ansible role instead:

```bash
ansible-playbook -i home_lab/inventory.ini home_lab/mongodb_monitoring.yml \
  -e mongo_loki_url=http://192.168.0.236:3100/loki/api/v1/push
```

The role renders `/etc/alloy/config.alloy`, enables `alloy.service`, and makes
sure `mongodb_exporter` is still running. It does not touch `mongod`.

Verify on a Mongo node:

```bash
systemctl status alloy
curl -s http://192.168.0.236:3100/ready
```

In Grafana → Explore, select the Loki datasource and query:

```
{job="mongodb"} |= "error"
```

Other log backends would work too (VictoriaLogs, OpenSearch/Elasticsearch), but
Loki is the lightest fit alongside the existing Grafana and baked-in Alloy.

## Files

- `terraform/stacks/mongodb/outputs.tf` — Terraform source for Prometheus labels
- `monitoring/prometheus/mongodb-scrape.yml` — paste-in Prometheus job
- `monitoring/loki/custom-app.yml` — single-file TrueNAS Custom App definition
- `monitoring/loki/config.yaml` — reference copy of embedded Loki config
- `home_lab/roles/monitoring_stack/` — Ansible-managed Prometheus template
- `home_lab/roles/mongodb_monitoring/` — Alloy config + exporter check
- `home_lab/mongodb_monitoring.yml` — playbook for the Mongo nodes
- `home_lab/inventory.ini` — `mongodb_nodes` group
