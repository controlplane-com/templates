# PostgreSQL

A single PostgreSQL 19 server on a persistent volume, with an optional PgBouncer
connection pooler and optional scheduled backups to object storage or to a volume set. For an automatically
failing-over cluster use `postgres-highly-available`, or `postgres-multi-location` to span regions.

## Architecture

- **Postgres workload** (`{release}-postgres`, stateful) — one replica, PostgreSQL 19, port 5432. A boot guard refuses to start on a data directory of another PostgreSQL major unless you turn on the in-place upgrade (`majorUpgrade.enabled`).
- **Volume set** (`{release}-pg-vs`) — `PGDATA` on `ext4`, general-purpose SSD. Snapshotted daily (03:00 UTC) and kept 7 days by default; deleting it (uninstall) takes a final snapshot.
- **PgBouncer workload** (`{release}-pgbouncer`, serverless) — connection pooler in front of Postgres. Optional (`pgbouncer.enabled`).
- **Backup workload** (`{release}-postgres-backup`, cron) — scheduled, verified `pg_dumpall` to S3, GCS, MinIO or a shared volume set. Optional (`backup.enabled`).
- **Backup cleanup workload** (`{release}-postgres-backup-cleanup`, cron) — deletes old verified backups on a daily/weekly policy, with its own identity and credential. Optional (`backup.retention.enabled`, S3 and MinIO). With `volume` the backup job deletes them itself.
- **Restore workload** (`{release}-postgres-restore`, cron, suspended) — replays a verified backup into this release's database when you start it. Present when `backup.enabled`.
- **Dump volume set** (`{release}-postgres-dumps`, shared file system) — holds the backups when `backup.provider` is `volume`. It stays when the release is uninstalled, unless you turn that off.
- **Identities and policies** — `reveal` on exactly the secrets each workload uses, plus a bucket-scoped cloud binding when backups go to AWS or GCP. Writing to a bucket, the backup job can write but not delete; only the cleanup can delete.

No secret is created by this chart: the database credentials are a secret you create yourself.

## Prerequisites

1. **A database credentials secret — create it BEFORE installing.** A `dictionary` secret with
   exactly the keys `username`, `password` and `database`.

   ```bash
   cpln secret create-dictionary --name my-postgres-credentials \
     --entry username=postgres \
     --entry password="$(openssl rand -hex 24)" \
     --entry database=mydb
   ```

   Then set `config.credentialsSecretName` to that name. Read it back later with
   `cpln secret reveal my-postgres-credentials -o yaml`.

   **If the secret does not exist at install time the deployment wedges silently.** `cpln logs`
   returns zero lines — the container never starts, so there is nothing to log. The only diagnostic
   is `status.versions[].message` in `cpln workload get-deployments {release}-postgres -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the
   secret and the workload recovers on its own after a few minutes; to start it right away, run
   `cpln workload force-redeployment {release}-postgres`.

2. **For backups to a bucket only** (nothing is needed for `backup.provider: volume`) — a bucket and, for AWS or GCP, a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account):
   - **AWS S3** — bucket + cloud account + a prefix-scoped IAM policy for the backup job, and a second
     one for the cleanup when retention is on.
   - **Google Cloud Storage** — bucket + cloud account with the Storage Admin role. No retention cleanup.
   - **MinIO / S3-compatible** — bucket + endpoint + a credentials secret for a user that can write and
     read but not list or delete, and a
     second secret for a cleanup user when retention is on. No cloud account.

   See [Storage setup](#storage-setup) for the steps per provider.

## Configuration

### Server and credentials

```yaml
image: postgres:19  # PostgreSQL 19 for new installs. Upgrading a 3.x release: set postgres:18, its data's major (README, "Upgrading from 3.x")

resources:
  minCpu: 200m
  minMemory: 128Mi
  maxCpu: 500m
  maxMemory: 256Mi

# Capacity AI sizes the Postgres workload from its usage, between resources.minCpu / minMemory (the floor)
# and maxCpu / maxMemory. Some locations restart the database to apply a new size.
capacityAI: false

config:
  # REQUIRED PREREQUISITE SECRET — CREATE IT BEFORE YOU INSTALL.
  # A `dictionary` secret holding exactly three keys: `username`, `password` and
  # `database`. If it does not exist at install time the deployment WEDGES
  # silently — `cpln logs` returns nothing at all. See Prerequisites in the README
  # for the exact `cpln secret create-dictionary` command.
  credentialsSecretName: my-postgres-credentials
