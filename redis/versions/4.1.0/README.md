## Redis Sentinel

Creates a Redis Sentinel cluster on Control Plane with automatic leader election and failover, and optional scheduled backups to a bucket or a volume set with a job that restores them. With `mode: dev` it runs a single Redis node with no Sentinel instead, for development and testing.

### Architecture

- **Stateful Redis workload** — one primary plus replicas, each on its own volume set; a single node in dev mode.
- **Stateful Sentinel workload** *(production mode only)* — monitors the primary and promotes a replica on failure; clients discover the current primary through it.
- **Secrets** — Redis and Sentinel configuration, plus password secrets created only for a password set in values.
- **Identities and policies** — one identity for Redis, shared by the backup and restore jobs (it also carries the Cloud Account binding when backups go to a bucket), and one for Sentinel in production mode; each policy grants `reveal` on only the secrets its tier needs.
- **Domains** *(optional)* — created when public access is enabled, for external TCP reach.
- **Volume sets** *(optional)* — persistence for Redis, and for Sentinel in production mode.
- **Backup cron workload** (`RELEASE_NAME-redis-backup`, optional) — a scheduled, verified RDB dump to S3, GCS or a volume set.
- **Restore cron workload** (`RELEASE_NAME-redis-restore`, with backups) — suspended; started on demand to restore a backup.
- **Dump volume set** (`RELEASE_NAME-redis-dumps`, with `backup.provider: volume`) — a shared volume set holding the backups.
- **Grafana dashboard** — shipped with the template.

This template does not create a GVC.

### Prerequisites

None for a default install, which runs without a password.

To turn authentication on, the recommended way is a password secret you create **before** install, so the password never enters the release values. Create a dictionary secret with the password under the key `password`; one secret can serve both Redis and Sentinel:

```bash
cpln secret create-dictionary --name my-redis-password --entry password="$(openssl rand -hex 32)"
```

If the secret is missing, the workloads wait without container logs; `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-redis --gvc GVC_NAME -o yaml` names it.

