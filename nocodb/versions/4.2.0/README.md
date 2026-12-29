# NocoDB

> **Upgrading from 3.x:** in HA mode the database members and etcd stop accepting connections from outside the
> release, and Patroni's REST API needs a password for changes — see [Upgrading from 3.x](#upgrading-from-3x).
>
> **Upgrading from 2.x:** create a super-admin secret holding the email of your **current** super admin before you
> upgrade, and set `admin.secretName` to it — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** a single-instance database (the default) needs `postgres.image: postgres:18` in your
> values; the HA database upgrades in place and keeps PostgreSQL 17 — see [Upgrading from 1.x](#upgrading-from-1x).
> From 1.3.x, also create the database and Redis secrets first — see [Upgrading from 1.3.x](#upgrading-from-13x).

NocoDB is a no-code database and spreadsheet-style app builder — the self-hosted Airtable alternative with grid, kanban, gallery and calendar views, forms, automations and a REST API. This template deploys NocoDB Community Edition backed by Postgres (all metadata), Redis (realtime, cache, rate limiting) and local or S3 attachment storage.

## Architecture

- **NocoDB server** — a `stateful` HTTP workload (`{release}-nocodb`, port 8080) serving the UI, REST/GraphQL API and live updates; scale with `nocodb.replicas` (requires S3 storage). Runs meta-database migrations automatically on boot.
- **PostgreSQL** — the metadata store holding every base, table, view, user and automation. Either the `postgres` subchart (single instance, default; PostgreSQL 19) or the `postgres-highly-available` subchart (3 Patroni replicas + 3 etcd + HAProxy, opt-in; PostgreSQL 18 for new clusters), whose members and etcd accept connections only from the release's own database workloads; NocoDB connects through HAProxy. In single-instance mode a boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Redis** — bundled single-node workload with AOF persistence; job/event pub-sub, metadata cache and rate limiter. Required — it is what makes more than one replica coherent. Live updates reach the browser over HTTP long-poll (`POST /jobs/listen`) backed by this pub-sub, not over websockets.
- **Attachment volumeset** — local attachment storage at `/usr/app/data`; created only when `storage.type: local`.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. The bundled PostgreSQL initializes from it and NocoDB connects with it, in either database mode.
- **Redis credentials secret** (dictionary) — *not created by this template*; you create it before install. Redis requires its password and NocoDB connects with it.
- **Identity + policy** — grants the workloads `reveal` on exactly the secrets they mount; carries the AWS cloud-account link in keyless S3 mode.

## Prerequisites

**Four dictionary secrets must exist BEFORE you install.** They hold credentials, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

- **Database credentials** — the bundled PostgreSQL initializes with these and NocoDB connects with them:

  ```bash
  cpln secret create-dictionary --name my-nocodb-db-credentials \
    --entry username=nocodb \
    --entry password="$(openssl rand -hex 24)" \
    --entry database=nocodb
  ```

  Set its name in the key of the database mode you use: `postgres.config.credentialsSecretName` (single-instance, the default) or `postgresHA.config.credentialsSecretName` (HA). Use only letters, digits, `-` and `_` in all three values: NocoDB receives them inside its `NC_DB` connection URL, unencoded, so other characters break the connection. Secret names are org-wide, so give each nocodb release its own secret. PostgreSQL reads the secret only when its data is first initialized — see [Rotating the database password](#rotating-the-database-password).

- **Redis password** — the bundled Redis requires it and NocoDB connects with it:

  ```bash
  cpln secret create-dictionary --name my-nocodb-redis \
    --entry password="$(openssl rand -hex 24)"
  ```

  Set its name in `redis.credentialsSecretName`. Use only letters, digits, `-` and `_`: NocoDB receives the password inside its `NC_REDIS_URL`, unencoded. Give each nocodb release its own secret. To change it later, see [Rotating the Redis password](#rotating-the-redis-password).

- **Root-of-trust keys — create it BEFORE installing.** The server references it by name (`secrets.name`, default `my-nocodb-secrets`) and the deployment wedges on a missing secret. It holds NocoDB's two root-of-trust keys, both **write-once**: rotating `NC_AUTH_JWT_SECRET` logs out every user, and changing `NC_CONNECTION_ENCRYPT_KEY` makes the stored credentials of external data sources undecryptable (upstream has no re-encryption path).

  ```bash
  cpln secret create-dictionary --name my-nocodb-secrets \
    --entry NC_AUTH_JWT_SECRET="$(openssl rand -hex 64)" \
    --entry NC_CONNECTION_ENCRYPT_KEY="$(openssl rand -hex 32)"
  ```

- **Super admin** — NocoDB creates this account (role super admin) before it serves its first request, so nobody can claim a fresh instance from the signup page. `NC_ADMIN_PASSWORD` needs at least 8 characters; a shorter one makes NocoDB exit at boot with `Invalid admin password`.

  ```bash
  cpln secret create-dictionary --name my-nocodb-admin \
    --entry NC_ADMIN_EMAIL=admin@example.com \
    --entry NC_ADMIN_PASSWORD="$(openssl rand -hex 16)"
  cpln secret reveal my-nocodb-admin -o yaml    # data.NC_ADMIN_PASSWORD is the password you sign in with
  ```

  Set its name in `admin.secretName`. NocoDB applies it at every start — see [Super admin](#super-admin) for what that means for password changes.

- **(Only for S3 attachment storage)** a bucket on AWS S3 (keyless via a Control Plane cloud account + a bucket-scoped IAM policy) or a MinIO/S3-compatible server plus a static-key dictionary secret — see Storage setup.
- **(Only for database backups)** a bucket on AWS S3, Google Cloud Storage or a MinIO/S3-compatible server, plus a Control Plane cloud account for the first two — see Storage setup. With `provider: minio` (either database mode) the endpoint's keys are a prerequisite dictionary secret — see that section.
- **(Optional, only for authenticated SMTP)** a dictionary secret with `NC_SMTP_USERNAME` + `NC_SMTP_PASSWORD`, referenced via `smtp.auth.secretName`.

  ```bash
  cpln secret create-dictionary --name my-nocodb-smtp \
    --entry NC_SMTP_USERNAME=apikey --entry NC_SMTP_PASSWORD=changeme
  ```

**If any of these secrets does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the containers never start, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-nocodb --gvc GVC_NAME -o yaml` — for the Redis secret, also `RELEASE_NAME-nocodb-redis` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own, which can take around 10 minutes — poll rather than giving up — or skip the wait with `cpln workload force-redeployment`.

## Configuration

### NocoDB server

```yaml
nocodb:
  image: nocodb/nocodb:2026.12.0
  replicas: 1                 # >1 requires storage.type: s3; replicas coordinate through Redis. 2 absorbs the first-upgrade Redis restart — see Important Notes
  siteUrl: ""                 # empty = derive from the canonical *.cpln.app endpoint; set (with https://) for a custom domain
  allowLocalWebhooks: false   # allow webhooks to same-GVC/private targets (*.cpln.local); off = NocoDB's SSRF guard blocks them
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi            # upstream recommends 4 vCPU / 8 GB for a busy multi-team instance
```

### Prerequisite secret

```yaml
secrets:
  name: my-nocodb-secrets     # dictionary secret with NC_AUTH_JWT_SECRET + NC_CONNECTION_ENCRYPT_KEY — MUST exist before install
```

### Super admin

```yaml
admin:
  secretName: my-nocodb-admin # dictionary secret with NC_ADMIN_EMAIL + NC_ADMIN_PASSWORD — MUST exist before install
```

NocoDB reads `NC_ADMIN_EMAIL` and `NC_ADMIN_PASSWORD` at every start, not only the first:

- **The secret is the source of truth for the super admin.** A password changed in the UI works until the next restart, then the secret's password applies again. To change the password, edit `NC_ADMIN_PASSWORD` with `cpln secret edit my-nocodb-admin` (it opens the secret as YAML in your editor) and run `cpln workload force-redeployment RELEASE_NAME-nocodb --gvc GVC_NAME`; this also signs the super admin out of existing sessions.
- **A different email renames the existing super admin** (bases and roles stay with it). If another account already uses the new email, NocoDB moves that account's base access to the super admin and deletes the account.

**Recommended after your first sign-in:** turn on **Allow signup only using invite url** under the user menu → **Admin Panel → Settings** (`admin?tab=settings` in the app URL), so only invited users can create accounts. Until you do, a visitor who signs up gets a viewer account with no access to any workspace; the super admin is never up for grabs.

### Attachment storage

```yaml
storage:
  type: local                 # local | s3 (s3 required for nocodb.replicas > 1)
  local:
    volumeset:
      capacity: 10            # GiB (minimum 10); mounted at /usr/app/data
      snapshots:
        schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
        retentionDuration: 7d    # how long each snapshot is kept
  s3:
    bucket: my-nocodb-bucket
    region: us-east-1
    endpoint: ""              # set for S3-compatible servers (e.g. http://my-minio-workload:9000)
    forcePathStyle: false     # true for most S3-compatible servers (MinIO, SeaweedFS)
    cloudAccountName: my-s3-cloud-account   # keyless auth (AWS) — used only when auth.secretName is empty
    policyName: my-nocodb-s3-policy         # your pre-created IAM policy (JSON below)
    auth:
      secretName: ""          # optional dictionary secret with NC_S3_ACCESS_KEY + NC_S3_ACCESS_SECRET; required for MinIO
  fileUploadSizeLimit: 20971520   # max single attachment size in BYTES (upstream default 20971520 = 20 MiB); applies to both storage modes
```

The local attachment volume is snapshotted on the schedule above (a 5-field cron in UTC with a single fixed
minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render).
Deleting the volume set (uninstall) takes a final snapshot whatever the schedule.

### SMTP / email (optional)

```yaml
smtp:
  enabled: false              # off = invitations and password-reset emails cannot be delivered
  host: smtp.example.com
  port: 587
  secure: false               # false = STARTTLS/plain (587); true = implicit TLS (465)
  from: no-reply@example.com  # From address
  ignoreTls: false            # true for a plaintext mail catcher
  rejectUnauthorized: false   # true to require a valid server certificate
  auth:
    secretName: ""            # optional dictionary secret with NC_SMTP_USERNAME + NC_SMTP_PASSWORD; empty = unauthenticated relay
```

### Access

```yaml
publicAccess:
  enabled: true               # HTTPS UI, API and shared views/forms on the auto *.cpln.app endpoint
internalAccess:
  type: same-gvc              # none | same-gvc | same-org | workload-list
  workloads: []               # used only with workload-list
```

### Redis

```yaml
redis:
  image: redis:8.10.0
  credentialsSecretName: my-nocodb-redis   # PREREQUISITE dictionary secret (key: password; letters/digits/-/_ only) — must exist BEFORE install
  resources:
    minCpu: 100m
    maxCpu: 400m
    minMemory: 256Mi
    maxMemory: 512Mi
  volumeset:
    capacity: 10              # GiB (minimum 10); AOF at /data
```

### Database

Enable exactly one of `postgres` (single instance, the default) and `postgresHA`.
Set `postgresHA.enabled: true` (and `postgres.enabled: false`) for near-zero-downtime upgrades and automatic failover.

```yaml
postgres:
  enabled: true
  image: postgres:19          # new installs; keep postgres:18 when upgrading a 1.x release (Upgrading from 1.x)
  config:
    credentialsSecretName: my-nocodb-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB (minimum 10)
  backup:
    enabled: false            # see Storage setup; provider: aws | gcp | minio

postgresHA:
  enabled: false              # 3 Patroni replicas + 3 etcd + an HAProxy leader endpoint
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters (bundles 14-18); tags 0.1-0.7 are refused
  config:
    credentialsSecretName: my-nocodb-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3                 # new clusters PostgreSQL 18; a 1.x cluster stays on 17
  volumeset:
    capacity: 10              # GiB per replica (minimum 10)
  backup:
    enabled: false            # see Storage setup; mode: logical | wal-g, provider: aws | gcp | minio
```

The database volumes are snapshotted daily at 03:00 UTC and each snapshot kept 7 days by default
(`postgresHA.volumeset.snapshots.schedule` / `postgres.volumeset.snapshots.schedule` and `retentionDuration`;
`""` turns the schedule off).

## Storage setup

Needed for `storage.type: s3` (required when `nocodb.replicas > 1`) and for database backups. The default install — local attachments, backups off — needs none of it.

### AWS S3 (keyless, preferred)

1. Create your bucket. Set `storage.s3.bucket` and `storage.s3.region`.
2. If you do not have a Cloud Account, follow [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `storage.s3.cloudAccountName`.
3. Create an AWS IAM policy with the following JSON (replace `YOUR_BUCKET_NAME` with the `storage.s3.bucket` value) and set `storage.s3.policyName` to its name:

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
                "s3:ListBucket"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

4. Leave `storage.s3.auth.secretName` empty — the workload identity authenticates through the cloud account with no static keys. (The chart rejects static keys unless an S3-compatible `endpoint` is set.)

### MinIO / S3-compatible (static keys)

1. Create the bucket on your server (for the in-catalog `minio` template in the same GVC: `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`).
2. Set `storage.s3.endpoint` to the S3 API address (with scheme and port) and `storage.s3.forcePathStyle: true`.
3. Create a static-key dictionary secret with the server's access/secret keys and set `storage.s3.auth.secretName` to its name:

```bash
cpln secret create-dictionary --name my-nocodb-s3-keys \
  --entry NC_S3_ACCESS_KEY=minioadmin --entry NC_S3_ACCESS_SECRET=minioadmin
```

### Database backups (AWS S3 and MinIO)

Scheduled backups are configured on whichever database path you enabled — `postgres.backup.*` (single instance) or `postgresHA.backup.*` (highly available). They are off by default.

**AWS S3** — create the bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account), and an IAM policy scoped to that bucket, then set `…backup.enabled: true`, `…backup.provider: aws`, and `…backup.aws.{bucket,region,cloudAccountName,policyName}`. The backup identity carries only this policy. On the single-instance path the backup job only writes and reads back what it uploaded, so it needs just `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::YOUR_BUCKET_NAME/PREFIX/*` (no delete; the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3) has the JSON). The HA path needs the multipart and version actions as well (replace `YOUR_BUCKET_NAME` with the `…backup.aws.bucket` value):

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

**MinIO / S3-compatible** — set `…backup.provider: minio` and `…backup.minio.{endpoint,bucket}`; no cloud account is involved because the keys authenticate directly. On both paths the keys are a prerequisite dictionary secret, named by `postgresHA.backup.minio.credentialsSecretName` or `postgres.backup.minio.credentialsSecretName`. On the single-instance path, use a MinIO user that can write and read under the prefix but not list or delete ([postgres README, MinIO](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#minio--s3-compatible)):

```bash
cpln secret create-dictionary --name my-nocodb-minio-credentials \
  --entry accessKey=YOUR_ACCESS_KEY \
  --entry secretKey=YOUR_SECRET_KEY
```

The HA path additionally chooses `postgresHA.backup.mode`: `logical` (scheduled `pg_dump`) or `wal-g` (continuous WAL archiving).

### Google Cloud Storage (database backups only)

1. Create the bucket and set `postgres.backup.gcp.bucket` (or `postgresHA.backup.gcp.bucket`).
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for GCP and set `…backup.gcp.cloudAccountName`.
3. Grant that account's service account the **Storage Admin** role (`roles/storage.admin`), so Control Plane can bind the workload identity to the bucket. The template binds the identity to exactly that bucket: Storage Object Creator and Storage Object Viewer on the single-instance path, `roles/storage.objectAdmin` on the HA path. GCP has no equivalent of the AWS `policyName` field, so this grant is the whole configuration.

### Backup retention

The backup job only uploads; it never deletes old backups. On the single-instance path with AWS S3 or MinIO, `postgres.backup.retention` can run a separate cleanup job with its own delete-only credential that removes old verified backups (see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention) in the postgres README). Otherwise, to keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

In `wal-g` mode (`postgresHA.backup.mode: wal-g`), a restore needs the newest full base backup plus the WAL files written after it, all under the same prefix and never rewritten. Older base backups and the WAL before them are not needed, so the same rule is safe as long as the window is longer than two base-backup intervals (`postgresHA.backup.walg.intervalSeconds`). If base backups stop while WAL archiving continues, the rule eventually expires the last base backup, so check that new `basebackups_005/` entries keep appearing.

The rules below use the default prefix `postgres/backups/`; change it if you changed `postgres.backup.<provider>.prefix` (or `postgresHA.backup.<provider>.prefix` in HA mode).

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

## Connecting

| Target | Address | Credentials |
|---|---|---|
| Public UI + API | the canonical endpoint — read `status.canonicalEndpoint` (below) | the `admin.secretName` credentials (`cpln secret reveal my-nocodb-admin -o yaml`); other users by invitation |
| Internal (same GVC) | `http://{release}-nocodb.{gvc}.cpln.local:8080` | account login |
| Health | `GET /api/v1/health` | none |
| Version | `GET /api/v1/version` | none |
| Database | `{release}-postgres.{gvc}.cpln.local:5432` or, in HA mode, `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432` | your database credentials secret — `cpln secret reveal SECRET_NAME -o yaml` |

The canonical `*.cpln.app` hostname appears under `status.canonicalEndpoint` (`cpln workload get {release}-nocodb --gvc {gvc} -o yaml`).

## Rotating the database password

PostgreSQL keeps the password it was initialized with, and a running workload keeps the values it started with, so a rotation takes three steps in order (single-instance; in HA mode follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) instead):

1. Change it in the database: `ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD';` (connected as that user, from inside the GVC; letters, digits, `-` and `_` only).
2. Update the secret: `cpln secret edit SECRET_NAME`.
3. Right away, redeploy NocoDB: `cpln workload force-redeployment RELEASE_NAME-nocodb --gvc GVC_NAME`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.

Connections the app already has open keep working after `ALTER ROLE`; new ones fail until its redeploy finishes, so redeploy right away and rotate in a quiet window.

## Rotating the database password in HA mode

The HA database (`postgresHA`) needs its own order. The replication role `repl` shares the password, and a member that restarts with the old password can be promoted to leader, which splits the cluster. Move the leader to member `-0` first, so it restarts last, after every other member already has the new password. `pgx` runs a command in one member, and `pctl` runs `patronictl` there, which reads the REST API credentials from the member's own configuration (`LOCATION` is your GVC's location, `DB_USERNAME` the secret's `username`):

```bash
pgx() { cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --location LOCATION \
  --container patroni-postgres --replica "RELEASE_NAME-postgres-ha-$1" -- "${@:2}"; }
pctl() { pgx "$1" patronictl -c /tmp/patroni_config.yml "${@:2}"; }
# 1. Find the Leader; the other two must be "streaming" on the same TL (timeline)
pctl 0 list
# 2. If the leader is not RELEASE_NAME-postgres-ha-0, move it there (N = current leader), then repeat step 1
pctl 0 switchover --leader RELEASE_NAME-postgres-ha-N --candidate RELEASE_NAME-postgres-ha-0 --force
# 3-5. Back to back: change BOTH roles on -0, put the same password in the secret, restart the members
pgx 0 psql -h 127.0.0.1 -d postgres -c "ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD'; ALTER ROLE repl PASSWORD 'NEW_PASSWORD';"
cpln secret edit SECRET_NAME
cpln workload force-redeployment RELEASE_NAME-postgres-ha --gvc GVC_NAME
# 6. After ~5-7 minutes, confirm one leader and two "streaming" replicas on one timeline (repeat step 1)
# 7. Optional: remove the install-time password Patroni keeps in its cluster config
pctl 0 edit-config --force -s postgresql.authentication=null
```

Then force-redeploy `RELEASE_NAME-nocodb`, which keeps the old password until it restarts. The database itself drops connections briefly at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes, so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Rotating the Redis password

Redis keeps no password on disk: it takes the password from the secret each time it starts, and NocoDB does the same. So rotation is the secret and then both restarts:

1. Update the secret: `cpln secret edit SECRET_NAME` (letters, digits, `-` and `_` only), and check the new value with `cpln secret reveal SECRET_NAME -o yaml`.
2. Redeploy Redis and NocoDB together: `cpln workload force-redeployment RELEASE_NAME-nocodb-redis --gvc GVC_NAME` and `cpln workload force-redeployment RELEASE_NAME-nocodb --gvc GVC_NAME`. Neither picks up the change without its redeploy.

Expect a short interruption: until both have restarted, one side holds the old password and NocoDB cannot reach Redis.

## Upgrading from 4.1.0

4.2.0 moves NocoDB from 2026.07.0 to 2026.12.0, which fixes the security advisories NocoDB published since 2026.07.0 (91, two of them critical: a formula SQL injection that reached code execution, and access to another base's database). Keep the same values file and secrets.

- **Back up before you upgrade.** NocoDB migrates its metadata on first start (it also re-hashes stored API tokens); treat the upgrade as one-way. See [Database backups](#database-backups-aws-s3-and-minio).
- **During a rolling upgrade (`nocodb.replicas: 2` or more), API calls with a token can fail briefly** on the replica still running 2026.07.0 once the new one has migrated the tokens. They succeed again when the rollout finishes.
- **The SSRF guard covers more requests.** Besides webhooks (`nocodb.allowLocalWebhooks`), NocoDB now refuses private-network addresses for URL attachment uploads and for AI and integration hosts. A request to a workload in your GVC that worked before is refused with a message naming the setting NocoDB expects.
- **Community Edition now refuses the paid field types in the API too** (UUID, AutoNumber, Color, unique constraints), as the UI already did, and caps "search all fields" at 10,000 records.
- Dates and times in API responses now carry milliseconds.

## Upgrading from 3.x

4.0.0 moves the bundled databases to `postgres-highly-available` 4.0.0 and `postgres` 4.2.0. NocoDB itself, its values and its data are unchanged.

**HA mode (`postgresHA.enabled: true`)** upgrades in place: same data, credentials and endpoint, and the members restart one after another, so writes pause briefly while the leader changes. The members and etcd then accept connections only from this release's own database workloads, so anything else that connected to a member (`replica-N.RELEASE_NAME-postgres-ha…:5432`) or to etcd directly stops working: point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you upgrade. NocoDB already connects through that endpoint. Changes through Patroni's REST API on port 8008 now need user `patroni` and the database `password`: use `patronictl`, as in [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A firewall change takes from about 30 seconds to 10 minutes to apply everywhere.

**Single-instance mode (the default)** with backups on: backups keep working with the credential you have. The backup job no longer needs delete or list, so you can tighten it: on AWS, replace the policy named in `postgres.backup.aws.policyName` with the write-and-read policy in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3); on MinIO, put a write-and-read user's keys in a NEW secret and set `postgres.backup.minio.credentialsSecretName` to it; on GCS nothing (the chart now grants Storage Object Creator and Viewer instead of Storage Object Admin). If your values set `postgres.backup.image`, use `postgres-backup:19.2.0` or later, which verifies each upload.

## Upgrading from 2.x

3.0.0 requires a super-admin secret: a 2.x release with `admin.secretName: ""` let the first person to open the signup page become super admin, and the chart now refuses to render without one (`admin.secretName is required from 3.0.0`). A release that already set `admin.secretName` keeps it and needs no change.

1. Create the secret with the email of your **current** super admin (the User Management page, `account/users` in the app URL, lists it with a Super Admin badge). A different email renames that account to it, and if the new email belongs to another account, that account's base access moves to the super admin and the account is deleted. The password in the secret replaces the current one:

   ```bash
   cpln secret create-dictionary --name my-nocodb-admin \
     --entry NC_ADMIN_EMAIL=CURRENT_SUPER_ADMIN_EMAIL \
     --entry NC_ADMIN_PASSWORD="$(openssl rand -hex 16)"
   ```

   **If the current super admin is not yours** (on 2.x a stranger could have claimed it), put your own email in `NC_ADMIN_EMAIL` instead. NocoDB renames that super admin to your email and sets the secret's password on it, so whoever claimed it can no longer sign in. Afterwards, check the User Management page (`account/users` in the app URL) for accounts you do not recognize.

2. Upgrade with `admin.secretName` set to it (`--set admin.secretName=my-nocodb-admin`, or in your values file). If the secret does not exist yet, the running 2.x replica keeps serving while the new version waits for it; create the secret and the rollout continues.
3. Sign in with the secret's password (`cpln secret reveal my-nocodb-admin -o yaml`). Existing users, bases and invitations are unchanged.

What else changes: the NocoDB workload now gets access to one more secret, and the new replica can wait for that grant to take effect: if `cpln workload get-deployments RELEASE_NAME-nocodb --gvc GVC_NAME` is not ready after 5 minutes, run `cpln workload force-redeployment RELEASE_NAME-nocodb --gvc GVC_NAME`.

In highly available mode (`postgresHA.enabled: true`), the upgrade also turns on daily snapshots of the highly available database's etcd volumes, kept 7 days; its database volumes already snapshot daily. Set `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.

## Upgrading from 1.x

**Highly available database (`postgresHA.enabled: true`)** moves to the `postgres-highly-available` 3.0.0 template (4.0.0 from this version; also read [Upgrading from 3.x](#upgrading-from-3x)). New clusters run PostgreSQL 18; an existing cluster keeps PostgreSQL 17 in place, because the new image (`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so writes pause briefly while the leader changes. NocoDB reconnects by itself.
- If your values set `postgresHA.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster running); tags `0.1` to `0.7` are refused at render.
- The default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and 18 clusters, and the backup job gets 512Mi of memory.
- The backup identity no longer carries `aws::ReadOnlyAccess`. With AWS backups, **update your IAM policy to the action list in [Database backups](#database-backups-aws-s3-and-minio) before upgrading.**

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new NocoDB release (same prerequisite secrets) in place of the second database release, the old release's `-nocodb` workload stopped during the copy, and the attachments copied as in step 2 below.

**Single-instance database (`postgres.enabled: true`, the default):** new installs run PostgreSQL 19. A 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran), and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, NocoDB cannot reach its database, and the logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18:** run the upgrade with the image pinned, and keep `postgres.image: postgres:18` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). The Console upgrade wizard keeps the installed image for you.

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set postgres.image=postgres:18
```

**Move to PostgreSQL 19 in place (recommended):** the chart converts the existing data with `pg_upgrade`
(the [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image), keeping the same release, endpoint
and credentials. The database is down while its data is converted, and the app reconnects when it is back.

1. Take a backup first, or a snapshot of the `RELEASE_NAME-pg-vs` volume set.
2. Upgrade with the in-place upgrade on, and remove any `postgres.image: postgres:18` pin from your values file:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=true
   ```

3. Wait until the logs show the conversion finished:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "Upgrade to PostgreSQL"' --since 30m
   ```

4. Upgrade again with it off. The database restarts once more, on the `postgres:19` image:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=false
   ```

If the logs repeat `[pg-upgrade] HOLDING` instead, the conversion stopped before it finished and the original
PostgreSQL 18 files are in `PGDATA/old`: follow "If the upgrade is interrupted" under
[Upgrading from 3.x](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.3.0/README.md#upgrading-from-3x) in the postgres README, with `postgres.majorUpgrade.enabled=false` and
`postgres.image=postgres:18` in place of the keys shown there.

**Or move to PostgreSQL 19 side by side** (NocoDB gets a new endpoint; writes pause during the copy):

1. Install this version as a NEW release in the same GVC with the **same** `secrets.name` (its `NC_CONNECTION_ENCRYPT_KEY` decrypts the stored external data-source credentials, and the same `NC_AUTH_JWT_SECRET` keeps users signed in), the same `postgres.config.credentialsSecretName` and the same `storage` settings. NocoDB initializes an empty database in it; do not create anything there.
2. With local attachment storage (`storage.type: local`), copy the attachments through your machine while the old NocoDB is still running (do this in a quiet window: a file uploaded after this step is not copied). With S3 storage, skip this step; both releases read the same bucket.

   The files travel in 8 MB pieces, each checked against its checksum, because `cpln workload exec` can cut off long output without reporting an error. The old container needs free space in `/tmp` for one compressed copy of the files.

   ```bash
   OLD=OLD_RELEASE-nocodb NEW=NEW_RELEASE-nocodb GVC=GVC_NAME C=nocodb
   # pack the files in the old container, split them, and list each piece's checksum
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c \
     'cd /usr/app/data && tar czf /tmp/copy.tgz --exclude="./.*" . && cd /tmp && split -b 8m copy.tgz copypart. && rm copy.tgz && md5sum copypart.*; sleep 3' > copyparts.md5
   # fetch each piece until its checksum matches (the trailing sleep lets all output arrive)
   mkdir -p ./copyparts
   while read -r sum name; do
     until [ -f "./copyparts/$name" ] && [ "$(openssl md5 < "./copyparts/$name" | awk '{print $NF}')" = "$sum" ]; do
       cpln workload exec $OLD --gvc $GVC --container $C -- sh -c "base64 /tmp/$name; sleep 5" </dev/null | base64 -d > "./copyparts/$name"
     done
   done < copyparts.md5
   # upload the pieces, then unpack them only if every piece arrived intact
   for f in ./copyparts/copypart.* ./copyparts.md5; do cpln cp "$f" "$NEW:/tmp/$(basename "$f")" --gvc $GVC --container $C; done
   cpln workload exec $NEW --gvc $GVC --container $C -- sh -c \
     'cd /tmp && md5sum -c copyparts.md5 && cat copypart.* | tar xzf - -C /usr/app/data && rm -f /tmp/copypart.* /tmp/copyparts.md5; sleep 3'
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c 'rm -f /tmp/copypart.* /tmp/copyparts.md5'
   ```

   If `md5sum -c` reports a piece as `FAILED`, nothing was unpacked: delete that piece from `./copyparts`, then run the fetch loop and the last three commands again.

3. Stop both NocoDB workloads, so nothing writes to either database (the databases keep running): `cpln workload stop OLD_RELEASE-nocodb --gvc GVC_NAME` and `cpln workload stop NEW_RELEASE-nocodb --gvc GVC_NAME`.
4. Replace the new release's empty database with a copy of the old one, from inside the new PostgreSQL container. The PostgreSQL 19 `pg_dump` reads the old server; every base is a schema in this one database, so the copy carries them all:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'export PGPASSWORD="$POSTGRES_PASSWORD"
      psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DROP DATABASE \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\"" &&
      pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" |
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

5. Clear the new release's Redis, which still caches the empty install's metadata, then start NocoDB:

   ```bash
   cpln workload exec NEW_RELEASE-nocodb-redis --gvc GVC_NAME --container redis -- \
     sh -c 'redis-cli -a "$REDIS_PASSWORD" --no-auth-warning FLUSHALL'
   cpln workload start NEW_RELEASE-nocodb --gvc GVC_NAME
   ```

6. Sign in with your existing account and check your bases, records and attachments. Point `nocodb.siteUrl` or your custom domain at the new release (invite and reset links use it), then uninstall the old release (this deletes its volumes).

## Upgrading from 1.4.0 or earlier (HA mode)

1.4.1 runs the highly available database (`postgresHA`) on `controlplanecorporation/patroni-postgres:0.8`, which carries pgvector 0.8.7 (CVE-2026-103484); earlier versions ran `0.7`. The fix takes effect when the upgrade restarts the Patroni members, and existing data needs nothing. Nothing limits that rollout, so expect a brief interruption of writes while the leader changes. NocoDB itself restarts as on any upgrade, and its bundled Redis restarts with it; with a single NocoDB replica (the default) that is the longer interruption, because the old replica stops before the new one serves. Upgrade in a quiet window. NocoDB does not use the `vector` extension; if you created it yourself in a database, `\dx` keeps reporting the old version until you run `ALTER EXTENSION vector UPDATE;` there. If you set `postgresHA.image` in your values, set it to the `0.9` tag: tags `0.1` to `0.7` are refused at render. 1.4.1 left single-instance installs (`postgres`) unchanged; for 2.0.0 see [Upgrading from 1.x](#upgrading-from-1x).

## Upgrading from 1.3.x

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the database templates require on their own. `redis.auth.password` was removed the same way: the Redis password is now a prerequisite secret named by `redis.credentialsSecretName`. Carrying either old key forward fails the render.

1.3.x created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or NocoDB loses its database connection:

```bash
cpln secret reveal my-nocodb-db-credentials -o yaml   # default name: use your credentialsSecretName if you changed it
cpln secret create-dictionary --name RELEASE_NAME-nocodb-db \
  --entry username='YOUR_CURRENT_USERNAME' --entry password='YOUR_CURRENT_PASSWORD' --entry database='YOUR_CURRENT_DATABASE'
```

1.3.x also kept the Redis password in a secret it created, `RELEASE_NAME-nocodb-creds` (key `redisPassword`), which this upgrade deletes too. Create the Redis secret under a different name, holding the **current** Redis password:

```bash
cpln secret reveal RELEASE_NAME-nocodb-creds -o yaml   # redisPassword is the CURRENT Redis password
cpln secret create-dictionary --name RELEASE_NAME-nocodb-redis \
  --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Then upgrade with `postgres.config.credentialsSecretName` (single-instance mode) or `postgresHA.config.credentialsSecretName` (HA mode) set to the database secret's name, `redis.credentialsSecretName` set to the Redis secret's name, and `postgres.credentials` and `redis.auth` removed. Your current values are also in `postgres.credentials` and `redis.auth.password` of the 1.3.x release.

The upgrade restarts the bundled PostgreSQL and Redis too (they now read the new secrets), so NocoDB can briefly lose its database and Redis; it recovers by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.1.x (HA mode)

`postgresHA.postgres.username/password/database` were removed in 1.2.0 (postgres-highly-available 2.5.0). Put those three values **unchanged** into the database credentials secret under [Prerequisites](#prerequisites), set `postgresHA.config.credentialsSecretName` to its name, and delete the `postgresHA.postgres` block. `postgresHA.backup.minio.accessKey`/`secretKey` moved to a prerequisite secret named by `postgresHA.backup.minio.credentialsSecretName` (see Storage setup).

## Upgrading from 1.0.x

`postgres.config.username/password/database` were removed. Put the values your single-instance database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. `postgres.backup.minio.accessKey`/`secretKey` were removed the same way (see Storage setup).

## Important Notes

- **In HA mode, connect only through `RELEASE_NAME-postgres-ha-proxy`** — the members and etcd refuse every workload outside the release, and Patroni REST changes need user `patroni` and the database password.
- **Upgrading from 2.0.0 or earlier turns on daily snapshots of the database and local attachment volumes.** Earlier versions never scheduled any. Set `storage.local.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgres.volumeset.snapshots.schedule: ""` to keep them off.
- **2.0.0 moves new databases to PostgreSQL 19 (single-instance, the default) and 18 (HA).** A single-instance release from 1.x keeps PostgreSQL 18 only with `postgres.image: postgres:18` in its values; without it the database refuses to start and leaves the data untouched. An existing HA cluster keeps PostgreSQL 17 with no action. See [Upgrading from 1.x](#upgrading-from-1x).
- **All four prerequisite secrets must exist before install** — a missing `secrets.name`, super-admin, database credentials or Redis secret wedges the deployment with zero log lines; see Prerequisites for the diagnostic. The `secrets.name` keys are write-once: rotating `NC_AUTH_JWT_SECRET` logs out every user, and changing `NC_CONNECTION_ENCRYPT_KEY` makes stored external-data-source credentials undecryptable.
- **The super-admin secret applies at every start** — a password changed in the UI reverts at the next restart, and a different `NC_ADMIN_EMAIL` renames the existing super admin. Change the password in the secret, then force a redeployment. See [Super admin](#super-admin).
- **Signup stays open until you turn on invite-only** (user menu → Admin Panel → Settings → **Allow signup only using invite url**). Self-signups get a viewer account with no workspace access, never super admin.
- **`nocodb.replicas > 1` requires `storage.type: s3`** — local attachments live on per-replica volumes and would 404 across replicas; the chart refuses to render otherwise.
- **The first `helm upgrade` after an install briefly restarts the bundled Redis**, even when nothing about Redis changed; NocoDB exits rather than reconnecting and is restarted. At `replicas: 1` that is a short outage on a routine config change (the endpoint returns `503 no healthy upstream` until NocoDB is back); `replicas: 2` keeps serving through it. Later upgrades of the same release do not restart Redis.
- **Run two replicas for availability** — at `replicas: 2` a rolling upgrade keeps serving every request. A replica that dies abruptly is removed from traffic only at the next readiness check, so requests routed to it in that window get HTTP 503 until it is.
- **Live updates arrive over HTTP long-poll, not websockets** — `POST /jobs/listen` backed by Redis pub-sub is the real path (socket.io at this version carries telemetry only), so debug a stalled live update at Redis and that endpoint.
- **Background jobs run inside the web process** — Community Edition ships only an in-process queue, so a long import, export or base duplication dies with the replica running it and must be re-run. Multi-replica buys request availability and rolling upgrades, not job durability.
- **`nocodb.siteUrl` must match the URL browsers use** — it drives invite/reset links and the auth cookie secure flag; leave it empty unless a custom domain is in play.
- **With SMTP off, invitations and password resets cannot be delivered** — configure `smtp.*` before inviting collaborators.
- **Upgrading from 4.1.0 migrates the metadata database one way** — back up first; see [Upgrading from 4.1.0](#upgrading-from-410).
- **Webhooks to same-GVC targets are blocked by default** — NocoDB's SSRF guard refuses private-network addresses, so a webhook aimed at another workload in your GVC (e.g. an internal n8n at `<workload>.<gvc>.cpln.local`) is rejected with a message to set `NC_ALLOW_LOCAL_HOOKS=true`. Set `nocodb.allowLocalWebhooks: true` to allow it. Leave it off if webhooks only ever call the public internet.
- **Rotating the Redis password needs a forced redeployment of both Redis and NocoDB** — see [Rotating the Redis password](#rotating-the-redis-password).
- **Rotating the database password needs `ALTER ROLE` plus a forced redeployment of NocoDB** (not the database) — see [Rotating the database password](#rotating-the-database-password).
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.
- **Uninstalling deletes all data** — `helm uninstall` removes the database and storage volumesets with the release, so bases and local attachments are gone. Back up first if you need them.
- **SSO/SAML/OIDC, audit logs and row-level security are Enterprise features** — they are in the same image but need a purchased licence key that this template never sets.

## Model Context Protocol (MCP)

NocoDB exposes an **MCP server** (an endpoint AI agents connect to), created **per base in the UI** — there is no instance-level env flag, so it cannot be pre-enabled by this template. To connect a client:

1. In NocoDB, open a base → **Settings → Model Context Protocol → New MCP Endpoint**, which gives you an endpoint URL and an `xc-mcp-token`.
2. Register it with your MCP client, e.g. Claude Code:

   ```bash
   claude mcp add --transport http nocodb <endpoint-url> --header "xc-mcp-token: <token>"
   ```

The token authenticates every call (requests without it get `401`). Account-level MCP and OAuth are Enterprise-gated and not available on this edition.

## Links

- [NocoDB documentation](https://nocodb.com/docs/product-docs)
- [Self-hosting guide](https://nocodb.com/docs/self-hosting)
- [Environment variables](https://nocodb.com/docs/self-hosting/environment-variables)
- [NocoDB on GitHub](https://github.com/nocodb/nocodb)
- [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account)