```

### In-place major upgrade

```yaml
# In-place upgrade of an older data directory (PostgreSQL 18 or earlier) to PostgreSQL 19 (README, "Upgrading
# from 3.x"). true: the server runs the pgautoupgrade image, which converts the data in place and then serves it.
# Set it back to false once the logs show "Upgrade to PostgreSQL 19 complete"; the server then runs `image`.
majorUpgrade:
  enabled: false
  image: pgautoupgrade/pgautoupgrade:19.0-trixie
```

### Storage

```yaml
volumeset:
  capacity: 10 # initial capacity in GiB (minimum is 10)
  autoscaling:
    enabled: false # Set to true to enable autoscaling
    maxCapacity: 100 # Maximum capacity in GiB when autoscaling is enabled
    minFreePercentage: 10 # Minimum free percentage to trigger scaling when autoscaling is enabled
    scalingFactor: 1.2 # Scaling factor to determine how much to scale up when autoscaling is triggered
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Network access

```yaml
internalAccess: # Sets the internal firewall scope - if set to none, replicas will not be able to reach each other
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads:  # Note: can only be used if type is same-gvc or workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

With `type: workload-list`, list every workload of this release that connects to Postgres: `{release}-pgbouncer` when the pooler is on, and `{release}-postgres-backup` and `{release}-postgres-restore` when backups are on.

### PgBouncer connection pooler

PgBouncer multiplexes many application connections into a small pool of real database connections,
protecting Postgres from connection exhaustion. When enabled it becomes the endpoint your
applications connect to. It reads the same credentials secret and identity as Postgres — nothing
extra to configure.

```yaml
pgbouncer:
  enabled: false
  image: edoburu/pgbouncer:v1.25.2-p0
  poolMode: transaction # options: session, transaction, statement
  defaultPoolSize: 25   # number of real Postgres connections PgBouncer maintains
  maxClientConn: 1000   # maximum number of client connections PgBouncer accepts
  replicas: 1

  resources:
    cpu: 200m
    memory: 128Mi
```

- `transaction` — the connection is held for one transaction. Best for most web and API workloads.
  Not compatible with `SET` variables, temporary tables or advisory locks.
- `session` — held for the whole client session. Compatible with everything, less reuse; raise
  `defaultPoolSize` to your expected concurrency.
- `statement` — returned after every statement. Transactions are not supported.

### Backups

Each backup is checked before it counts: the job compares the size and checksum of the uploaded
bytes with what the bucket stored, tests the gzip stream, and checks that the dump ran to its end.
Only then does it write `<backup>.sql.gz.manifest.json` next to the dump. A dump without a manifest
is not a verified backup.

```yaml
backup: # compatible with Postgres 17+
  enabled: false
  image: ghcr.io/controlplane-com/backup-images/postgres-backup:19.3.0 # PostgreSQL 19 client; also backs up a server pinned to 17 or 18
  schedule: "0 2 * * *"   # daily at 2am UTC

  resources:
    cpu: 100m
    memory: 128Mi

  provider: aws # Options: aws, gcp, minio, or volume

  aws:
    bucket: my-postgres-bucket
    region: us-east-1
    cloudAccountName: my-s3-cloud-account
    policyName: my-postgres-backup-policy # IAM policy for the backup job: write + read, no delete (README, Storage setup)
    prefix: postgres/backups # folder name where your backups will be stored

  gcp:
    bucket: my-postgres-bucket
    cloudAccountName: my-gcs-cloud-account
    prefix: postgres/backups # folder name where your backups will be stored

  minio: # Backup to a self-hosted MinIO workload (or any S3-compatible endpoint)
    endpoint: http://my-minio-workload:9000 # e.g. http://WORKLOAD_NAME:9000 for an internal MinIO template deployment
    bucket: my-postgres-bucket
    # REQUIRED PREREQUISITE SECRET when provider is `minio` — a `dictionary`
    # secret holding `accessKey` and `secretKey` of a user that can write and read, with no list or
    # delete. See Storage setup in the README.
    credentialsSecretName: my-postgres-minio-credentials
    prefix: postgres/backups # folder name where your backups will be stored

  volume: # Backup to a shared volume set in this GVC: no bucket and no cloud account. Needs retention.enabled: true and retention.dryRun: false.
    capacity: 10            # size of the dump volume set in GiB (minimum is 10)
    keepOnUninstall: true   # the dump volume set stays when the release is uninstalled; delete it yourself when done
    existingVolumeset: ""   # mount this volume set instead of creating one, e.g. one kept from an earlier release

  # ─── Retention cleanup ─────────────────────────────────────────────
  # A separate job with its own credential deletes old VERIFIED backups (those with a manifest).
  # Dumps without a manifest, including those from versions before 3.5.0 or 4.0.0-4.1.0, are never deleted.
  # Not available with provider gcp yet. With provider volume the backup job itself deletes them after
  # each backup: there is no second job, and schedule and resources below are not used.
  retention:
    enabled: false
    dryRun: true           # true = only log what would be deleted; set false to delete
    schedule: "0 8 * * *"  # daily at 8am UTC, some hours after the backup
    keepDaily: 7           # newest backup of each of the 7 most recent days that have one
    keepWeekly: 4          # newest backup of each of the 4 most recent ISO weeks that have one
    maxAgeHours: 36        # delete nothing (and fail) if no verified backup exists or the newest is older than this

    resources:
      cpu: 100m
      memory: 128Mi

    aws:
      policyName: my-postgres-cleanup-policy # IAM policy for the cleanup: list + read + delete, no write (README)
    minio:
      # REQUIRED PREREQUISITE SECRET when retention is on and provider is `minio` — a `dictionary` secret
      # with `accessKey` and `secretKey` of a list/read/delete user, NOT the backup's. See Storage setup.
      credentialsSecretName: my-postgres-minio-cleanup-credentials
