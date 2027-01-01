# PostgreSQL Multi-Location

One PostgreSQL 17 Patroni cluster whose members span locations: a single primary, asynchronous
streaming replicas elsewhere, and automatic promotion of a replica in a surviving location when the
primary's location is lost. For a single-location cluster, use `postgres-highly-available` instead.

## Architecture

- **No GVC** — this chart deploys into the **existing** GVC you install into. Every location in `global.locations` must already be one of that GVC's locations.
- **Patroni workload** (`{release}-postgres`, stateful) — PostgreSQL 17 + Patroni, one or more members per location. Reachable only from this release's own workloads while the proxy is on; the Patroni REST API refuses changes without credentials.
- **HAProxy workload** (`{release}-postgres-proxy`, standard) — one tier per location, every one routing to the single current primary. Optional (`proxy.enabled`).
- **PgBouncer workload** (`{release}-postgres-pgbouncer`, standard) — one tier per location, pooling into HAProxy. Optional (`pgbouncer.enabled`).
- **Logical backup workload** (`{release}-postgres-backup`, cron) — nightly `pg_dumpall` to object storage or to a volume set (`{release}-postgres-dumps`), in one location. Optional (`backup.mode: logical`).
- **Restore workload** (`{release}-pg-restore`, cron, suspended) — replays a logical backup into the cluster when you start it. Present with `backup.mode: logical`.
- **WAL-G sidecar** — continuous WAL archiving plus periodic base backups from whichever member is primary. Optional (`backup.mode: wal-g`).
- **Volume set** (`{release}-postgres-vs`) — `PGDATA`, `ext4`. Snapshotted daily and kept 7 days by default (`volumeset.snapshots`); uninstalling takes one final snapshot.
- **etcd** (`etcd-multi-location` subchart) — the consensus store, one member per location, reachable only from the Patroni workload.
- **Identity, policies and secrets** — `reveal` on exactly the secrets this release uses, `view` on exactly the one install GVC (for the boot-time location check), plus a bucket-scoped cloud binding when backups are on.

## Prerequisites

1. **An existing GVC with at least 2 locations, and `global.locations` set to match it.** This
   chart does not create a GVC — it deploys into the one you install into. The platform does not
   validate the pairing in either direction, so the chart closes both:
   - A GVC location this release does not list runs **nothing** (its deployment reads
     `This workload location is deactivated because maxScale is set to 0`).
   - A `global.locations` entry the GVC does not have is accepted and stored by the platform, and
     is simply inert. The members read the GVC at boot and **refuse to bootstrap** in that state,
     naming the missing location. On an already-initialised cluster they log a warning and keep
     serving instead — a location removed from a GVC looks exactly like a location that is down.

2. **A database credentials secret — create it BEFORE installing.** A `dictionary` secret with
   exactly the keys `username`, `password` and `database`. If it does not exist at install time the
   deployment wedges waiting on it and looks broken.

   ```bash
   cpln secret create-dictionary --name my-postgres-credentials \
     --entry username=postgres \
     --entry password="$(openssl rand -hex 24)" \
     --entry database=mydb
   ```

   Then set `postgres.credentialsSecretName` to that name. Reveal it later with
   `cpln secret reveal my-postgres-credentials -o yaml`. `database` may use letters, digits
   and `_` in any order (it may start with a digit), up to 63 characters. It is used exactly as written,
   capitals included, so clients connect with the same spelling.

3. **For backups only** — a bucket and, for AWS or GCP, a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account). Supported providers:
   - **AWS S3** — bucket + cloud account + a bucket-scoped IAM policy.
   - **Google Cloud Storage** — bucket + cloud account with the Storage Admin role.
   - **MinIO / S3-compatible** — bucket + endpoint + a credentials secret. No cloud account.

   See [Storage setup](#storage-setup) for the exact steps per provider.

## How many locations do you need?

The consensus store commits a write only when a **majority** of its members agree, and it runs one
member per location. That arithmetic — not Postgres — decides what survives.

| Locations | Majority | Location losses survived | What happens when one location is lost |
|---|---|---|---|
| **2** | 2 | **0** | The surviving replica **holds current data but stays read-only**. Promotion is **manual** — see Recovering from a lost location. |
| **3** | 2 | **1** | **Automatic failover.** A replica in a surviving location is promoted and every proxy re-routes to it. |
| **5** | 3 | **2** | Survives losing **two** locations. |

With N locations you survive `floor((N-1)/2)` losses, so an even count buys nothing over the odd
count below it. Two locations cannot form a symmetric quorum, which is why that topology is a warm
standby rather than an automatic-failover cluster.

## Upgrading from 3.1.0

3.1.1 changes how the members start after a restart of the whole cluster, such as an upgrade. A member with existing data that finds no leader first compares its newest timeline and WAL position with the other members' through etcd. The member with the newest data starts first and becomes the primary, and the others join it. Before, the first member to start could become primary with older data; a member holding newer data then stopped replicating for good. When a leader is already running, or a location does not answer within 30 s, the members start as before. The upgrade restarts every member, so stop writes before you start.

## Upgrading from 3.0.3

3.1.0 moves the logical backup image to `postgres-backup:17.3.0`, which checks each dump and writes a manifest next to it, and adds a suspended restore job, `{release}-pg-restore`, when logical backups are on. PostgreSQL, Patroni and your data are unchanged, and the members are not restarted unless you change their values.

## Upgrading from 3.0.2

3.0.3 moves the database image to `controlplanecorporation/patroni-postgres:0.8.1` (0.8 with the Brotli security update, CVE-2026-111497) and the backup image to `postgres-backup:17.2.0`. PostgreSQL, Patroni and your data are unchanged. The upgrade restarts the Patroni members, which interrupts writes in every location, and writes acknowledged while it rolls can be lost, so stop writes before you start and keep them stopped until the cluster is healthy. If your values pin `image` to `0.8`, change it to `0.8.1` or remove it.

## Upgrading from 2.x

3.0.0 locks down the cluster's internals. `helm upgrade` in place; there is nothing to add to your values.

- **Only this release's own workloads can reach the PostgreSQL members directly** (port 5432 and the
  Patroni REST API on 8008) while `proxy.enabled` or `pgbouncer.enabled` is on. A client that connects to
  a member by its `replica-{i}.{release}-postgres…` address from outside the release stops working:
  point it at the proxy or the pooler (see Connecting). `internalAccess` now applies to the proxy and
  PgBouncer only; with both off, the members are the entry point and keep it.
