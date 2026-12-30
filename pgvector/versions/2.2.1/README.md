# pgvector

PostgreSQL 19 with the [pgvector](https://github.com/pgvector/pgvector) extension pre-installed
**and already created**, so a fresh install can store embeddings and run similarity search
immediately. One server on a persistent volume, with an optional PgBouncer connection
pooler and optional scheduled backups to object storage.

## Architecture

- **pgvector workload** (`{release}-pgvector`, stateful) — one replica, PostgreSQL 19 with pgvector 0.8.7, port 5432. A start-up guard refuses to start PostgreSQL on a data directory from another major version unless you turn on the in-place upgrade (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Volume set** (`{release}-pgvector-vs`) — `PGDATA` on `ext4`, general-purpose SSD, snapshotted daily and kept 7 days by default (`volumeset.snapshots`), plus a final snapshot on delete.
- **First-boot SQL secret** (`{release}-pgvector-init`) — mounted at `/docker-entrypoint-initdb.d/00-pgvector.sql`; runs `CREATE EXTENSION vector`. Holds no credentials.
- **PgBouncer workload** (`{release}-pgbouncer`, serverless) — connection pooler in front of the database. Optional (`pgbouncer.enabled`).
- **Backup workload** (`{release}-pgvector-backup`, cron) — scheduled `pg_dumpall` to S3, GCS or MinIO. Optional (`backup.enabled`).
- **Identity and policy** — `reveal` on exactly the secrets this release uses, plus a bucket-scoped cloud binding when backups are on.

The database credentials are a secret you create yourself — this chart never writes a credential.

## Prerequisites

1. **A database credentials secret — create it BEFORE installing.** A `dictionary` secret with
   exactly the keys `username`, `password` and `database`.

   ```bash
   cpln secret create-dictionary --name my-pgvector-credentials \
     --entry username=pgvector \
     --entry password="$(openssl rand -hex 24)" \
     --entry database=vectors
   ```

   Then set `config.credentialsSecretName` to that name. Read it back later with
   `cpln secret reveal my-pgvector-credentials -o yaml`.

   **If the secret does not exist at install time the deployment wedges silently** — `cpln logs`
   returns zero lines, because the container never starts. The only diagnostic is
   `status.versions[].message` in `cpln workload get-deployments {release}-pgvector -o yaml` (note
   **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the secret and it
   recovers on its own within about ten minutes, or run
   `cpln workload force-redeployment {release}-pgvector`.

2. **For backups only** — a bucket and, for AWS or GCP, a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account):
   - **AWS S3** — bucket + cloud account + a bucket-scoped IAM policy.
   - **Google Cloud Storage** — bucket + cloud account with the Storage Admin role.
   - **MinIO / S3-compatible** — bucket + endpoint + a credentials secret. No cloud account.

   See [Storage setup](#storage-setup) for the steps per provider.

## Configuration

### Server, resources and database

```yaml
image: pgvector/pgvector:0.8.7-pg19 # PostgreSQL 19 + pgvector 0.8.7 (Debian bookworm). Upgrading a 1.x release: keep -pg18 (README, "Upgrading from 1.x")

resources:
  minCpu: 300m
  minMemory: 512Mi
  maxCpu: 1000m     # vector search is CPU-bound; keep maxCpu:minCpu at or below 4:1 or the apply is rejected
  maxMemory: 2048Mi # HNSW index builds are far faster when the graph fits in memory

config:
  # REQUIRED PREREQUISITE SECRET — CREATE IT BEFORE YOU INSTALL.
  # A `dictionary` secret holding exactly three keys: `username`, `password`
  # and `database`. If it does not exist at install time the deployment
  # WEDGES silently — `cpln logs` returns nothing at all. See Prerequisites
  # in the README for the exact `cpln secret create-dictionary` command.
  credentialsSecretName: my-pgvector-credentials

  # Extra extensions created alongside `vector`, FIRST BOOT ONLY (ignored on an
  # existing volume). Must already exist in the image, e.g. pg_trgm, pgcrypto,
  # btree_gin. An unknown name fails the first boot — see the README.
  extraExtensions: []
```

### In-place major upgrade

```yaml
# In-place upgrade of an older data directory (PostgreSQL 18 or earlier) to PostgreSQL 19 (README, "Upgrading
# from 1.x"). true: the server runs the pgautoupgrade image, which converts the data in place and then serves it;
# pgvector for both majors is installed at start, at the version of `image`. Set it back to false once the logs
# show "Upgrade to PostgreSQL 19 complete"; the server then runs `image`.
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
internalAccess: # Sets the internal firewall scope - if set to none, nothing in the GVC can reach the database
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads:  # Note: can only be used if type is same-gvc or workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME

publicAccess:
  enabled: false # exposes 5432 via a TCP load balancer; connections are unencrypted — prefer internal access
```

### PgBouncer connection pooler

PgBouncer multiplexes many application connections into a small pool of real database connections —
the bursty, short-lived connections typical of RAG and embedding services. When enabled it becomes
the endpoint your applications connect to, reading the same credentials secret as the database.

```yaml
pgbouncer:
  enabled: false
  image: edoburu/pgbouncer:v1.25.2-p0
  poolMode: transaction # session, transaction, statement; in transaction mode session GUCs LEAK between clients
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

```yaml
backup:
  enabled: false
  image: ghcr.io/controlplane-com/backup-images/postgres-backup:19.1.0 # PG19 client; also backs up a server pinned to -pg18
  schedule: "0 2 * * *"   # daily at 2am UTC

  resources:
    cpu: 100m
    memory: 128Mi

  provider: aws # Options: aws, gcp, or minio

  aws:
    bucket: my-pgvector-bucket
    region: us-east-1
    cloudAccountName: my-s3-cloud-account
    policyName: my-pgvector-backup-policy # bucket-scoped IAM policy, see README
    prefix: pgvector/backups # folder name where your backups will be stored

  gcp:
    bucket: my-pgvector-bucket
    cloudAccountName: my-gcs-cloud-account
    prefix: pgvector/backups # folder name where your backups will be stored

  minio: # Backup to a self-hosted MinIO workload (or any S3-compatible endpoint)
    endpoint: http://my-minio-workload:9000 # e.g. http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000 for an internal MinIO template deployment
    bucket: my-pgvector-bucket
    # REQUIRED PREREQUISITE SECRET when provider is `minio` — a `dictionary`
    # secret holding `accessKey` and `secretKey`. See Storage setup in the README.
    credentialsSecretName: my-pgvector-minio-credentials
    prefix: pgvector/backups # folder name where your backups will be stored
```

## Using pgvector

The extension is already created in your database, so start storing vectors directly:

```sql
CREATE TABLE items (id bigserial PRIMARY KEY, content text, embedding vector(1536));
CREATE INDEX ON items USING hnsw (embedding vector_cosine_ops);
SELECT id, content FROM items ORDER BY embedding <=> '[0.1,0.2,...]' LIMIT 5;
```

Distance operators: `<->` L2, `<=>` cosine, `<#>` negative inner product, `<+>` L1. Recall is tuned
per session with `SET hnsw.ef_search = 100;` (default `40`) or `SET ivfflat.probes = 10;`
(default `1`), and a large index builds far faster after `SET maintenance_work_mem = '512MB';`.

**Dimension limits are the most common surprise.** A `vector` column holds up to 16,000 dimensions
but can only be **indexed** up to 2,000 — so 1,536-dimension embeddings index fine, while
3,072-dimension ones do not. Use `halfvec` (indexable to 4,000) or fewer dimensions for those.

## Storage setup

Complete these before installing with `backup.enabled: true`.

### AWS S3

1. Create the bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.

2. If you do not have one yet, create a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the AWS account
   holding the bucket. Set `backup.aws.cloudAccountName` to its name.

3. Create an AWS IAM policy scoped to exactly that bucket (replace `YOUR_BUCKET_NAME`), and set
   `backup.aws.policyName` to the policy's name.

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
   deployed in the same GVC that is `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`.

3. Create the credentials secret and set `backup.minio.credentialsSecretName` to its name. For the
   `minio` template these are its `admin.username` and `admin.password`:

   ```bash
   cpln secret create-dictionary --name my-pgvector-minio-credentials \
     --entry accessKey=MINIO_ACCESS_KEY \
     --entry secretKey=MINIO_SECRET_KEY
   ```

### Backup retention

The backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

The rules below use the default prefix `pgvector/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"pgvector/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["pgvector/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["pgvector/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

**MinIO** (adds a rule alongside existing ones; the access key needs `s3:PutLifecycleConfiguration`, which the built-in `readwrite` policy grants):

```bash
mc ilm rule add --expire-days 30 --noncurrent-expire-days 1 --prefix "pgvector/backups/" ALIAS/BUCKET_NAME
mc ilm rule ls ALIAS/BUCKET_NAME
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Restoring a backup

The dumps are whole-cluster `pg_dumpall` output and contain `CREATE EXTENSION IF NOT EXISTS vector`,
so **restore into an image that carries pgvector** — replaying one into a stock `postgres` image fails
at that line. Replay the script against the `postgres` maintenance database as the superuser from your
prerequisite secret, from a client that can reach both the bucket and the server — a workload inside
the GVC, or your own machine with `cpln port-forward RELEASE_NAME-pgvector 5432:5432 --gvc GVC_NAME`
open and `--host=127.0.0.1` in place of the internal hostname. `already exists` errors for the role,
database and `vector` extension the server created at first boot are expected.

```bash
export PGPASSWORD="PASSWORD"

aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" - \
  | gunzip \
  | psql --host=RELEASE_NAME-pgvector.GVC_NAME.cpln.local --port=5432 --username=USERNAME --dbname=postgres

unset PGPASSWORD
```

Use `gsutil cp "gs://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" -` for GCS. For MinIO, run
`aws configure set default.s3.addressing_style path`, export `AWS_ACCESS_KEY_ID` and
`AWS_SECRET_ACCESS_KEY`, and add `--endpoint-url "http://MINIO_ENDPOINT:9000"` to the `aws s3 cp`.

**A replay adds what is missing; it does not roll data back.** It recreates roles, databases and tables
that no longer exist. Into a table that still exists it loads nothing (its `COPY` stops at the first row
that is already there) or, in a table without a primary key, adds every row a second time, and it resets
sequences to their backed-up values. `psql` still exits 0. A backup holds every database on the server,
so restore it onto a server without them: stop the applications, download the backup, drop each database
it holds, then replay it and read its errors:

```bash
export PGPASSWORD="PASSWORD"
H=RELEASE_NAME-pgvector.GVC_NAME.cpln.local

aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" backup.sql.gz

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

The last command prints nothing when the restore is complete: `already exists` errors are for the role and extension
the server keeps. Any other error line (`duplicate key value`, `permission denied`) is a part of the dump
that was not restored. Every database in the backup returns to its state at the time of the backup.

A dump taken by the default `postgres-backup:19.1.0` restores into PostgreSQL 19 or newer. Restoring it
into a server pinned to PostgreSQL 18 can print `unrecognized configuration parameter` errors on `SET`
lines, which `psql` skips; to keep backups that load cleanly into 18, set
`backup.image: ghcr.io/controlplane-com/backup-images/postgres-backup:18.1.0`.

## Upgrading from 1.x

New installs of 2.0.0 run PostgreSQL 19. A 1.x release's data directory is PostgreSQL 18, and a
PostgreSQL data directory only starts under the major version that created it. If a PostgreSQL 19 image
meets an 18 data directory, the container does not start PostgreSQL and changes nothing on the volume:
the replica stays not ready, and the logs repeat a `[pg-guard] REFUSING TO START` message with the exact
fix.

### Move to PostgreSQL 19 in place (recommended)

Same release and clients; the server is down while the data is converted.

1. Take a backup, or check that the latest volume snapshot is recent.
2. Upgrade with the in-place upgrade on and `image` on the PostgreSQL 19 image. The server starts on the
   [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image, installs pgvector for
   PostgreSQL 18 and 19 at the version of `image` (it needs outbound HTTPS to `apt.postgresql.org` and
   `deb.debian.org`), runs `pg_upgrade --link` on the volume and then serves the converted data on
   PostgreSQL 19:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set majorUpgrade.enabled=true --set image=pgvector/pgvector:0.8.7-pg19
   ```
3. Wait for the end of the conversion in the logs:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-pgvector"} |= "Upgrade to PostgreSQL"' --since 30m
   ```
4. Upgrade again with `majorUpgrade.enabled: false` and `image: pgvector/pgvector:0.8.7-pg19`. Keep the
   upgrade off in your values from then on.

The conversion keeps vector and other indexes as they are (no reindex or rebuild) and refreshes the
planner statistics of every database before the server accepts connections. While it runs the replica
reports ready, so the platform does not restart it part-way. Until step 4 the server logs a collation
version warning, because the upgrade image is a newer Debian release than `image`; step 4 ends it.

**If the upgrade is interrupted** before the conversion finished (the server restarted part-way, or
`pg_upgrade` stopped on something it cannot convert), the server does not start again on its own: the
logs repeat `[pg-upgrade] HOLDING`, and the original PostgreSQL 18 files are in `PGDATA/old`. Read why it
stopped, turn the upgrade off with the image on 18, then put the files back. Turn the upgrade off first:
while it is on, a restart runs the conversion again.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-pgvector"} |= "pg_upgrade"' --since 1h
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
  --set majorUpgrade.enabled=false --set image=pgvector/pgvector:0.8.7-pg18
```

The server now holds with `[pg-guard] HOLDING` until the files are back. Restore them; it starts on
PostgreSQL 18 by itself within a few seconds of the lock file going away:

```bash
cpln workload exec RELEASE_NAME-pgvector --gvc GVC_NAME --container pgvector -- bash -c \
  'cd "$PGDATA" && rm -rf new && mv old/* . && rmdir old && { [ ! -f global/pg_control.old ] || mv global/pg_control.old global/pg_control; } && rm -f upgrade_in_progress.lock && cat PG_VERSION'
```

Fix the cause the logs named, then run the in-place upgrade again. A `[pg-upgrade] HOLDING: could not
install pgvector` message stops before anything on the volume changes: allow the outbound traffic and
upgrade again. An upgrade interrupted after the conversion finished needs nothing: the next start clears
its lock and serves the PostgreSQL 19 data.

### Stay on PostgreSQL 18 with this chart

Pin the image, and keep the pin in your values file for every later upgrade (`cpln helm upgrade` does
not reuse the release's values):

```yaml
image: pgvector/pgvector:0.8.7-pg18
```

If an upgrade ran without the pin and the server refuses to start, run the same upgrade again with
`--set image=pgvector/pgvector:0.8.7-pg18`; the server comes back on its data. The Console wizard keeps
the installed image on upgrade and blocks a change to another major.

A 1.0.0 release that pinned `pgvector/pgvector:0.8.6-pg18` must move to `0.8.7-pg18`: the chart refuses
an official pgvector tag older than 0.8.7 (CVE-2026-103484). Existing data and indexes need nothing;
`ALTER EXTENSION vector UPDATE;` updates the version `\dx` reports.

### Move to PostgreSQL 19 with a dump and restore into a new release

1. Install 2.0.0 as a **new release** in the same GVC, with the **same credentials secret** and the same
   `config.extraExtensions`. The dump carries each role's password hash, so a different secret would no
   longer match.
2. Stop writes to the old release.
3. Stream the dump from the old server into the new one, inside the new container (the PostgreSQL 19
   `pg_dumpall` reads the 18 server; nothing binary crosses `cpln workload exec`):

   ```bash
   cpln workload exec NEW_RELEASE-pgvector --gvc GVC_NAME --container pgvector -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dumpall -h OLD_RELEASE-pgvector.GVC_NAME.cpln.local -U "$POSTGRES_USER" | psql -U "$POSTGRES_USER" -d postgres -q'
   ```

   `already exists` errors for the role, the database and the `vector` extension are expected. HNSW and
   IVFFlat indexes are rebuilt during the restore; for large ones raise `resources.maxMemory` first. For a
   large database, this form runs the copy in the background inside the container; poll
   `/tmp/migrate.log` until it ends:

   ```bash
   cpln workload exec NEW_RELEASE-pgvector --gvc GVC_NAME --container pgvector -- bash -c \
     'nohup bash -c "PGPASSWORD=\"\$POSTGRES_PASSWORD\" pg_dumpall -h OLD_RELEASE-pgvector.GVC_NAME.cpln.local -U \"\$POSTGRES_USER\" | psql -U \"\$POSTGRES_USER\" -d postgres -q" > /tmp/migrate.log 2>&1 &'
   cpln workload exec NEW_RELEASE-pgvector --gvc GVC_NAME --container pgvector -- tail -n 20 /tmp/migrate.log
   ```

4. Compare row counts on both servers, then point your applications at `NEW_RELEASE-pgvector` (or
   `NEW_RELEASE-pgbouncer`).
5. Uninstall the old release.

To keep the release name instead, take a backup with the backup job, uninstall the release, install 2.0.0
under the same name, and follow [Restoring a backup](#restoring-a-backup). Clients are unchanged, and
the database is down from the uninstall until the restore finishes.

## High availability

This template is a single server: a node failure reschedules it and reattaches the same volume, so
the exposure is minutes of downtime, not data loss. For automatic failover use
`postgres-highly-available`, whose image also carries pgvector; check its README for the PostgreSQL
and pgvector versions it runs, which can differ from this template's.

## Connecting

| What | Where |
|---|---|
| PostgreSQL, pooled (when `pgbouncer.enabled`) | `{release}-pgbouncer.{gvc}.cpln.local:5432` |
| PostgreSQL, direct | `{release}-pgvector.{gvc}.cpln.local:5432` |
| PostgreSQL, public (when `publicAccess.enabled`) | `status.canonicalEndpoint` from `cpln workload get {release}-pgvector -o yaml`, port 5432 |
| Credentials | the `dictionary` secret named by `config.credentialsSecretName` — `cpln secret reveal <name> -o yaml` |

## Important Notes

- **The credentials secret must exist before you install.** Without it the workload wedges with no
  log output at all; see Prerequisites for the one diagnostic that shows it.
- **`config.extraExtensions` and the credentials are read only when the data directory is empty.**
  Changing either later does nothing: add an extension with `CREATE EXTENSION IF NOT EXISTS pg_trgm;`
  and rotate a password with `ALTER ROLE ... PASSWORD`, updating the secret to match, then force a
  redeployment of the PgBouncer and backup workloads so they pick up the new password.
- **A bad `extraExtensions` name crashes the first boot, and the restart skips initialization.**
  `vector` is created first, so the server returns healthy with `vector` but without your extra
  extension — create it by hand, or reinstall while the volume is still empty.
- **`publicAccess` is unencrypted** — the image ships no TLS certificate, so `sslmode=require` fails.
- **In `transaction` pool mode, a plain `SET hnsw.ef_search` LEAKS BETWEEN CLIENTS.** PgBouncer hands
  the same server connection to different clients, so your `SET` can be read or overwritten by another
  client's session, or fail with `unrecognized configuration parameter "hnsw.ef_search"`. Direct
  connections and `poolMode: session` do not leak. `ef_search` controls recall, so set it per query
  inside a transaction:
- **Upgrading from 2.0.1 or earlier turns on daily volume snapshots.** Earlier versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` to keep them off.

  ```sql
  BEGIN; SET LOCAL hnsw.ef_search = 100; SELECT ...; COMMIT;
  ```

  Or use `poolMode: session`, at the cost of the connection multiplexing PgBouncer is there for.
- **Do not scale this workload past one replica** — a second stateful replica gets its own volume,
  which is a second empty database, not a replica.
- **A `helm upgrade` restarts the server.** Nothing limits the rollout on a stateful workload, so
  treat every upgrade, and the loss of the replica, as a short planned write outage. Data is never at
  risk: the same volume reattaches.
- **Restore with a `psql` at least as new as the backup image** (19 for the default). An older client
  emits `invalid command \unrestrict` against a newer dump. The restore still completes, but the error
  is alarming and avoidable.
- **Move an existing release to another PostgreSQL major with `majorUpgrade.enabled` or a dump and
  restore, never an image change**, and once the image is pinned keep it in your values file; see
  [Upgrading from 1.x](#upgrading-from-1x).
- **Turn `majorUpgrade.enabled` off once the conversion has finished.** Left on, the server keeps running
  the pgautoupgrade image instead of `image`.
- **`helm uninstall` deletes the volume set**, so data does not survive a reinstall. Your credentials
  secret is left alone.
- **Firewall changes can take several minutes to take effect.** After changing
  `internalAccess` or `publicAccess`, re-test rather than trusting the first response.

## Links

- [pgvector documentation](https://github.com/pgvector/pgvector)
- [pgvector Docker image](https://hub.docker.com/r/pgvector/pgvector)
- [PostgreSQL 19 documentation](https://www.postgresql.org/docs/19/index.html)
- [PgBouncer configuration](https://www.pgbouncer.org/config.html)
- [Create a Control Plane cloud account](https://docs.controlplane.com/guides/create-cloud-account)