```

## Storage setup

Complete these before installing with `backup.enabled: true`. The backup job and the retention
cleanup use **separate credentials**: the backup job can write and read but never delete, and the
cleanup can list, read and delete but never write. In the JSON below, replace `BUCKET_NAME` and
`PREFIX` (your `backup.<provider>.prefix`, e.g. `postgres/backups`).

### AWS S3

1. Create the bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.

2. If you do not have one yet, create a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the AWS account
   holding the bucket. Set `backup.aws.cloudAccountName` to its name.

3. Create the **backup** IAM policy and set `backup.aws.policyName` to its name. `s3:GetObject` is
   what lets the job read back the stored object's size and checksum after the upload.

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Sid": "WriteAndVerifyPostgresBackups",
            "Effect": "Allow",
            "Action": ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"],
            "Resource": "arn:aws:s3:::BUCKET_NAME/PREFIX/*"
        }
    ]
}
```

4. **With retention only:** create the **cleanup** IAM policy and set
   `backup.retention.aws.policyName` to its name. It must be a different policy from step 3.

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Sid": "ListPostgresBackupPrefix",
            "Effect": "Allow",
            "Action": "s3:ListBucket",
            "Resource": "arn:aws:s3:::BUCKET_NAME",
            "Condition": {"StringLike": {"s3:prefix": ["PREFIX/*"]}}
        },
        {
            "Sid": "ReadAndDeletePostgresBackups",
            "Effect": "Allow",
            "Action": ["s3:GetObject", "s3:DeleteObject"],
            "Resource": "arn:aws:s3:::BUCKET_NAME/PREFIX/*"
        }
    ]
}
```

### Google Cloud Storage

1. Create the bucket. Set `backup.gcp.bucket` to its name.

2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account)
   for the GCP project holding the bucket, and set `backup.gcp.cloudAccountName` to its name.

3. Grant the cloud account's service account the **Storage Admin** (`roles/storage.admin`) role on
   the project. The chart binds the backup identity to `roles/storage.objectCreator` and
   `roles/storage.objectViewer` on exactly the bucket in `backup.gcp.bucket`: it can create and read
   objects, and cannot delete or overwrite them. GCS roles apply to the whole bucket, not a prefix.

Retention cleanup is not available on GCS yet; expire old backups with a lifecycle rule
([Backup retention](#backup-retention)).

### MinIO / S3-compatible

No cloud account is needed. Create one MinIO user for the backup job and, with retention, a second
one for the cleanup. Each gets its own policy and its own secret.

1. Create the bucket in MinIO. Set `backup.minio.bucket` to its name.

2. Set `backup.minio.endpoint` to the S3 API address including the port. For the `minio` template
   deployed in the same GVC that is `http://WORKLOAD_NAME:9000`.