Public access requires a password on every tier you expose (the chart refuses it otherwise). Backups and public access have their own prerequisites; see [Backing Up](#backing-up) and [Public Access](#public-access-external-tcp).

### Important Notes

- **Never turn `redis.multiZone` or `sentinel.multiZone` off once it has been on.** Each replica's volume stays in the zone it was created in, so with multi-zone off a replica whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning one on later is safe. `cpln helm upgrade` does not reuse earlier values, so keep the setting in your values file on every upgrade. To recover, upgrade again with it on, then force a redeployment of the affected workload.
- **`mode: dev` has no failover and is not for production;** with persistence off its data is lost on every restart and upgrade.
- **Do not change the Redis password on a running release,** in values or in the password secret. A restarted replica can no longer authenticate to the master, so the rollout stops advancing; setting the previous password back recovers it. To change the password, uninstall and reinstall.
- **Turn persistence on at install when you can.** Adding it to a running release takes effect only once every node stops, so set `suspend: true` in the same upgrade, then `suspend: false` in the next one. Data held only in memory is lost.
- **The engine is fixed at install.** Valkey cannot read the data files Redis 8 writes, so switching `engine` on a running release crash-loops the nodes (persistence on) or starts them empty (persistence off). Move data between engines with dump/restore or replication.
- **Public access requires a password on each tier you expose.** `redis.publicAccess.enabled` without `redis.auth`, or `sentinel.publicAccess.enabled` without `sentinel.auth`, is refused at render, and so are the shipped `change-me-…` example passwords.
- **Traffic on the public ports is not encrypted.** The password and the data cross the internet in plain text; allow only your clients' addresses in `external_inboundAllowCIDR`.
- **The Redis 8 data modules are not loaded.** The image bundles JSON, Search, Time Series and Bloom, but the chart starts `redis-server` directly, so their commands (`JSON.SET`, `FT.SEARCH`, `TS.ADD`, `BF.ADD`) are refused as unknown.
- **Switching `backup.provider` away from `aws` or `gcp` keeps that provider's cloud access on the Redis identity.** Remove it by editing the identity or reinstalling the release.
- **The backup and restore jobs cannot run while Redis public access is on:** they connect on 6379, and Redis then listens only on 6380 and up. In production mode the restore job also asks Sentinel on 26379, so it cannot run while Sentinel public access is on either.
- **Capacity AI (`redis.capacityAI: true`) restarts the Redis nodes when you turn it on or off**, like any change to the workload.
- **The dump volume set of `backup.provider: volume` is kept on uninstall and keeps being billed** until you delete it (`backup.volume.keepOnUninstall`).

### Mode: production or dev

- **`production`** (default): `redis.replicas` Redis nodes and a Sentinel quorum that fails over automatically.
- **`dev`**: one Redis node that boots as a plain master. **No failover: a restart or reschedule means the database is down until it returns. Not for production.** `redis.replicas` and every `sentinel.*` setting are ignored; Sentinel public access, persistence and auth are refused at render, on install and on upgrade.
- Turn on `redis.persistence.enabled` if dev data must survive restarts and upgrades; see Important Notes for adding it to a running release.
- In dev mode clients connect directly to `RELEASE_NAME-redis.GVC_NAME.cpln.local:6379`; there is no Sentinel to query.

### Moving from dev to production

Set `mode: production` with a `helm upgrade` on the same release. The new replicas copy node 0 first, with or without persistence, while the dev node keeps serving. Node 0 then restarts and Sentinel fails over to one of the new nodes, so the master ends up on node 1 or 2. This failover is expected and keeps the data; Sentinel-aware clients see a write gap of a few seconds. Point clients at Sentinel afterwards (see Connecting).

### Engine: Redis or Valkey

This template runs either server. `engine: redis` is the default and changes nothing.

- **Valkey** is the BSD-3-Clause fork of Redis 7.2, stewarded by the Linux Foundation. There is no paid edition, so nothing — replication, Sentinel, failover — is feature-gated.
- **Both tiers move together.** `engine: valkey` puts the Redis *and* Sentinel workloads on `valkeyImage`; `redis.image` and `sentinel.image` are then ignored. Running different engines on the two tiers is not supported.
- **Nothing else in the chart changes.** The Valkey image ships `redis-server`, `redis-cli` and `redis-sentinel` compatibility symlinks, so every command, config directive and health probe here is identical on both engines. `redis.serverCommand` stays `redis-server` on both.
- **Only the Debian-based Valkey tags are supported.** The `-alpine` tags have no bash, and this chart's readiness and liveness probes are bash scripts.
- **`INFO` reports `redis_version:7.2.4` on Valkey** for client compatibility. To see what is actually running, read `server_name` and `valkey_version`. The marketplace card still shows the Redis `appVersion` — a chart's appVersion is a constant and cannot follow a values knob.
- **Do not set `dual-channel-replication-enabled yes` via `extraArgs` on Valkey** — a [known upstream defect](https://github.com/valkey-io/valkey/issues/2338) makes Sentinel see duplicate replicas.

### Configuration

**Mode** — set at the top of the values:
```yaml
mode: production                  # production | dev. dev = ONE Redis node, NO Sentinel, no failover: development and testing only
```

**Engine** — which server both tiers run:
```yaml
engine: redis                     # redis | valkey
# Used for BOTH tiers when engine is valkey; redis.image / sentinel.image are
# then ignored. Only the Debian-based tags are supported.
valkeyImage: valkey/valkey:8.1.13
```

**Suspend** — stops every workload in the release (Redis, Sentinel and the backup job; the restore job runs only when you start it) without deleting anything:
```yaml
suspend: false                    # true = stop all nodes; volume sets and secrets are kept
```
With persistence on, the data on the volume sets is reloaded when you set it back to `false`; without persistence, the data is lost.

**Redis and Sentinel** — set replicas, resources, and timeouts for each. Sentinel replicas must be an odd number for quorum. In dev mode `redis.replicas` and the `sentinel` block are ignored:
```yaml
redis:
  replicas: 3                     # ignored in dev mode (always 1)
  resources:
    minCpu: 80m
    minMemory: 128Mi
    maxCpu: 200m
    maxMemory: 256Mi
  capacityAI: false # true: the platform sizes each Redis node from its usage, between the min and max above

sentinel:
  replicas: 3
  quorumAutoCalculation: true  # calculates as (replicas/2)+1
```

`redis.capacityAI: true` lets the platform size each Redis node between `redis.resources.minCpu` / `minMemory` and the maximums; the CPU minimum may then be more than 4 times below the maximum. It applies to the Redis workload only.

**Authentication** — off by default; enable one method per tier. In production mode apply the same config under both `redis.auth` and `sentinel.auth`; dev mode uses `redis.auth` only and refuses `sentinel.auth`. Recommended — read the password from the secret created in [Prerequisites](#prerequisites):
```yaml
redis:
  auth:
    fromSecret:
      enabled: true
      name: my-redis-password   # dictionary secret; must exist before install
      passwordKey: password     # key holding the password

sentinel:
  auth:
    fromSecret:
      enabled: true
      name: my-redis-password   # the same secret can serve both tiers
      passwordKey: password
```
Still supported, but less secure — a password in values is stored in the Helm release:
```yaml
redis:
  auth:
    password:
      enabled: true
      value: change-me-redis-password
```
Set the password at install. Nodes read the secret only when they start, so a new value reaches them only after `cpln workload force-redeployment`, and that is a password change on a running release (see Important Notes). With Sentinel persistence on, Sentinel also keeps the password it wrote at its first start.

**Persistence** — disabled by default. Enable to attach a persistent volume to Redis:
```yaml
redis:
  persistence:
    enabled: true
    volumes:
      data:
        initialCapacity: 10
        performanceClass: general-purpose-ssd  # or high-throughput-ssd (min 200 GB)
        fileSystemType: ext4
```

With persistence enabled, each node removes leftover temporary RDB and AOF-rewrite files from the volume before Redis starts, so files from an interrupted sync never accumulate.

**Probe tuning for large datasets** — the startup probe window is derived from the readiness probe:
```
startup window = initialDelaySeconds + (30 × periodSeconds)
```
The default (`10 + 30×5 = 160s`) is sufficient for small datasets. With persistence enabled and a large dataset, replicas must load their local AOF before syncing — which can take 60–120s or more — leaving little time for the actual RDB transfer. Increase `periodSeconds` to extend the window:
```yaml
redis:
  probes:
    readiness:
      initialDelaySeconds: 35  # clears the AOF load window
      periodSeconds: 20         # startup window = 35 + (30×20) = 635s (~10 min)
```

**Metrics exporter** — disabled by default. When enabled, a `redis_exporter` sidecar is added to each Redis pod. Control Plane scrapes `:9121/metrics` automatically every 30 seconds and makes the metrics available in the console:
```yaml
redis:
  exporter:
    enabled: true
```
Use `dropMetrics` to filter high-cardinality series before they are stored (regex patterns matched against metric names):
```yaml
redis:
  exporter:
    dropMetrics:
      - "redis_commands_latencies_usec_bucket"
      - "redis_latency_percentiles_usec"
```

**Grafana Dashboard** — opt-in, k8s clusters only. When enabled, a `GrafanaDashboard` CRD is provisioned via the [Grafana Operator](https://grafana.github.io/grafana-operator/) and automatically appears in your Grafana instance:

```yaml
grafana:
  dashboard:
    enabled: true
  folder: Redis                 # Grafana folder the dashboard is placed in
  datasource: metrics           # name of the Prometheus datasource in your Grafana instance
  instanceSelector:
    matchLabels:
      dashboards: grafana       # must match the label on your Grafana CR
```

On Control Plane's managed platform where no Grafana Operator is present, leave this disabled — the `GrafanaDashboard` CRD will have nothing to reconcile it.

**Prerequisites:**

1. **Grafana Operator installed** in your Kubernetes cluster. The operator must be configured with your Grafana instance URL and a Grafana service account API token (not a Control Plane token):

```bash
kubectl create secret generic grafana-admin-credentials \
  --from-literal=GF_SECURITY_ADMIN_USER=admin \
  --from-literal=GF_SECURITY_ADMIN_PASSWORD=<grafana-api-token> \
  -n grafana-operator
```

2. **A Grafana CR** with a label matching `grafana.instanceSelector.matchLabels`. For example:
```yaml
apiVersion: grafana.integreatly.org/v1beta1
kind: Grafana
metadata:
  name: grafana
  labels:
    dashboards: grafana
spec:
  external:
    url: https://your-org.grafana.cpln.io
    adminPassword:
      name: grafana-admin-credentials
      key: GF_SECURITY_ADMIN_PASSWORD
```

**Included panels:**
- CPU Usage (`cpu_used`) — always included
- Memory Usage (`mem_used`) — always included
- Connected Clients, Redis Memory, Commands/sec, Cache Hit Rate — included when `redis.exporter.enabled: true`

The dashboard includes template variables for datasource, GVC, workload, and replica so you can filter by deployment without editing the dashboard.

**Firewall** — set the internal access scope for each tier:
```yaml
redis:
  firewall:
    internal_inboundAllowType: same-gvc  # same-gvc, same-org, or workload-list

sentinel:
  firewall:
    internal_inboundAllowType: same-gvc
```

With `workload-list` and backups on, add `//gvc/GVC_NAME/workload/RELEASE_NAME-redis-backup` and `//gvc/GVC_NAME/workload/RELEASE_NAME-redis-restore` to `redis.firewall.inboundAllowWorkload`, and in production mode add the restore workload to `sentinel.firewall.inboundAllowWorkload` too: the jobs connect like any other workload.

### Public Access (External TCP)

Redis and Sentinel can be exposed over the internet via TCP using Control Plane's domain resource with per-replica port routing. Sentinel public access is production mode only; dev mode refuses it.

#### Prerequisites

1. **A domain you control** with DNS managed by your registrar (e.g. Cloudflare)
2. **Dedicated Load Balancer** enabled on your GVC — required for arbitrary TCP port routing. Enable this under your GVC settings in the Control Plane console.
3. **DNS records added before deploying** — Control Plane will reject the domain resource on first deploy if ownership has not been proven. Add the following records in your DNS provider for each address before running the deployment. **Disable proxying** (e.g. Cloudflare's orange cloud) — TCP traffic must pass through directly:

| Type | Name | Value |
|------|------|-------|
| TXT | `_cpln-<subdomain>` | your Control Plane org name or org ID (either is accepted) |
| CNAME | `<subdomain>` | `<gvc-alias>.cpln.app` |

Your GVC alias is visible in the Control Plane console under GVC settings. The TXT record proves domain ownership — without it, the first deploy will fail with an `Unable to apply domain` error.

#### Configuration

Enable `publicAccess` for Redis and/or Sentinel (production mode only) and set a subdomain you own. Each exposed tier needs a password; the chart refuses public access without one:

```yaml
redis:
  auth:
    fromSecret:
      enabled: true
      name: my-redis-password             # dictionary secret; must exist before install
      passwordKey: password
  publicAccess:
    enabled: true
    address: redis.your-domain.com
  firewall:
    internal_inboundAllowType: same-gvc
    external_inboundAllowCIDR: "203.0.113.0/24"  # your clients' addresses, comma-separated

sentinel:
  auth:
    fromSecret:
      enabled: true
      name: my-redis-password             # the same secret can serve both tiers
      passwordKey: password
  publicAccess:
    enabled: true
    address: redis-sentinel.your-domain.com
  firewall:
    internal_inboundAllowType: same-gvc
    external_inboundAllowCIDR: "203.0.113.0/24"
```

Use `0.0.0.0/0` only for clients whose addresses you cannot know; the password is then the only protection.

When enabled, a Control Plane `domain` resource is created for each address. Port mapping is one port per replica:
- **Redis**: ports `6380`, `6381`, ... (replica 0, 1, ...)
- **Sentinel**: ports `26380`, `26381`, `26382`, ... (replica 0, 1, 2, ...)

After DNS propagates, the domain status in Control Plane will show **Ready**. You can verify the full DNS chain resolves correctly with:

```bash
dig <subdomain>.your-domain.com CNAME   # should return <gvc-alias>.cpln.app
dig <gvc-alias>.cpln.app               # should return an IP address
```

#### Connecting Externally (Public Access Enabled)

```bash
export REDISCLI_AUTH='<password>'   # redis-cli sends it as AUTH

# Redis replica 0
redis-cli -h redis.your-domain.com -p 6380 ping

# Redis replica 1
redis-cli -h redis.your-domain.com -p 6381 ping

# Sentinel replica 0
redis-cli -h redis-sentinel.your-domain.com -p 26380 ping
```

Without the password, every command returns `NOAUTH Authentication required.`

### Connecting

Redis is accessible internally on port 6379:
```
RELEASE_NAME-redis.GVC_NAME.cpln.local:6379
```

Sentinel (production mode) is accessible on port 26379:
```
RELEASE_NAME-sentinel.GVC_NAME.cpln.local:26379
```

To route writes to the current master:
```bash
MASTER_INFO=$(redis-cli -h RELEASE_NAME-sentinel.GVC_NAME.cpln.local -p 26379 SENTINEL get-master-addr-by-name mymaster)
MASTER_HOST=$(echo $MASTER_INFO | cut -d' ' -f1)
MASTER_PORT=$(echo $MASTER_INFO | cut -d' ' -f2)
redis-cli -h $MASTER_HOST -p $MASTER_PORT SET my-key "value"
```

### Backing Up

Set `backup.enabled` to `true`, choose where the backups go, and set your schedule:

```yaml
backup:
  enabled: false
  image: ghcr.io/controlplane-com/backup-images/redis-backup:8.12.0 # for Redis 8.12 and Valkey 8.1; it restores into these, not into an older Redis
  schedule: "0 2 * * *"   # daily at 2am UTC

  resources:
    cpu: 100m
    memory: 128Mi

  restore: # the suspended restore job (RELEASE_NAME-redis-restore)
    resources: # the job loads the whole dataset into memory, and writes the uncompressed dump to its disk first
      cpu: 200m
      memory: 512Mi

  provider: aws # options: aws, gcp, volume

  aws:
    bucket: my-backup-bucket
    region: us-east-1
    cloudAccountName: my-backup-cloudaccount
    policyName: my-backup-policy
    prefix: redis/backups # folder name where your backups will be stored

  gcp:
    bucket: my-backup-bucket
    cloudAccountName: my-backup-cloudaccount
    prefix: redis/backups # folder name where your backups will be stored

  volume: # a shared volume set in this GVC, instead of a bucket (provider: volume)
    capacity: 10 # GiB (minimum is 10)
    keepOnUninstall: true # keep the dump volume set, and the backups on it, when the release is uninstalled
    existingVolumeset: "" # mount this volume set instead of creating one

  retention: # provider volume only: the backup job deletes old backups after each backup
    keepDaily: 7 # the newest backup of each of the last 7 days that have one
    keepWeekly: 4 # the newest backup of each of the last 4 weeks that have one
    maxAgeHours: 36 # safety limit: delete only when the newest verified backup is newer than this
```

Each backup is the server's RDB snapshot, gzip compressed (`redis-TIMESTAMP.rdb.gz`): every database with its keys and their expiry times, and the function libraries. It holds no configuration, users (ACL) or passwords. The job checks the dump while it writes it, and once the stored copy is verified it writes `BACKUP_FILE.rdb.gz.manifest.json` next to it. A dump without a manifest is a failed run, or was taken by a version before 4.1.0.

A volume set needs nothing created first; a bucket needs the steps under AWS S3 or GCS.

#### Volume set (no bucket)

With `backup.provider: volume` the chart creates a shared volume set, `RELEASE_NAME-redis-dumps`, and the backup job writes each dump and its manifest to the folder `RELEASE_NAME-redis` on it. No cloud account, bucket or credential is involved, and the backup job has no outbound internet access.

```yaml
backup:
  enabled: true
  provider: volume
  volume:
    capacity: 10
```

- **The backup job deletes old backups itself.** After each backup it keeps the newest verified backup of each of the last `backup.retention.keepDaily` days and `keepWeekly` weeks and deletes the rest. `maxAgeHours` is a safety limit: the job deletes nothing unless its newest verified backup is newer than that.
- **Size it for the backups you keep.** With the defaults and a daily schedule that is up to 11 dumps; nothing is deleted until backups exist on `keepDaily` different days. For a volume set the chart created, each run logs `Volume usage: N MiB of N GiB` and warns from 80%. A full volume refuses the write, and the backup fails without leaving a partial dump. To grow an existing volume, run `cpln volumeset expand RELEASE_NAME-redis-dumps --gvc GVC_NAME --location LOCATION --new-size 20`, and set `backup.volume.capacity` to the same number: the value alone only sizes a new volume.
- **The volume set outlives the release.** With `backup.volume.keepOnUninstall: true` (the default), `cpln helm uninstall` leaves `RELEASE_NAME-redis-dumps` in the GVC, and it is billed until you delete it: `cpln volumeset delete RELEASE_NAME-redis-dumps --gvc GVC_NAME`.
- **Reuse a volume set with `backup.volume.existingVolumeset`.** The chart then creates none and mounts the one you name. Use it to install again after an uninstall (an install under the same release name fails while the kept volume set exists, unless you set this), and to restore another release's backups into a new one (see [Restoring a Backup](#restoring-a-backup)). A release never deletes a volume set it mounts this way.
- **A bucket is the safer place for production backups.** Deleting the GVC deletes the volume set and every dump on it, the volume takes no snapshots, and nothing stops a job that mounts it from deleting dumps. In a GVC with several locations each location has its own volume. A BYOK location needs shared storage set up before it can hold a shared volume set.

#### AWS S3

For the backup cron job to access an S3 bucket, complete the following in your AWS account first:

1. Create your bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `backup.aws.cloudAccountName` to its name.

3. Create a new IAM policy with the following JSON (replace `YOUR_BUCKET_NAME`) and set `backup.aws.policyName` to match:

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "s3:GetObject",
                "s3:PutObject",
                "s3:DeleteObject",
                "s3:ListBucket",
                "s3:GetObjectVersion",
                "s3:DeleteObjectVersion",
                "s3:GetBucketLocation",
                "s3:AbortMultipartUpload",
                "s3:ListBucketMultipartUploads",
                "s3:ListMultipartUploadParts"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

#### GCS

For the backup cron job to access a GCS bucket, complete the following in your GCP account first:

1. Create your bucket. Set `backup.gcp.bucket` to its name.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `backup.gcp.cloudAccountName` to its name.

**Important**: You must add the `Storage Admin` role when creating your GCP service account.

#### Backup retention

With `backup.provider: volume` the backup job prunes old backups itself (see above); the rest of this section is for buckets. On a bucket the backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy with its manifest next to it (the same prefix, so one rule covers both), so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

The rules below use the default prefix `redis/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"redis/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["redis/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["redis/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

### Restoring a Backup

#### With the restore job

The release has a suspended job, `RELEASE_NAME-redis-restore`, whenever backups are on. It copies a verified backup into this release's master while the release stays up: in production mode it asks Sentinel for the master, in dev mode it uses the single node. Start it, then read its result and log:

```bash
cpln workload cron start RELEASE_NAME-redis-restore --gvc GVC_NAME --location LOCATION

cpln workload cron get RELEASE_NAME-redis-restore --gvc GVC_NAME

cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-redis-restore"}' --since 15m
```

The job picks the newest backup that has a manifest, reads it in full and compares its size and checksum with the manifest. It then loads the dump into a temporary server inside the job and copies every key to the master, with its remaining time to live, and the function libraries; the replicas receive them by replication. The run is `Successful` and the log ends with `RESTORE COMPLETE` when every key was accepted; otherwise the last line is `RESTORE FAILED:` with the reason.

- **It restores into an empty server.** If any database already holds a key, the job refuses. Restore into a new release, or see `RESTORE_ALLOW_NONEMPTY` below.
- **Give the job memory for the whole dataset.** It holds every key in memory and first writes the uncompressed dump to its own disk. Before you start it, raise `backup.restore.resources.memory` to at least the memory your data uses in Redis.
- **Configuration, users (ACL) and passwords are not in a backup,** so the release keeps its own. Search indexes are not copied.
- **The server must read Redis 8.12's format.** A release whose `redis.image` is older than 8.12 (for example `redis:7.4`) is refused with a message. A Valkey release (`engine: valkey`) restores backups taken from Valkey, and refuses one taken from Redis 8.12. A backup taken from Valkey restores into Redis 8.12.
- **The job connects like any other workload.** See Firewall under [Configuration](#configuration) for `workload-list`, and [Important Notes](#important-notes) for public access.

Add `--env NAME=VALUE` to the `cron start` command to change what is restored:

| Variable | Use |
|---|---|
| `RESTORE_DUMP` | The backup to restore, by file name (`redis-2027-01-31T02-00-00Z.rdb.gz`). Default: the newest verified backup. |
| `RESTORE_FROM` | Read another release's backups: `OTHER_RELEASE-redis` on a dump volume set this release mounts, or another `prefix` in the same bucket. |
| `RESTORE_ALLOW_UNVERIFIED` | `true`, together with `RESTORE_DUMP`, restores a backup that has no manifest (taken by a version before 4.1.0). It must still be a complete RDB file. The job never picks a backup without a manifest by itself. |
| `RESTORE_ALLOW_NONEMPTY` | `true` restores into a server that holds keys. Each key in the backup replaces the key of the same name; other keys are kept. |

To restore another release's volume backups into a new release, install the new release with `backup.volume.existingVolumeset=OLD_RELEASE-redis-dumps`, wait until Redis is ready, then start its restore job with `--env RESTORE_FROM=OLD_RELEASE-redis`.

#### By hand

Each backup is a standard gzipped RDB file (`redis-TIMESTAMP.rdb.gz`). To use one without the restore job, download it from the bucket, decompress it and start a standalone Redis or Valkey server with AOF disabled and the file in place as its `dump.rdb` (for example locally with Docker). From there, inspect the data or copy it into your release with your own tooling. A backup on a volume set is restored with the restore job.

- Placing a `dump.rdb` in the release's data directory has no effect: the nodes run with AOF enabled, and Redis loads the AOF at startup.
- `redis-cli --rdb FILE` downloads a dump from a server; it does not load one, and pointing it at your backup file overwrites it.

### Upgrading

- **From 4.0.x (4.1.0):** a release without backups upgrades with no change. With backups on:
  - The backup image moves from `redis-backup:1.0.x` to `redis-backup:8.12.0`. Backups keep going to the same bucket and prefix under the same file names; each is now verified and gets a manifest next to it. If your values file sets `backup.image`, remove that line: the earlier image has no restore command and cannot write to a volume set.
  - A suspended restore job, `RELEASE_NAME-redis-restore`, is added. It restores a backup taken before this version only with `RESTORE_DUMP` and `RESTORE_ALLOW_UNVERIFIED=true` (see [Restoring a Backup](#restoring-a-backup)).
  - The `RELEASE_NAME-redis-backup-config` secret and the `RELEASE_NAME-redis-backup-policy` policy are removed: the backup job reads the bucket name from its own settings, and the Redis policy already covers the password secrets. No action is needed.
  - With `workload-list` firewalls, add the restore workload to the lists (see Firewall under [Configuration](#configuration)).
- **From 4.0.1 (4.0.2):** `redis.image` and `sentinel.image` are pinned to `redis:8.12.2` instead of the floating `redis:8`, so a restart never changes the server version. Nodes that last started on an earlier Redis 8 restart on 8.12.2 during the upgrade. Like the move to Redis 8, this is one-way: an earlier 8.x image cannot load data that 8.12 has written, so snapshot the volume set first if you want a rollback path.
- **From 3.9.2 (4.0.0):** public access now requires a password on each exposed tier, and the example passwords this chart has shipped (`change-me-redis-password`, `change-me-sentinel-password`, and `your-password` from 3.0.0 to 3.4.3) count as none. A release without public access, or with a password of its own on every public tier, upgrades with no change. Any other release with public access on is refused at render:
  - **Dev mode:** set `redis.auth.fromSecret` (or `redis.auth.password` with a value of your own) in the same upgrade; the single node restarts with it.
  - **Production mode:** turning authentication on, or changing the password, in a running release stops the rollout, because restarted nodes cannot replicate from a primary that has not restarted yet. Reinstall instead:
    1. Copy the data from a client your inbound CIDRs allow: `redis-cli -h redis.your-domain.com -p 6380 -a '<current password, if any>' --rdb dump.rdb`. The chart's backup and restore jobs cannot run while Redis public access is on: they connect on 6379, and Redis then listens only on 6380 and up.
    2. Uninstall the release, and install 4.0.0 with `redis.auth` and `sentinel.auth` set.
    3. Load `dump.rdb` with your own tooling, as under By hand in [Restoring a Backup](#restoring-a-backup).

    Until then, keep the release on its installed version and limit `external_inboundAllowCIDR` to your clients' addresses.
- **From 3.4.x:** the default image is Redis 8, which reads 7.4 data directly. The upgrade is one-way: once a node writes under Redis 8, a 7.4 image cannot load its data. Snapshot the volume set first if you want a rollback path, or pin `redis.image` and `sentinel.image` to `redis:7.4`.
- **From 3.5.0:** the backup identity carries only the bucket-scoped policy you supply. Make sure your IAM policy has the full action list under [AWS S3](#aws-s3) before upgrading.
- **From 3.9.1:** this version removes the `cpln-connector` AWS policy from the backup identity, which now carries only your bucket-scoped policy. No action is needed.
- **From 3.5.1:** resource blocks that expose both a reservation and a limit name the limit `maxCpu`/`maxMemory`. Rename `cpu`/`memory` in those blocks; an upgrade that still uses the old names is refused at render. Blocks that expose only a limit keep `cpu`/`memory`.

### Supported External Services
- [Redis Documentation](https://redis.io/docs/)
- [Redis Sentinel Documentation](https://redis.io/docs/latest/operate/oss_and_stack/management/sentinel/)
- [Valkey Documentation](https://valkey.io/topics/)
- [Valkey Sentinel](https://valkey.io/topics/sentinel/)
- [Migrating between Redis and Valkey](https://valkey.io/topics/migration/)

### Release Notes
See [RELEASES.md](https://github.com/controlplane-com/templates/blob/main/redis/RELEASES.md)