- **Only the Patroni workload can reach etcd.** Anything else that read or wrote etcd stops working.
  `etcd.internalAccess` is no longer a setting; the chart sets it.
- **The Patroni REST API needs credentials for anything that changes the cluster** (switchover,
  failover, restart, reinitialize, `PATCH /config`): user `patroni`, password = the `password` key of
  the credentials secret. Reads (`GET /cluster`, `/config`, `/primary`, the health endpoints) stay
  open. `patronictl` picks the credentials up from its config file.
- **The database password is removed from the Patroni configuration in etcd.** Clusters created before
  3.0.0 stored it there, readable by anyone who could reach `GET /config`; the members delete it on
  their first start after the upgrade. Check with the `GET /config` command under
  [Operating the cluster](#operating-the-cluster): the output has no `authentication` key.
- Like every upgrade of this chart, it restarts all members together: stop writes first (see Important Notes).

## Upgrading from 2.0.0

2.0.1 moves the default image to `controlplanecorporation/patroni-postgres:0.8`, which carries
pgvector 0.8.7 and fixes CVE-2026-103484 (a database user who can create an IVFFlat index can run
arbitrary code). It also changes how the HAProxy tier starts: a new proxy no longer waits for every
member, and the old proxies keep serving until a new one is up. Nothing for you to do.

- `helm upgrade` in place. The fix is in the server library and applies on the upgrade's restart,
  which, like every upgrade of this chart, interrupts writes in every location for about two minutes
  and writes acknowledged while it rolls can be lost (see Important Notes). Stop writes before you start
  and keep them stopped until the cluster is healthy.
- Existing data and indexes need nothing.
- `\dx` keeps reporting the old `vector` version until you run `ALTER EXTENSION vector UPDATE;` in
  each database that has the extension; that only updates the recorded version.
- If your values pin `image` to `controlplanecorporation/patroni-postgres` 0.7 or earlier, the chart
  refuses to render: set it to `0.8`, or remove `image` from your values.

## Upgrading in place from 1.1.0

A plain `helm upgrade` from 1.x deletes the GVC the old release created, with everything in it. These
steps keep the GVC, the cluster and its data volumes:

```bash
cpln helm get values RELEASE_NAME > values-old.yaml
curl -fsSLO https://raw.githubusercontent.com/controlplane-com/templates/main/scripts/keep-gvc.py
python3 keep-gvc.py RELEASE_NAME            # shows what it will change
python3 keep-gvc.py RELEASE_NAME --apply
# write values-new.yaml from values-old.yaml (below)
cpln helm upgrade RELEASE_NAME oci://ghcr.io/controlplane-com/templates/postgres-multi-location --version 2.0.1 --gvc OLD_GVC_NAME -f values-new.yaml
```

- **`--gvc` is the GVC the old release created** (`global.gvc.name` in `values-old.yaml`, `postgres-multi-location-gvc` if you never set it), not the GVC you ran the original install against.
- **The upgrade output must include `Skipped deletion of /org/ORG_NAME/gvc/OLD_GVC_NAME`.** If it does not, stop: the GVC was not protected.

Write `values-new.yaml` from `values-old.yaml`. `cpln helm get values` returns only what you set, so
write out the locations even if you used the 1.x default (shown):

```yaml
global:
  locations:          # was global.gvc.locations; copy the list exactly as it is
    - name: aws-us-east-1
      replicas: 1
    - name: aws-eu-central-1
      replicas: 1
    - name: aws-us-west-2
      replicas: 1
  # delete global.gvc entirely; the chart refuses to render while it is present
# image: delete it, or set controlplanecorporation/patroni-postgres:0.8.1 (the chart refuses 0.7 and earlier)
```

Keep every other key as it is, including `postgres.credentialsSecretName`, and keep the location list
unchanged. All Postgres members and etcd members restart together, so **stop writes for the upgrade**:
writes fail until the cluster is back, and writes acknowledged while it rolls can be lost
(see Important Notes). Keep writes stopped until the cluster is healthy.

Afterwards the GVC belongs to you rather than to the release: `helm uninstall` leaves it in place, and
you delete it with `cpln gvc delete OLD_GVC_NAME` when you no longer need it. Details:
[scripts/README.md](https://github.com/controlplane-com/templates/blob/main/scripts/README.md).

## Migrating from 1.x

**1.x created its own GVC. 2.0.0 does not — it deploys into the GVC you install it into.**

**Never run a plain `helm upgrade` from 1.x onto 2.x** — follow [Upgrading in place from 1.1.0](#upgrading-in-place-from-110)
above, or migrate to a new release as described here. A plain upgrade drops `kind: gvc` from the release
manifest, and Helm deletes what a chart no longer declares — which destroys that GVC and **every
workload, volume set and identity inside it**, including this cluster's data volumes. It happens within seconds, and
the upgrade still prints **`upgraded successfully`**.

The chart therefore **refuses to render** if your values still carry the 1.x `global.gvc` key. That
guard cannot fire on an upgrade run with *no* values at all, which sees only 2.0.0's defaults — so
the procedure below is the safety, not the guard.

To migrate to a **new release** instead:

1. Take a backup of the 1.x cluster (`backup.mode: logical`, or a manual `pg_dumpall`).
2. Rename `global.gvc.locations` to `global.locations` in your values and delete `global.gvc.name`.
   Every location listed must exist in the GVC you are installing into.
3. Install 2.0.0 as a **new release** into an **existing** GVC — not the GVC the 1.x release created,
   which is still owned by that release.
4. Restore the dump into the new cluster and move your applications' connection strings over.
5. `cpln helm uninstall` the old release, which takes the GVC it created with it.

## Configuration

### Locations

```yaml
# This chart deploys into the GVC you install into — it does NOT create one.
# Every location listed here MUST already exist in that GVC.
#
# Lives under `global` so the bundled etcd-multi-location subchart gets the same
# list automatically — the two lists can then never be edited apart.
#
# Minimum 2 locations. 3 gives automatic failover, 5 survives losing two;
# 2 gives a warm standby with MANUAL promotion. See the table above.
# `replicas` is Patroni members per location; etcd always runs 1 per location.
global:
  locations:
    - name: aws-us-east-1
      replicas: 1
    - name: aws-eu-central-1
      replicas: 1
    - name: aws-us-west-2
      replicas: 1
```

### PostgreSQL / Patroni

```yaml
image: controlplanecorporation/patroni-postgres:0.8.1

resources:
  minCpu: 500m
  minMemory: 1Gi
  maxCpu: 1
  maxMemory: 2Gi

capacityAI: false # true: the platform sizes each member from its usage, between the min and max above

postgres:
  # REQUIRED PREREQUISITE SECRET — CREATE IT BEFORE YOU INSTALL.
  # A `dictionary` secret holding exactly three keys: `username`, `password` and
  # `database`. If it does not exist at install time the deployment WEDGES
  # waiting on it and looks broken. See Prerequisites in the README for the
  # exact `cpln secret create-dictionary` command.
  credentialsSecretName: my-postgres-credentials

# Preferred location for the primary. It does three things:
#   1. On a FRESH install it decides where the primary starts — members in other
#      locations wait up to 90s for this one to initialise the cluster first.
#      If it is down or slow they bootstrap anyway (logged as a WARNING) and the
#      primary starts elsewhere; move it later with patronictl switchover.
#   2. It biases FAILOVER elections toward this location (failover_priority).
#   3. CHANGING IT ON A LIVE CLUSTER MOVES THE LEADER: the value is baked into
#      the startup script, so editing it restarts every member (~2 min of
#      interrupted writes) and the election that follows picks this location.
#      To move a primary WITHOUT a restart, use patronictl switchover.
# Empty = no preference, and the primary starts wherever a member gets there first.
primaryLocation: ""

volumeset:
  capacity: 10 # initial capacity in GiB (minimum is 10)
  autoscaling:
    enabled: false
    maxCapacity: 100 # GiB, when autoscaling is enabled
    minFreePercentage: 10 # free-space trigger
    scalingFactor: 1.2 # growth multiplier
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept

# Who may connect to the client entry points: the proxy and PgBouncer. The
# Patroni members admit only this release's own workloads while the proxy is
# on; with proxy.enabled and pgbouncer.enabled both false, clients connect to
# the members directly and this applies to them instead.
internalAccess:
  type: same-gvc # options: same-gvc, same-org, workload-list
  # Only used when type is workload-list. This chart's OWN workloads are added
  # automatically. List your clients here; do not list this release's workloads.
  workloads: []
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

The snapshot schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at
most hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Leader-routing proxy

```yaml
proxy:
  enabled: true # automatically enabled when pgbouncer.enabled is true
  image: haproxy:3.0.33
  resources:
    cpu: 100m
    memory: 128Mi
  minReplicas: 2
  maxReplicas: 2
```

### PgBouncer connection pooler

PgBouncer multiplexes application connections into a smaller pool of real database connections. It
pools into HAProxy rather than into a member, so leader routing and failover stay transparent, and it
runs as one tier per location just like the proxy — an app connects to the pooler in its own region.

```yaml
pgbouncer:
  enabled: false
  image: edoburu/pgbouncer:v1.25.2-p0
  poolMode: transaction # options: session, transaction, statement
  defaultPoolSize: 25 # real Postgres connections PgBouncer keeps per replica
  maxClientConn: 1000 # client connections PgBouncer accepts per replica
  maxDbConnections: 100 # cap on Postgres connections PER PgBouncer pod — multiply by maxReplicas
  minReplicas: 2
  maxReplicas: 4
  resources:
    cpu: 200m
    memory: 128Mi
```

**`maxDbConnections` is enforced per PgBouncer pod, not across the deployment.** PgBouncer instances do not
coordinate, and `maxReplicas` applies in every location, so the real ceiling on server connections is
`locations × maxReplicas × maxDbConnections`. With the shipped values that is 3 × 4 × 100 = 1200 against a
Postgres `max_connections` of 100, of which `superuser_reserved_connections` reserves 3 — so under enough
load clients get `remaining connection slots are reserved` rather than being queued. Size it so
`locations × maxReplicas × maxDbConnections` stays comfortably under 97, and treat `defaultPoolSize` the same way.


- `transaction` — the connection is held for one transaction. Best for most web and API workloads.
  Not compatible with `SET` variables, temporary tables or advisory locks.
- `session` — held for the whole client session. Compatible with everything, less reuse; raise
  `defaultPoolSize` to your expected concurrency.
- `statement` — returned after every statement. Transactions are not supported.

### Backups

Two modes, both optional. Both write to object storage; `logical` can also write to a volume set in the GVC, with no bucket (`backup.provider: volume`, see [Volume set](#volume-set-no-bucket)):

| Mode | Shape | Runs where | Good for |
|---|---|---|---|
| `logical` | Nightly `pg_dumpall` cron workload | **One location** — `backup.location` | Portable SQL dumps, cross-version migration, smaller databases |
| `wal-g` | Sidecar on every member, active only on the primary | Follows the primary | Continuous WAL archiving and point-in-time recovery on larger databases |

`backup.location` exists because a **cron workload runs in every location of its GVC**. Without it
the nightly dump would fire once per location and write N copies of the same database into one
bucket. Pick the location nearest the bucket — that is where the dump is read and uploaded from.
**`wal-g` needs no such selector**: its sidecar runs on every member but only the one currently
holding the leader lock pushes, so the archive follows the primary across a failover automatically.

`logical` mode requires the leader-routing proxy (`proxy.enabled: true`) — the dump has to run
against the current primary, wherever it is. The chart refuses to render otherwise.

```yaml
backup:
  enabled: false
  mode: logical # logical or wal-g
  # `logical` mode ONLY. A cron workload runs in EVERY location of its GVC, so
  # without this the job would fire once per location every night and write N
  # copies into one bucket. Pick the ONE location it runs in — nearest your
  # bucket. `wal-g` mode ignores it: that archives from whichever member is
  # currently the primary, wherever that is.
  location: aws-us-east-1
  resources: # applies to whichever mode is enabled
    cpu: 100m
    # 512Mi, not 128Mi: the GCP path OOMs at 128Mi with NO log output —
    # logical jobs merely report `failed`, and the wal-g sidecar loops on
    # OOMKilled while WAL archives with no base backup. AWS and MinIO are
    # fine at 128Mi; a default has to work for every provider.
    memory: 512Mi

  logical:
    image: ghcr.io/controlplane-com/backup-images/postgres-backup:17.3.0 # 17.3.0 = Postgres 17, 18.5.0 = Postgres 18
    schedule: "0 2 * * *" # cron schedule, default is daily at 02:00 UTC

  walg:
    intervalSeconds: 21600 # seconds between base backups, default is every 6 hours

  # storage settings are applied to whichever mode is enabled
  provider: aws # options: aws, gcp, minio, volume (volume: logical mode only)

  aws:
    bucket: my-postgres-bucket
    region: us-east-1
    cloudAccountName: my-s3-cloud-account
    policyName: my-postgres-backup-policy # bucket-scoped IAM policy, see README
    prefix: postgres/backups # folder within the bucket

  gcp:
    bucket: my-postgres-bucket
    cloudAccountName: my-gcs-cloud-account
    prefix: postgres/backups # folder within the bucket

  minio: # a self-hosted MinIO workload, or any S3-compatible endpoint
    endpoint: http://my-minio-workload:9000 # e.g. http://WORKLOAD.GVC.cpln.local:9000 in the same GVC
    bucket: my-postgres-bucket
    # REQUIRED PREREQUISITE SECRET when provider is `minio` — a `dictionary`
    # secret holding `accessKey` and `secretKey`. See Storage setup in the README.
    credentialsSecretName: my-postgres-minio-credentials
    prefix: postgres/backups # folder within the bucket

  volume: # a shared volume set in this GVC; logical mode only
    capacity: 10 # GiB
    keepOnUninstall: true # keep the dump volume set when the release is uninstalled
    existingVolumeset: "" # mount this volume set instead of creating one

  retention: # provider volume only
    keepDaily: 7
    keepWeekly: 4
    maxAgeHours: 36
```

### etcd (subchart)

```yaml
etcd:
  image: controlplanecorporation/etcd:0.1
  resources:
    cpu: 500m
    memory: 512Mi
  tuning:
    heartbeatIntervalMs: 250
    electionTimeoutMs: 5000
    autoCompactionMode: periodic # periodic (retention is a duration) or revision (a revision count)
    autoCompactionRetention: 1h # periodic needs an explicit unit (1h, 30m, 24h)
    quotaBackendBytes: 0 # backend size limit in bytes; 0 = etcd's own default of 2 GiB
  volumeset:
    capacity: 10
    snapshots:
      schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
      retentionDuration: 7d    # how long each snapshot is kept
  # Fixed, not a setting: etcd admits only its own members and this release's
  # Patroni workload. The chart fills in the list and ignores changes here.
  internalAccess:
    type: workload-list
    workloads: []
  recovery:
    # EMERGENCY ONLY — see "Recovering from a lost location" in the README.
    forceNewClusterInLocation: ""
```

The etcd volumes are snapshotted on the schedule above (a 5-field cron in UTC with a single fixed minute; `""`
turns it off). Uninstalling takes a final snapshot whatever the schedule.

**Leave compaction on.** etcd keeps every historical revision until something compacts it, and Patroni
renews its leader lease every ~10 seconds — so the backend grows with time alone, whether or not anyone
touches the database. Unbounded it reaches the 2 GiB quota in roughly 110 days, at which point etcd
raises a `NOSPACE` alarm and goes **read-only**: Patroni replicas can no longer renew their leases and
restart-loop with `exitCode: 0`, which looks healthy. Compaction is what prevents that.

## Storage setup

Complete these before installing with `backup.enabled: true`.

### AWS S3

1. Create the bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.

2. If you do not have one yet, create a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the AWS account
   holding the bucket. Set `backup.aws.cloudAccountName` to its name.

3. Create an AWS IAM policy scoped to exactly that bucket (replace `YOUR_BUCKET_NAME`), and set
   `backup.aws.policyName` to the policy's name. The workload identity is granted this policy only — no broad managed policy.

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
                "s3:DeleteObjectVersion"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

### Google Cloud Storage

1. Create the bucket. Set `backup.gcp.bucket` to its name.

2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account)
   for the GCP project holding the bucket, and set `backup.gcp.cloudAccountName` to its name.

3. Grant the cloud account's service account the **Storage Admin** (`roles/storage.admin`) role on
   the project. The chart additionally binds the identity to `roles/storage.objectAdmin` on exactly
   the bucket in `backup.gcp.bucket`.

### MinIO / S3-compatible

No cloud account is needed — credentials are supplied as a secret.

1. Create the bucket in MinIO. Set `backup.minio.bucket` to its name.

2. Set `backup.minio.endpoint` to the S3 API address including the port. For the `minio` template
   deployed in the same GVC that is `http://WORKLOAD.GVC.cpln.local:9000` — use the fully-qualified
   internal name, because a bare short name does not resolve for every workload type.

   **The endpoint must be reachable from EVERY location in the GVC.** In `wal-g` mode every member
   runs `restore_command`, so a MinIO workload that exists in only one location leaves the members in
   the other locations in a permanent restart loop — and it is silent, because the leader stays healthy
   and writes keep succeeding. Those members stay down for as long as the endpoint is unreachable while
   the cluster looks fine from the client side. Run your S3-compatible endpoint in every location, or use
   S3/GCS, which are global.

3. Create the credentials secret and set `backup.minio.credentialsSecretName` to its name. For the
   `minio` template these are its `admin.username` and `admin.password`:

   ```bash
   cpln secret create-dictionary --name my-postgres-minio-credentials \
     --entry accessKey=MINIO_ACCESS_KEY \
     --entry secretKey=MINIO_SECRET_KEY
   ```

### Volume set (no bucket)

Nothing to create first. With `backup.provider: volume` and `backup.mode: logical` the chart creates a
shared volume set, `{release}-postgres-dumps`, and the backup job writes each dump and its manifest to the
folder `{release}-postgres` on it. No cloud account, bucket or credential is involved, and the backup job
has no outbound internet access.

```yaml
backup:
  enabled: true
  mode: logical
  location: aws-us-east-1
  provider: volume
  volume:
    capacity: 10
```

- **The dumps are in `backup.location` only.** Each location of the GVC has its own volume, and the backup
  and restore jobs run in `backup.location`. Losing that location loses the dumps: use a bucket when the
  backups must survive it. If you change `backup.location`, the earlier dumps stay in the old location.
- **The backup job deletes old backups itself.** After each backup it keeps the newest verified backup of
  each of the last `backup.retention.keepDaily` days and `keepWeekly` weeks and deletes the rest. When the
  newest verified backup is older than `maxAgeHours` it deletes nothing.
- **Size it for the backups you keep.** With the defaults that is up to 11 dumps. Each run logs
  `Volume usage: N MiB of N GiB` and warns from 80%. A full volume refuses the write, and the backup
  fails without leaving a partial dump. To grow an existing volume, run
  `cpln volumeset expand RELEASE_NAME-postgres-dumps --gvc GVC_NAME --location LOCATION --new-size 20`,
  and set `backup.volume.capacity` to the same number: the value alone only sizes a new volume.
- **The volume set outlives the release.** With `backup.volume.keepOnUninstall: true` (the default),
  `helm uninstall` leaves `{release}-postgres-dumps` in the GVC, and it is billed until you delete it:
  `cpln volumeset delete RELEASE_NAME-postgres-dumps --gvc GVC_NAME`.
- **Reuse a volume set with `backup.volume.existingVolumeset`.** The chart then creates none and mounts
  the one you name. Use it to install again after an uninstall (an install under the same release name
  fails while the kept volume set exists, unless you set this), and to restore another release's backups
  into a new one (see [Restoring a backup](#restoring-a-backup)). A release never deletes a volume set it
  mounts this way.
- **A bucket is the safer place for production backups.** Deleting the GVC deletes the volume set and
  every dump on it, the volume takes no snapshots, and nothing stops a job that mounts it from deleting
  dumps. A BYOK location needs shared storage set up before it can hold a shared volume set. WAL-G and
  point-in-time recovery need a bucket.

### Backup retention

With `backup.provider: volume` the backup job prunes old backups itself (see above). The rest of this
section is for buckets.


The backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

In `wal-g` mode (`backup.mode: wal-g`), a restore needs the newest full base backup plus the WAL files written after it, all under the same prefix and never rewritten. Older base backups and the WAL before them are not needed, so the same rule is safe as long as the window is longer than two base-backup intervals (`backup.walg.intervalSeconds`). If base backups stop while WAL archiving continues, the rule eventually expires the last base backup, so check that new `basebackups_005/` entries keep appearing.

The rules below use the default prefix `postgres/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"postgres/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["postgres/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["postgres/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

**MinIO** (adds a rule alongside existing ones; the access key needs `s3:PutLifecycleConfiguration`, which the built-in `readwrite` policy grants):

```bash
mc ilm rule add --expire-days 30 --noncurrent-expire-days 1 --prefix "postgres/backups/" ALIAS/BUCKET_NAME
mc ilm rule ls ALIAS/BUCKET_NAME
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Restoring a backup

Each logical backup is checked while it is written, and once the stored copy is verified the job writes
`BACKUP_FILE.sql.gz.manifest.json` next to it. Restore a backup that has a manifest: a dump without one is
a failed run, or was taken by a version before 3.1.0.

**With the restore job** — the release has a suspended job, `RELEASE_NAME-pg-restore`, whenever logical
backups are on. It replays a verified backup into this cluster through the proxy, so into the current
primary. Start it in `backup.location`, then read its result and log:

```bash
cpln workload cron start RELEASE_NAME-pg-restore --gvc GVC_NAME --location BACKUP_LOCATION

cpln workload cron get RELEASE_NAME-pg-restore --gvc GVC_NAME

cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-pg-restore"}' --since 15m
```

The job reads the backup in full and compares its size and checksum with the manifest, and only then
replays it. The run is `Successful` and the log ends with `RESTORE COMPLETE` when every statement was
applied; otherwise the last line is `RESTORE FAILED:` with the reason.

- **It restores into an empty cluster.** A target that already holds tables is refused. Restore into a
  new release, or drop the databases first (see the commands below).
- **The superuser and the replication role keep this release's password.** Every other role comes back
  with the password it had when the backup was taken.
- **A backup restores into the same PostgreSQL major or a newer one.** A dump from a newer major is refused.

Add `--env NAME=VALUE` to the `cron start` command to change what is restored:

| Variable | Use |
|---|---|
| `RESTORE_DUMP` | The backup to restore, by file name (`postgres-2027-01-31T02-00-00Z.sql.gz`). Default: the newest verified backup. |
| `RESTORE_FROM` | Read another release's backups: `OTHER_RELEASE-postgres` on a dump volume set this release mounts, or another `prefix` in the same bucket. |
| `RESTORE_ALLOW_UNVERIFIED` | `true` restores a backup that has no manifest (taken by a version before 3.1.0). It must still be a complete dump. |
| `RESTORE_ALLOW_NONEMPTY` | `true` replays over a cluster that holds tables. Existing tables are not rolled back; expect errors. |

To restore another release's volume backups into a new release, install the new release with
`backup.volume.existingVolumeset=OLD_RELEASE-postgres-dumps` and the same `backup.location`, wait until
every member is ready, then start its restore job with `--env RESTORE_FROM=OLD_RELEASE-postgres`.

**By hand** — stream the dump back through the proxy, which writes to the current primary. Run from a
client workload in the same GVC that has bucket access, using the **fully-qualified** proxy hostname
(the bare short name does not resolve for a `standard` workload):

```bash
export PGPASSWORD="PASSWORD"

aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" - \
  | gunzip \
  | psql --host={release}-postgres-proxy.{gvc}.cpln.local --port=5432 --username=USERNAME --dbname=postgres

unset PGPASSWORD
```

**A replay adds what is missing; it does not roll data back.** It recreates roles, databases and tables
that no longer exist. Into a table that still exists it loads nothing (its `COPY` stops at the first row
that is already there) or, in a table without a primary key, adds every row a second time, and it resets
sequences to their backed-up values. `psql` still exits 0. A backup holds every database on the server,
so restore it onto a server without them: stop the applications, drop each database the backup holds,
then replay the dump and read its errors:

```bash
export PGPASSWORD="PASSWORD"
H={release}-postgres-proxy.{gvc}.cpln.local

# the databases the backup holds
aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" - | gunzip | grep '^CREATE DATABASE'

# once for each database listed
psql --host=$H --port=5432 --username=USERNAME --dbname=template1 -c 'DROP DATABASE "DATABASE" WITH (FORCE)'

# only if you also keep data in the postgres database
psql --host=$H --port=5432 --username=USERNAME --dbname=template1 -c 'DROP DATABASE postgres WITH (FORCE)'
psql --host=$H --port=5432 --username=USERNAME --dbname=template1 -c 'CREATE DATABASE postgres'

aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" - | gunzip \
  | psql --host=$H --port=5432 --username=USERNAME --dbname=postgres 2> restore-errors.log
grep -E 'ERROR|FATAL' restore-errors.log | grep -v 'already exists'

unset PGPASSWORD
```

The last command prints nothing when the restore is complete: `already exists` errors are for the roles
the server keeps. Any other error line (`duplicate key value`, `permission denied`) is a part of the dump
that was not restored. Every database in the backup returns to its state at the time of the backup.

Use `gsutil cp "gs://BUCKET_NAME/..." -` for GCS, or add
`--endpoint-url "http://MINIO_ENDPOINT:9000"` with `aws configure set default.s3.addressing_style path`
for MinIO.

**WAL-G** — the chart has no way to restore a WAL-G backup into the running cluster: a restore needs an
empty data directory, and the Patroni workload's volume set is named by the release, so re-pointing it by
hand is reverted by the next upgrade. To recover data, fetch a base backup into an **empty** data directory
on a scratch PostgreSQL 17 instance outside this release with the same `WALG_*` and cloud settings as the
sidecar (`wal-g backup-list` in the `wal-g-backup` container lists them): `wal-g backup-fetch DATA_DIRECTORY
BACKUP_NAME`, then start PostgreSQL with `restore_command = 'wal-g wal-fetch %f %p'` and a `recovery.signal`
file so it replays the archived WAL, and load what you need into the cluster with `pg_dump` / `pg_restore`
through the proxy. If you reinitialize the cluster, change the WAL-G prefix before enabling `wal-g` again,
or the new cluster's WAL collides with the old system identifier.

## Connecting

| What | Where |
|---|---|
| PostgreSQL, pooled (when `pgbouncer.enabled`) | `{release}-postgres-pgbouncer.{gvc}.cpln.local:5432` |
| PostgreSQL (recommended otherwise) | `{release}-postgres-proxy.{gvc}.cpln.local:5432` — always the current primary, from any location |
| PostgreSQL, direct to one member | `replica-{i}.{release}-postgres.{location}.{gvc}.cpln.local:5432` — from this release's own workloads only, unless `proxy.enabled` and `pgbouncer.enabled` are both false |
| Patroni REST API | port `8008` on the same per-member names (`/primary`, `/replica`, `/health`, `/liveness`); changes need user `patroni` and the credentials secret's password |
| HAProxy health / stats | `:8404/healthz` and `:8405/stats` on the proxy |
| Credentials | the `dictionary` secret named by `postgres.credentialsSecretName` — `cpln secret reveal SECRET_NAME -o yaml` |

`{gvc}` is the GVC you installed into. Internal only — there is no public access in this version.

## Failover timing

The cluster ships a fixed Patroni consensus configuration:

| Setting | Value | Meaning |
|---|---|---|
| `ttl` | 45s | how long a dead primary's leader lock survives before another member may claim it |
| `retry_timeout` | 15s | how long the primary tolerates losing etcd before it demotes itself |
| `loop_wait` | 10s | how often the HA loop runs |

**What that means in practice:** a *planned* failover — a `patronictl switchover`, or anything that shuts
Patroni down cleanly while another member stays up (a `helm upgrade` is not one: see Important Notes) —
releases the leader lock immediately and costs a few seconds of refused writes, most of it the HAProxy
health check noticing the change. An *abrupt* loss, where the lock has to expire on its own, takes on the
order of a minute to recover. Lowering `ttl` does not shorten that much, so treat it as the lock-expiry
bound rather than a dial for failover speed.

These are not values you set at install, because Patroni reads them only while the data directory is empty
— that is, once, when the cluster is first created. From then on they live in etcd, and `patronictl` is
what changes them:

```bash
# Show what this cluster is actually running
cpln workload exec {release}-postgres --gvc {gvc} --container patroni-postgres \
  -- patronictl -c /tmp/patroni_config.yml show-config

# Change them — all three together
cpln workload exec {release}-postgres --gvc {gvc} --container patroni-postgres \
  -- patronictl -c /tmp/patroni_config.yml edit-config --force \
     -s ttl=45 -s loop_wait=10 -s retry_timeout=15
```

### Losing etcd does not fail the cluster over

`failsafe_mode` is enabled. When the primary cannot reach etcd, it first asks every other member over the
Patroni REST API whether they still see it as leader; if they all do, it keeps serving reads and writes
instead of demoting. Patroni only lets a member listed in its `/failsafe` key win a leader race, so this
cannot split-brain.

Without it, an etcd outage longer than `retry_timeout` demotes a completely healthy primary and costs a
full restart cycle. The trade-off is that *all* members must answer — if the same network fault also hides
a replica, the primary demotes as it would have before.

**Keep `loop_wait + 2*retry_timeout <= ttl`.** Patroni does not reject a combination that breaks that rule
— it silently substitutes `loop_wait: 1` and `retry_timeout: (ttl-1)/2` and carries on. That is why the
three move together: raising `ttl` on its own leaves `retry_timeout` clamped, and raising `retry_timeout`
on its own does nothing at all.

**This template ships `ttl: 45`, `loop_wait: 10`, `retry_timeout: 15`, and always has** — 1.0.x, 1.1.0 and
2.0.0 are identical. That is a valid combination and Patroni honours it as written.

15 seconds is arguably thin for a cluster whose etcd quorum spans regions, where a blip between locations
can outlast it and demote a healthy primary. Widening it is a deliberate trade — a wider margin costs a
longer worst-case failover — so it is left to you rather than changed underneath a running cluster. The
`edit-config` command above sets the shipped values; raise `ttl` and `retry_timeout` together if you want
more tolerance, keeping Patroni's constraint `loop_wait + 2 * retry_timeout <= ttl`.

**Changing it does not affect a cluster that already exists** unless you run that command — its
configuration was written to etcd when it was created.


## Operating the cluster

Member names are `{workload}-{location}-{index}`, e.g. `my-db-postgres-aws-us-east-1-0`.
`patronictl` reads the config the startup script writes at `/tmp/patroni_config.yml`:

```bash
# Every member, its location, role and replication lag
cpln workload exec {release}-postgres --gvc {gvc} --container patroni-postgres \
  -- patronictl -c /tmp/patroni_config.yml list

# Move a live primary to another location (a planned, near-zero-downtime handover)
cpln workload exec {release}-postgres --gvc {gvc} --container patroni-postgres \
  -- patronictl -c /tmp/patroni_config.yml switchover --candidate {release}-postgres-{location}-0 --force
```

Use `patronictl edit-config` the same way to change consensus-level settings on a live cluster.

The Patroni REST API refuses changes without credentials: user `patroni`, password = the credentials
secret's `password` key, which is in the container's environment as `PG_PASSWORD`. Reads need none:

```bash
# Read the cluster-wide Patroni configuration (no credentials needed)
cpln workload exec {release}-postgres --gvc {gvc} --container patroni-postgres \
  -- curl -s localhost:8008/config

# Change it through the REST API (credentials required; a call without them gets 401).
# The credentials reach curl on stdin (-K -), so the password never appears in a process list.
cpln workload exec {release}-postgres --gvc {gvc} --container patroni-postgres \
  -- bash -c 'printf "user = \"patroni:%s\"\n" "$PG_PASSWORD" | curl -s -K - -XPATCH -d "{\"loop_wait\":10}" localhost:8008/config'
```

If the password contains `"` or `\`, put a backslash before each of them in the `user = "…"` line.

## Recovering from a lost location

With **2 locations**, losing one loses consensus quorum permanently: the survivor holds current data
but cannot be granted the leader lock, and consensus writes time out rather than failing fast. To
rebuild from the surviving member, set `etcd.recovery.forceNewClusterInLocation` to its location and
`helm upgrade`; when it is accepting writes again, return the value to `""` and reprovision the
failed location's members (their volumes must be reset) before they rejoin. With 3 or more locations
this is never needed — losing one location is an automatic failover.

## Important Notes

- **Capacity AI (`capacityAI: true`) restarts every member when you turn it on or off**, like any upgrade: stop writes first. With it on, the platform sizes each member between `resources.minCpu` / `minMemory` and the maximums, and the minimum may be far below the maximum.
- **The dump volume set of `backup.provider: volume` is kept on uninstall and keeps being billed** until you delete it (`backup.volume.keepOnUninstall`).
- **Upgrading from 2.x closes the members and etcd to everything outside the release.** Clients that connected to a member directly or to etcd must move to the proxy or PgBouncer. See [Upgrading from 2.x](#upgrading-from-2x).
- **Upgrading from 2.1.0 or earlier turns on daily snapshots of the etcd volumes.** Earlier versions never scheduled any. Set `etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **Never run a plain `helm upgrade` from 1.x onto 2.x.** The chart refuses to render if the 1.x `global.gvc` key is still in your values, because the upgrade would delete the GVC and everything in it. See [Upgrading in place from 1.1.0](#upgrading-in-place-from-110) or [Migrating from 1.x](#migrating-from-1x).
- **Create the credentials secret before installing.** `postgres.credentialsSecretName` names a secret the chart does not create; without it the deployment waits forever on a secret that does not exist.
- **`global.locations` must match the GVC you install into.** A GVC location this release does not list runs nothing; a listed location the GVC lacks makes the members refuse to bootstrap, naming it. See [Migrating from 1.x](#migrating-from-1x) if you are coming from a 1.x release.
- **Set `primaryLocation` before the first install if you care where the primary is.** It places the primary on a fresh install, biases later failover elections, and — changed on a live cluster — moves the leader at the cost of a full restart. If the preferred location is unavailable at bootstrap, another location initialises the cluster after 90 s and logs a WARNING; move the primary afterwards with `patronictl switchover`.
- **Rotating the credentials secret does not change the database.** The password is written into `PGDATA` at first bootstrap; change it afterwards with `ALTER ROLE`, then update the secret to match.
- **Replication is asynchronous, so a failover can lose recent transactions** — the replication lag at the instant of failure, bounded by 32 MiB of WAL. A replica lagging more than that is also excluded from the leader race, so check `pg_stat_replication` first if a failover does not happen with three healthy locations.
- **Consensus-level settings are not values knobs.** `ttl`, `loop_wait`, `retry_timeout`, `maximum_lag_on_failover` and failsafe mode are written once, when the cluster is first initialised; change them with `patronictl edit-config`.
- **`max_slot_wal_keep_size` is capped at 10 GB**, trading a little durability for availability: without the cap, a location down for hours fills the primary's volume and takes the whole cluster down. A long-absent member re-clones from the primary automatically.
- **Switching `backup.mode` to or from `wal-g` restarts Postgres**, because it changes `archive_mode`. Plan it like any other restart.
- **A `helm upgrade` interrupts writes in EVERY location for about two minutes.** Members do not restart one at a time: the chart asks for that (`rolloutOptions.maxUnavailableReplicas`) but the platform does not retain the field, so nothing limits the rollout and all members go down together, even on an upgrade that changes nothing. Treat any upgrade as a planned write outage.
- **A `helm upgrade` can lose acknowledged writes. Stop writes before you start and keep them stopped until the cluster is healthy.** All members restart together, so the leader has no caught-up replica to hand over to. A member that is still up can keep acknowledging writes after the others have stopped, and the member promoted next may not have them (replication is asynchronous). Writes acknowledged while the upgrade rolls are then gone; the old primary rewinds and rejoins as a replica.
- **After every member restarts at once, the member with the newest data becomes the primary.** Members that find no leader wait up to 30 s to compare their data through etcd, and the others then wait up to 45 s for that member to take the leader lock. A member that finds a running leader starts at once.
- **A restart of the etcd tier costs about 20 seconds of writes.** `failsafe_mode` is enabled, which lets the primary keep serving while the DCS is unreachable, but it requires the primary to reach *every* member's REST API, and once replica readiness flips that precondition is lost and the primary demotes. The cluster recovers automatically.
- **Enabling `wal-g` on a running cluster can take ~10 minutes to settle in one location**, during which that location may still run the previous spec (the leader can briefly hold `archive_mode: off` while wal-g is considered enabled, so nothing is archived). Verify `archive_mode` is on in every location before relying on the archive.
- **Never suspend a location.** Suspending and resuming one permanently withdraws its endpoints from the other locations' service discovery while every status surface still reads healthy. To remove a location, remove it from `global.locations` **and** from the GVC.
- **Allow ~2 minutes after a cold install** before believing a member is unreachable — cross-region service discovery can take that long to converge. `internalAccess` changes take a further 30–150 s.
- **Cost scales with write volume × members outside the primary's location**, because each receives a full copy of the WAL stream and cross-region traffic is billed.
- **Upgrading from 2.0.1 or earlier turns on daily volume snapshots.** Earlier versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` to keep them off.
- **The cloud identity no longer attaches the `cpln-connector` AWS policy.** Only your own bucket-scoped policy is attached; it is all the workload needs. No action is needed on upgrade.

## Links

- [Patroni documentation](https://patroni.readthedocs.io/en/latest/)
- [Patroni dynamic configuration](https://patroni.readthedocs.io/en/latest/dynamic_configuration.html)
- [patronictl reference](https://patroni.readthedocs.io/en/latest/patronictl.html)
- [WAL-G documentation](https://wal-g.readthedocs.io/)
- [PostgreSQL 17 documentation](https://www.postgresql.org/docs/17/)