3. Save the step 3 AWS JSON as `writer.json` and, with retention, the step 4 JSON as `cleanup.json`
   (same `BUCKET_NAME` and `PREFIX`). With an `mc` alias for your MinIO root user, create the users
   and their secrets:

   ```bash
   WRITER_SECRET="$(openssl rand -hex 20)"
   mc admin policy create ALIAS postgres-backup-writer writer.json
   mc admin user add ALIAS pg-backup-writer "$WRITER_SECRET"
   mc admin policy attach ALIAS postgres-backup-writer --user pg-backup-writer
   cpln secret create-dictionary --name my-postgres-minio-credentials \
     --entry accessKey=pg-backup-writer --entry secretKey="$WRITER_SECRET"

   # With retention only:
   CLEANUP_SECRET="$(openssl rand -hex 20)"
   mc admin policy create ALIAS postgres-backup-cleanup cleanup.json
   mc admin user add ALIAS pg-backup-cleanup "$CLEANUP_SECRET"
   mc admin policy attach ALIAS postgres-backup-cleanup --user pg-backup-cleanup
   cpln secret create-dictionary --name my-postgres-minio-cleanup-credentials \
     --entry accessKey=pg-backup-cleanup --entry secretKey="$CLEANUP_SECRET"
   ```

   Set `backup.minio.credentialsSecretName` and `backup.retention.minio.credentialsSecretName` to the
   two secret names. Do not use the root keys: they can delete every backup.

### Volume set (no bucket)

Nothing to create first. With `backup.provider: volume` the chart creates a shared volume set,
`{release}-postgres-dumps`, and the backup job writes each dump and its manifest to the folder
`{release}-postgres` on it. No cloud account, bucket or credential is involved, and the backup job
has no outbound internet access.

```yaml
backup:
  enabled: true
  provider: volume
  volume:
    capacity: 10
  retention:
    enabled: true
    dryRun: false
```

- **Retention is required.** The volume has a fixed size, so the chart refuses `volume` unless
  `backup.retention.enabled` is `true` and `backup.retention.dryRun` is `false`. The backup job deletes
  old verified backups after each backup, keeping `keepDaily` and `keepWeekly`; there is no separate
  cleanup job, and `backup.retention.schedule` and `backup.retention.resources` are not used.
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
  into a new one (see [Restoring a backup](#restoring-a-backup)). A release never deletes a volume set
  it mounts this way.
- **A bucket is the safer place for production backups.** Deleting the GVC deletes the volume set and
  every dump on it, the volume takes no snapshots, and nothing stops a job that mounts it from deleting
  dumps. In a GVC with several locations each location has its own volume, so a restore sees the dumps
  of the location it runs in. A BYOK location needs shared storage set up before it can hold a shared
  volume set.

### Bucket versioning (recommended)

The backup credential cannot delete, but S3 and MinIO still let it overwrite a key. Turn on
versioning so an overwritten or deleted backup stays recoverable as a noncurrent version, and keep a
noncurrent-version expiry rule ([Backup retention](#backup-retention)) to reclaim the space:

```bash
aws s3api put-bucket-versioning --bucket BUCKET_NAME --versioning-configuration Status=Enabled
gcloud storage buckets update gs://BUCKET_NAME --versioning
mc version enable ALIAS/BUCKET_NAME
```

## Upgrading to 4.2.0: tighten the backup credential

Backups keep working on upgrade with the permissions you already have. To make sure the backup job
can no longer delete your backups, replace its credential:

- **AWS:** replace the JSON of the IAM policy named in `backup.aws.policyName` with the backup policy
  in [AWS S3](#aws-s3) step 3. The chart cannot change a policy in your AWS account.
- **MinIO:** create the `pg-backup-writer` user as in [MinIO / S3-compatible](#minio--s3-compatible)
  step 3, but store its keys in a NEW secret, because your release's current secret already holds the
  old keys:

  ```bash
  cpln secret create-dictionary --name my-postgres-minio-writer \
    --entry accessKey=pg-backup-writer --entry secretKey="$WRITER_SECRET"
  ```

  Then upgrade with `backup.minio.credentialsSecretName: my-postgres-minio-writer`. Once a backup has
  run with it, remove the old keys' access if they are not used elsewhere.
- **GCP:** nothing to do. The chart now grants the backup Storage Object Creator and Storage Object
  Viewer instead of Storage Object Admin.

## Backup retention

Old backups are removed either by the chart's **retention cleanup** (AWS S3 and MinIO) or by a
**lifecycle rule** on the bucket (any provider). Use one, not both. With `backup.provider: volume`
the backup job applies the same daily/weekly policy itself after each backup (see
[Volume set](#volume-set-no-bucket)).

### Retention cleanup

Set `backup.retention.enabled: true`. A separate cron job, `{release}-postgres-backup-cleanup`, runs
on `backup.retention.schedule` with its own identity and credential. It starts in dry run: it logs
what it would delete and deletes nothing. Read a few runs, then set `backup.retention.dryRun: false`.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres-backup-cleanup"}' --since 48h
```

How retention decides:

- **Only verified backups count:** a dump with a manifest from this release, whose size and checksum
  still match the stored object. Everything else under the prefix is left alone.
- **It keeps** the newest backup of each of the `keepDaily` most recent days that have one, plus the
  newest of each of the `keepWeekly` most recent ISO weeks (UTC) that have one. A gap in backups
  never expires the last good ones, because it counts days and weeks that have a backup.
- **It deletes** the other verified backups (the dump first, then its manifest), and manifests whose
  dump is gone. In dry run it logs `WOULD DELETE <key>` instead, and a `RESULT` line either way.
- **It never deletes** a dump without a manifest: every backup taken by a version without
  verified backups (before 3.5.0, or 4.0.0 to 4.1.0), and any upload
  that failed its checks. It lists them under `UNVERIFIED (kept)`. Delete those yourself when you no
  longer need them, with your own credential (`aws s3 rm s3://BUCKET_NAME/PREFIX/OLD_BACKUP_FILE.sql.gz`).
- **One prefix per release.** Manifests name the release's server, so the cleanup ignores another
  release's backups, but give each release its own `prefix` anyway.
- **Fewer verified backups than the policy keeps** (the first `keepDaily` days after you turn it on):
  it deletes nothing, logs `history shorter than policy, nothing to delete`, and succeeds. With **no**
  verified backup at all it fails like a stale history (below), so turn retention on after the first
  backup with this version has run, or expect one failed cleanup run.
- **It fails and deletes nothing** when there is no verified backup, or the newest one is older
  than `maxAgeHours` (`REFUSING: STALE`, your backups have stopped), or on any listing or read error. A failed cleanup
  run is an alert about your backups.

With the cleanup on, **remove any age-based expiry rule on the prefix** (such as a 30-day rule): it
deletes backups the policy keeps and ignores every check above. Keep a noncurrent-version rule on a
versioned bucket, because the cleanup's deletes only add delete markers there:

```bash
cat > lifecycle.json <<'JSON'
{"Rules":[{"ID":"db-backups-noncurrent","Filter":{"Prefix":"PREFIX/"},"Status":"Enabled",
  "NoncurrentVersionExpiration":{"NoncurrentDays":7},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":1}}]}
JSON
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
mc ilm rule add --noncurrent-expire-days 7 --prefix "PREFIX/" ALIAS/BUCKET_NAME
```

`put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**: check with
`aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME` first and add them to the file.

### Lifecycle rule

Without the cleanup (and on GCS), expire objects under the backup prefix with a lifecycle rule. An
age rule keeps no minimum: if backups stop running, the last ones expire too. Set the window to at
least your retention plus one backup interval.

**AWS S3** (replaces every existing rule; check first as above):

```bash
cat > lifecycle.json <<'JSON'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"PREFIX/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
JSON
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage** (`--lifecycle-file` also **replaces the bucket's existing rules**; check with
`gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first):

```bash
cat > lifecycle.json <<'JSON'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["PREFIX/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["PREFIX/"]}}]}
JSON
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

**MinIO** (adds a rule alongside existing ones; run it as the root user):

```bash
mc ilm rule add --expire-days 30 --noncurrent-expire-days 1 --prefix "PREFIX/" ALIAS/BUCKET_NAME
mc ilm rule ls ALIAS/BUCKET_NAME
```

## Upgrading from 3.x

New installs run PostgreSQL 19. A 3.x release's data directory was created by PostgreSQL 18 (or the
major of the image it ran), and a data directory only opens with its own major. Before PostgreSQL
starts, a guard compares the data's major with the image's, and on a mismatch it does not start the
server and changes nothing on the volume. You then convert the data in place, stay on 18, or move it
with a dump and restore.

**Move to PostgreSQL 19 in place** (recommended; same release, clients unchanged; the server is down
while the data is converted). With a `pgvector/pgvector` image, set `image` to the `-pg19` tag of the same pgvector
version for the upgrade: the server installs that pgvector for both majors from the PostgreSQL apt repository, so it
needs outbound HTTPS to `apt.postgresql.org` and `deb.debian.org`.

1. Take a backup, or check that the latest volume snapshot is recent.
2. Upgrade with the in-place upgrade on. The server starts on the
   [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image, which runs
   `pg_upgrade --link` on the volume and then serves the converted data on PostgreSQL 19:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set majorUpgrade.enabled=true
   ```
3. Wait for the end of the conversion in the logs:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "Upgrade to PostgreSQL"' --since 30m
   ```
4. Upgrade again with `majorUpgrade.enabled: false` and without an `image` pin, so the server moves to
   `postgres:19`. Keep it off in your values from then on.

The conversion keeps your indexes as they are (no reindex) and refreshes the planner statistics of
every database before the server accepts connections. While it runs the replica reports ready, so
the platform does not restart it part-way.

**If the upgrade is interrupted** before the conversion finished (the server restarted part-way, or
`pg_upgrade` stopped on something it cannot convert), the server does not start again on its own: the
logs repeat `[pg-upgrade] HOLDING`, and the original PostgreSQL 18 files are in `PGDATA/old`. Read why it
stopped, turn the upgrade off with the image on 18, then put the files back. Turn the upgrade off first:
while it is on, a restart runs the conversion again.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg_upgrade"' --since 1h
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
  --set majorUpgrade.enabled=false --set image=postgres:18
```

The server now holds with `[pg-guard] HOLDING` until the files are back. Restore them; it starts on
PostgreSQL 18 by itself within a few seconds of the lock file going away:

```bash
cpln workload exec RELEASE_NAME-postgres --gvc GVC_NAME --container postgresql -- bash -c \
  'cd "$PGDATA" && rm -rf new && mv old/* . && rmdir old && { [ ! -f global/pg_control.old ] || mv global/pg_control.old global/pg_control; } && rm -f upgrade_in_progress.lock && cat PG_VERSION'
```

Fix the cause the logs named, then run the in-place upgrade again. An upgrade interrupted after the
conversion finished needs nothing: the next start clears its lock and serves the PostgreSQL 19 data.

**A refused upgrade** leaves `cpln workload get-deployments RELEASE_NAME-postgres --gvc GVC_NAME`
not ready, and the logs repeat `[pg-guard] REFUSING TO START` with the exact fix every 30 seconds:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18 with this chart:** run the upgrade again with the image pinned, and keep
`image: postgres:18` in your values file for every later upgrade (`cpln helm upgrade` does not reuse
the installed values). The Console upgrade wizard keeps the installed image for you.

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set image=postgres:18
```

**Move to PostgreSQL 19, side by side** (clients change host; writes pause during the copy):

1. Install this version as a NEW release in the same GVC with the **same credentials secret**. The dump
   carries the old role's password hash, so a different secret would no longer match it.
2. Stop writes to the old release.
3. Copy everything from the old server into the new one, from inside the new container (the PostgreSQL 19
   `pg_dumpall` reads the old server; `psql` writes to the local server). `already exists` errors for the
   role and database the new server created at first boot are expected.

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dumpall -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" | psql -U "$POSTGRES_USER" -d postgres -q'
   ```

   For a large database, run the copy in the background inside the container and poll its log
   with later `exec` calls (`tail /tmp/migrate.log`):

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'nohup bash -c "PGPASSWORD=\"\$POSTGRES_PASSWORD\" pg_dumpall -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U \"\$POSTGRES_USER\" | psql -U \"\$POSTGRES_USER\" -d postgres -q" > /tmp/migrate.log 2>&1 &'
   ```
4. Compare row counts on both servers, point clients at `NEW_RELEASE-postgres` (or `NEW_RELEASE-pgbouncer`),
   then uninstall the old release.

**Move to PostgreSQL 19 under the same release name** (clients unchanged; down for the whole dump and
restore; needs backups to a bucket, or to a volume set that is kept on uninstall): take a backup with the backup job (enable it on the 3.x release if needed),
uninstall the release, install this version under the same name, and replay the backup as in
[Restoring a backup](#restoring-a-backup).

## Restoring a backup

### With the restore job

When backups are on, the release has a suspended cron workload, `{release}-postgres-restore`. It never
runs on its own. Start it to replay a backup into this release's database:

```bash
cpln workload cron start RELEASE_NAME-postgres-restore --gvc GVC_NAME --location LOCATION
cpln workload cron get RELEASE_NAME-postgres-restore --gvc GVC_NAME
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres-restore"} |= "RESTORE"' --since 30m
```

The restore job and the `volume` destination need backup image `19.3.0` or later (the default). The job picks the newest verified backup, reads it in full and compares its size and checksum with the
manifest, and only then replays it. The run is `Successful` and the log ends with `RESTORE COMPLETE`
when every statement was applied; otherwise the last line is `RESTORE FAILED:` with the reason.

- **It restores into an empty database.** A target that already holds tables is refused. Restore into
  a new release, or drop the databases first (see [By hand](#by-hand)).
- **The superuser keeps the password in this release's secret.** Every other role comes back with the
  password it had when the backup was taken.
- **A backup restores into the same PostgreSQL major or a newer one.** A dump from a newer major is refused.

Add `--env NAME=VALUE` to the `cron start` command to change what is restored:

| Variable | Use |
|---|---|
| `RESTORE_DUMP` | The backup to restore, by file name (`postgres-2027-01-31T02-00-00Z.sql.gz`). **Required with `aws` and `minio`**, where the backup credential cannot list the bucket; with `gcp` and `volume` the default is the newest verified backup. |
| `RESTORE_FROM` | Read another release's backups: `OTHER_RELEASE-postgres` on a dump volume set this release mounts, or with `gcp` another `prefix` in the same bucket. With `aws` and `minio` the backup credential reads only its own prefix. |
| `RESTORE_ALLOW_UNVERIFIED` | `true`, together with `RESTORE_DUMP`, restores a backup that has no manifest (taken by a version without verified backups). It must still be a complete dump. The job never picks a backup without a manifest by itself. |
| `RESTORE_ALLOW_NONEMPTY` | `true` replays over a database that holds tables. Existing tables are not rolled back; expect errors. |

**Restore another release's volume backups into a new release** (after an uninstall, or to move to a
new PostgreSQL major): install the new release with the old dump volume set, then start its restore job
with the old release's folder.

```bash
cpln helm install NEW_RELEASE CHART --gvc GVC_NAME \
  --set config.credentialsSecretName=my-postgres-credentials \
  --set backup.enabled=true --set backup.provider=volume \
  --set backup.retention.enabled=true --set backup.retention.dryRun=false \
  --set backup.volume.existingVolumeset=OLD_RELEASE-postgres-dumps

cpln workload cron start NEW_RELEASE-postgres-restore --gvc GVC_NAME --location LOCATION \
  --env RESTORE_FROM=OLD_RELEASE-postgres
```

The new release then writes its own backups to its own folder on the same volume set, and its retention
never deletes the old release's dumps.

### By hand

Each backup is a gzip-compressed `pg_dumpall` script; replay it against the `postgres` maintenance database as the superuser from your prerequisite secret. Run it from a client that can reach both the bucket and the server — a workload inside the GVC, or your own machine with `cpln port-forward RELEASE_NAME-postgres 5432:5432 --gvc GVC_NAME` open and `--host=127.0.0.1` in place of the internal hostname. `already exists` errors for the role and database the server created at first boot are expected.

Pick a backup that has a `.manifest.json` next to it, and check the download against the manifest
before replaying it (needs `jq`; on macOS use `shasum -a 256` for `sha256sum`). Backups taken before 3.5.0, or by
4.0.0 to 4.1.0, have no manifest; skip the check for those.

```bash
aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" backup.sql.gz
aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz.manifest.json" manifest.json
[ "$(jq -r .sha256 manifest.json)" = "$(sha256sum backup.sql.gz | cut -d' ' -f1)" ] && echo VERIFIED

export PGPASSWORD="PASSWORD"
gunzip -c backup.sql.gz \
  | psql --host=RELEASE_NAME-postgres.GVC_NAME.cpln.local --port=5432 --username=USERNAME --dbname=postgres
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
H=RELEASE_NAME-postgres.GVC_NAME.cpln.local

# the databases the backup holds
gunzip -c backup.sql.gz | grep '^CREATE DATABASE'

# once for each database listed
psql --host=$H --port=5432 --username=USERNAME --dbname=template1 -c 'DROP DATABASE "DATABASE" WITH (FORCE)'

# only if you also keep data in the postgres database
psql --host=$H --port=5432 --username=USERNAME --dbname=template1 -c 'DROP DATABASE postgres WITH (FORCE)'
psql --host=$H --port=5432 --username=USERNAME --dbname=template1 -c 'CREATE DATABASE postgres'

gunzip -c backup.sql.gz \
  | psql --host=$H --port=5432 --username=USERNAME --dbname=postgres 2> restore-errors.log
grep -E 'ERROR|FATAL' restore-errors.log | grep -v 'already exists'

unset PGPASSWORD
```

The last command prints nothing when the restore is complete: `already exists` errors are for the role
the server keeps. Any other error line (`duplicate key value`, `permission denied`) is a part of the dump
that was not restored. Every database in the backup returns to its state at the time of the backup.

Use `gsutil cp "gs://BUCKET_NAME/PREFIX/…" .` for GCS. For MinIO, run
`aws configure set default.s3.addressing_style path`, export `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY`, and add `--endpoint-url "http://MINIO_ENDPOINT:9000"` to each `aws s3 cp`.

A dump restores into the same PostgreSQL major or a newer one. The default backup image (19.3.0) also
dumps a server pinned to 17 or 18; replaying such a dump into that OLDER major can print
`unrecognized configuration parameter` errors on `SET` lines, which psql skips. If you stay on 18 long
term and restore into 18, set `backup.image` to `ghcr.io/controlplane-com/backup-images/postgres-backup:18.4.0`.

## Connecting

| What | Where |
|---|---|
| PostgreSQL, pooled (when `pgbouncer.enabled`) | `{release}-pgbouncer.{gvc}.cpln.local:5432` |
| PostgreSQL, direct | `{release}-postgres.{gvc}.cpln.local:5432` |
| Credentials | the `dictionary` secret named by `config.credentialsSecretName` — `cpln secret reveal <name> -o yaml` |

Internal only — this template exposes no public endpoint.

## Important Notes

- **The credentials secret must exist before you install.** Without it the workload wedges with no
  log output at all; see Prerequisites for the one diagnostic that shows it.
- **Changing the secret after the first boot does not change the database.** `POSTGRES_USER`,
  `POSTGRES_PASSWORD` and `POSTGRES_DB` are only read when `PGDATA` is empty. Rotate with
  `ALTER ROLE ... PASSWORD` instead, then update the secret to match.
- **Do not scale this workload past one replica** — a single volume set backs a single server, and a
  second replica cannot mount it.
- **Move an existing release to a new PostgreSQL major with `majorUpgrade.enabled` or a dump and restore, never an image change**:
  see [Upgrading from 3.x](#upgrading-from-3x). Once you pin `image`, keep it in your values on every upgrade.
- **Turn `majorUpgrade.enabled` off once the conversion has finished.** Left on, the server keeps running the
  pgautoupgrade image instead of `image`.
- **Capacity AI (`capacityAI: true`) sizes the server between `resources.minCpu` / `minMemory` and the
  maximums.** Some locations restart the database to apply a new size. With it off, the platform refuses
  a minimum below a quarter of the maximum on this workload.
- **The dump volume set of `backup.provider: volume` is kept on uninstall and keeps being billed** until
  you delete it. To install again under the same release name, set `backup.volume.existingVolumeset` to it.
- **`helm uninstall` deletes the volume set**, so the data does not survive a reinstall (its final
  snapshot is kept 7 days). The credentials secret is yours and is left alone.
- **A `helm upgrade` restarts the server.** Nothing limits the rollout on a stateful workload, so
  treat every upgrade as a short planned write outage.
- **Firewall changes take 30–150 seconds to take effect.** After changing `internalAccess`, re-test
  rather than trusting the first response.
- **Upgrading from 4.0.2 or earlier turns on daily volume snapshots.** Earlier versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` to keep them off.

## Links

- [PostgreSQL documentation](https://www.postgresql.org/docs/)
- [PostgreSQL backup and restore](https://www.postgresql.org/docs/current/backup-dump.html)
- [PgBouncer configuration](https://www.pgbouncer.org/config.html)
- [postgres Docker image](https://hub.docker.com/_/postgres)
- [Create a Control Plane cloud account](https://docs.controlplane.com/guides/create-cloud-account)
