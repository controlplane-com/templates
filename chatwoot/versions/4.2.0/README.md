# Chatwoot

> **Upgrading from 3.x:** the highly available database's members and etcd stop accepting connections from outside
> the release, and Patroni's REST API needs a password for changes — see [Upgrading from 3.x](#upgrading-from-3x).
>
> **Upgrading from 2.x:** 3.0.0 creates the first super admin from a new prerequisite secret instead of offering the
> public onboarding page. Create that secret before you upgrade — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** the default HA database upgrades in place and keeps PostgreSQL 17; a single-instance
> database needs `postgres.image: pgvector/pgvector:0.8.7-pg18` in your values — see [Upgrading from 1.x](#upgrading-from-1x).
> From 1.2.x, also create the database and Redis secrets first — see [Upgrading from 1.2.x](#upgrading-from-12x).

Chatwoot is an open-source customer engagement platform — a live-chat widget, shared email inbox, and omni-channel agent desk. This template deploys the **Community Edition** (MIT core) as a Rails web tier plus a Sidekiq worker, backed by a highly available pgvector-capable PostgreSQL and a bundled Redis, with local or object-storage attachments.

## Architecture

- **Chatwoot web** — a `stateful` HTTP workload (`{release}-chatwoot`, port 3000) serving the dashboard, API, chat widget, and ActionCable WebSockets; scale with `chatwoot.replicas` (requires object storage).
- **Chatwoot worker** — a `standard` workload (`{release}-chatwoot-worker`) running Sidekiq; it also runs the database migrations and creates the first super admin from the admin secret before the web tier serves, so it stays at one replica.
- **PostgreSQL** — highly available by default (`postgres-highly-available` subchart: 3 Patroni replicas, PostgreSQL 18 for new clusters, 3 etcd replicas, an HAProxy leader endpoint Chatwoot connects through; the members and etcd accept connections only from the release's own database workloads). Its image ships **pgvector**, which Chatwoot's schema requires. A single-instance `postgres` alternative (PostgreSQL 19 with pgvector) is available for dev; a boot guard refuses to start its server on a data directory of another PostgreSQL major and leaves it untouched.
- **Redis** — a single-node `stateful` workload (`{release}-chatwoot-redis`, port 6379) with AOF persistence and password auth; Sidekiq queues, ActionCable pub/sub and cache.
- **Attachment volumeset** — local attachment storage at `/app/storage`; rendered only when `storage.type: local`.
- **Redis volumeset** — AOF persistence at `/data`.
- **Start-script secrets** — the Chatwoot image declares no entrypoint, so the web and worker containers each mount their own start script.
- **Redis password secret** (dictionary) — *not created by this template*; you create it before install. Redis requires the password and Chatwoot puts it in `REDIS_URL`.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. The bundled PostgreSQL initializes from it and Chatwoot connects with it, in either database mode.
- **Identities + policies** — one for the web tier and Redis, one for the worker, each granted `reveal` on exactly the secrets its workloads reference; only the worker's can reveal the admin secret. Both carry the AWS cloud-account link in keyless S3 mode.

## Prerequisites

**Four dictionary secrets must exist BEFORE you install.** They hold credentials, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

- **Database credentials** — the bundled PostgreSQL initializes with these and Chatwoot connects with them:

  ```bash
  cpln secret create-dictionary --name my-chatwoot-db-credentials \
    --entry username=chatwoot \
    --entry password="$(openssl rand -hex 24)" \
    --entry database=chatwoot
  ```

  Set its name in the key of the database mode you use: `postgresHA.config.credentialsSecretName` (HA, the default) or `postgres.config.credentialsSecretName` (single-instance). Secret names are org-wide, so give each chatwoot release its own secret. PostgreSQL reads the secret only when its data is first initialized — see [Rotating the database password](#rotating-the-database-password).

- **Redis password** — one key, `password`; the bundled Redis requires it and Chatwoot connects with it:

  ```bash
  cpln secret create-dictionary --name my-chatwoot-redis \
    --entry password="$(openssl rand -hex 24)"
  ```

  Set its name in `redis.credentialsSecretName`. The password is part of Chatwoot's Redis URL, so use letters, digits, `-` and `_` only. See [Rotating the Redis password](#rotating-the-redis-password).

- **Root-of-trust keys — create it BEFORE installing.** The workloads reference it by name (`secrets.name`, default `my-chatwoot-secrets`) and the deployment wedges on a missing secret. All four keys are **write-once**: rotating `SECRET_KEY_BASE` logs out every user, and rotating an `ACTIVE_RECORD_ENCRYPTION_*` key makes stored two-factor secrets undecryptable.

  ```bash
  cpln secret create-dictionary --name my-chatwoot-secrets \
    --entry SECRET_KEY_BASE="$(openssl rand -hex 64)" \
    --entry ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY="$(openssl rand -hex 16)" \
    --entry ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY="$(openssl rand -hex 16)" \
    --entry ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT="$(openssl rand -hex 16)"
  ```

- **First super admin** — keys `email` and `password`. On a fresh install the worker creates this super admin and its account before the web tier serves, so the public onboarding page (`/installation/onboarding`) is never offered and nobody else can claim the installation. The password needs 6 or more characters with an upper-case letter, a lower-case letter, a digit and a symbol:

  ```bash
  cpln secret create-dictionary --name my-chatwoot-admin \
    --entry email=admin@example.com \
    --entry password="Cw-$(openssl rand -hex 16)-A1"
  cpln secret reveal my-chatwoot-admin -o yaml   # your sign-in password
  ```

  Set its name in `admin.secretName`. It is read only while Chatwoot has no users: change the password later in the dashboard (Profile settings); changing the secret changes nothing. Keep the secret, because the worker references it on every start.

- **(Only for `storage.type: s3`)** an AWS S3 bucket, a Control Plane cloud account, and a bucket-scoped IAM policy — keyless; static keys are not accepted for AWS. See Storage setup.
- **(Only for `storage.type: s3-compatible`)** a bucket on a MinIO / SeaweedFS / Spaces server plus a dictionary secret holding its static keys. See Storage setup.
- **(Only for database backups)** a bucket on AWS S3, Google Cloud Storage, or a MinIO endpoint, plus the matching cloud account. See Storage setup. For `provider: minio` (either database mode) the endpoint's keys are a prerequisite dictionary secret — see Storage setup.
- **(Optional, only for authenticated SMTP)** a dictionary secret with `SMTP_USERNAME` + `SMTP_PASSWORD`, referenced via `smtp.auth.secretName`.

  ```bash
  cpln secret create-dictionary --name my-chatwoot-smtp \
    --entry SMTP_USERNAME=apikey --entry SMTP_PASSWORD=...
  ```

**If any of these secrets does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the containers never start, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-chatwoot --gvc GVC_NAME -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret, then force-redeploy the workload that waits for it with `cpln workload force-redeployment`. For the admin secret that is the worker: `cpln workload force-redeployment RELEASE_NAME-chatwoot-worker --gvc GVC_NAME`; the web tier serves once the worker has created the super admin.

## Configuration

### Chatwoot web

```yaml
chatwoot:
  image: chatwoot/chatwoot:v4.21.0-ce   # Community Edition (MIT core); pin a released tag
  replicas: 1                 # >1 requires object storage — local attachments are per-replica
  frontendUrl: ""             # empty = derive from the canonical *.cpln.app endpoint; set (with https://) for a custom domain
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi
```

### Sidekiq worker

```yaml
worker:
  concurrency: 10             # SIDEKIQ_CONCURRENCY; also this process's Postgres pool size
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi
```

### Prerequisite secret

```yaml
secrets:
  name: my-chatwoot-secrets   # dictionary secret with the four root-of-trust keys — MUST exist before install
```

### First super admin

```yaml
admin:
  secretName: my-chatwoot-admin   # dictionary secret with email + password — MUST exist before install
  name: Administrator         # the super admin's display name
  accountName: My Company     # the first account's name (rename it later in the dashboard)
```

If the password breaks Chatwoot's rules, the worker stops and its logs say `admin seed FAILED` with the reason (never the password). Change `password` with `cpln secret edit SECRET_NAME` (it opens the secret as YAML in your editor), then run `cpln workload force-redeployment RELEASE_NAME-chatwoot-worker --gvc GVC_NAME`. The web tier stays down until the super admin exists.

### Attachment storage

```yaml
storage:
  type: local                 # local | s3 | s3-compatible (object storage required for replicas > 1)
  local:
    volumeset:
      capacity: 10            # GiB (minimum 10); mounted at /app/storage
      snapshots:
        schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
        retentionDuration: 7d    # how long each snapshot is kept
  s3:                         # AWS S3 — keyless only
    bucket: my-chatwoot-bucket
    region: us-east-1
    cloudAccountName: my-s3-cloud-account     # Control Plane cloud account
    policyName: my-chatwoot-s3-policy         # your bucket-scoped IAM policy (JSON below)
  s3Compatible:               # MinIO / SeaweedFS / Spaces — static keys
    bucket: my-chatwoot-bucket
    region: us-east-1         # any value; most S3-compatible servers ignore it
    endpoint: http://my-minio-workload:9000   # S3 API address, with scheme and port
    forcePathStyle: true      # true for most S3-compatible servers
    auth:
      secretName: my-chatwoot-s3-keys         # dictionary secret with STORAGE_ACCESS_KEY_ID + STORAGE_SECRET_ACCESS_KEY
```

The local attachment volume is snapshotted on the schedule above (a 5-field cron in UTC with a single fixed
minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render).
Deleting the volume set (uninstall) takes a final snapshot whatever the schedule.

### SMTP / outbound email (optional)

```yaml
smtp:
  enabled: false              # off = agent invites, password resets and email replies FAIL
  address: smtp.example.com   # SMTP_ADDRESS (note: not SMTP_HOST)
  port: 587
  domain: ""                  # HELO domain; empty = omitted
  authentication: login       # plain | login | cram_md5; empty = unauthenticated relay
  enableStarttlsAuto: true    # false for a plaintext mail catcher
  fromEmail: Chatwoot <no-reply@example.com>
  auth:
    secretName: ""            # optional dictionary secret with SMTP_USERNAME + SMTP_PASSWORD; empty = no auth
```

### Access

```yaml
publicAccess:
  enabled: true               # HTTPS UI, API, widget and WebSockets on the auto *.cpln.app endpoint
internalAccess:
  type: same-gvc              # none | same-gvc | same-org | workload-list
  workloads: []               # used only with workload-list
```

### Database

Enable exactly one of `postgresHA` (default) and `postgres`.

```yaml
postgresHA:
  enabled: true
  image: controlplanecorporation/patroni-postgres:0.9   # PostgreSQL 18 for new clusters (bundles 14-18), pgvector 0.8.7; tags 0.1-0.7 are refused
  config:
    credentialsSecretName: my-chatwoot-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3
  volumeset:
    capacity: 10              # GiB per replica (minimum 10)
  backup:
    enabled: false            # see Storage setup
    mode: logical             # logical | wal-g
    provider: aws             # aws | gcp | minio

postgres:                     # single-instance alternative (dev/lightweight)
  enabled: false
  image: pgvector/pgvector:0.8.7-pg19   # MUST carry pgvector (stock postgres does not); a 1.x release keeps pgvector/pgvector:0.8.7-pg18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-chatwoot-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB (minimum 10)
  backup:
    enabled: false            # see Storage setup
    provider: aws             # aws | gcp | minio
```

The database volumes are snapshotted daily at 03:00 UTC and each snapshot kept 7 days by default
(`postgresHA.volumeset.snapshots.schedule` / `postgres.volumeset.snapshots.schedule` and `retentionDuration`;
`""` turns the schedule off).

### Redis

```yaml
redis:
  image: redis:8
  credentialsSecretName: my-chatwoot-redis   # PREREQUISITE dictionary secret (key: password; letters, digits, - and _) — must exist BEFORE install
  resources:
    minCpu: 100m
    maxCpu: 400m
    minMemory: 256Mi
    maxMemory: 512Mi
  volumeset:
    capacity: 10              # GiB (minimum 10); AOF at /data
```

## Storage setup

The default install (`storage.type: local`, backups off) needs none of this.

### AWS S3 attachments (keyless)

1. Create your bucket. Set `storage.s3.bucket` and `storage.s3.region`.
2. If you do not have a Cloud Account, follow [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `storage.s3.cloudAccountName`.
3. Create an AWS IAM policy with the following JSON (replace `YOUR_BUCKET_NAME` with your bucket) and set `storage.s3.policyName` to its name:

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

4. Set `storage.type: s3`. No access keys are needed — the workload identity authenticates through the cloud account.

### MinIO / S3-compatible attachments (static keys)

1. Create the bucket on your server (for the in-catalog `minio` template in the same GVC: `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`).
2. Set `storage.type: s3-compatible`, `storage.s3Compatible.endpoint` to the S3 API address (with scheme and port), and keep `forcePathStyle: true`.
3. Create the static-key dictionary secret and set `storage.s3Compatible.auth.secretName` to its name:

```bash
cpln secret create-dictionary --name my-chatwoot-s3-keys \
  --entry STORAGE_ACCESS_KEY_ID=... --entry STORAGE_SECRET_ACCESS_KEY=...
```

### Database backups

Set `postgresHA.backup.enabled: true` (or `postgres.backup.enabled: true` in single-instance mode) and pick a provider (the same `aws`/`gcp`/`minio` sub-keys exist under both blocks):

- **AWS** — create the bucket, create a [cloud account](https://docs.controlplane.com/guides/create-cloud-account), and create an IAM policy with the JSON below (replace `YOUR_BACKUP_BUCKET`). Set `backup.provider: aws` plus `backup.aws.bucket`, `region`, `cloudAccountName`, and `policyName`. The backup identity carries only this policy, so it needs every action listed (in single-instance mode the backup job uses only `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload`, and the policy can be narrowed to those, as in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3)):

  ```json
  {
    "Version": "2012-10-17",
    "Statement": [{
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:GetObjectVersion",
                 "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:AbortMultipartUpload",
                 "s3:ListBucketMultipartUploads", "s3:ListMultipartUploadParts"],
      "Resource": ["arn:aws:s3:::YOUR_BACKUP_BUCKET", "arn:aws:s3:::YOUR_BACKUP_BUCKET/*"]
    }]
  }
  ```

- **GCP** — create the bucket, create a [cloud account](https://docs.controlplane.com/guides/create-cloud-account), and grant its service account the **Storage Admin** role (`roles/storage.admin`), so Control Plane can bind the workload identity to the bucket. The template binds the identity to `roles/storage.objectAdmin` on exactly that bucket in HA mode, and to `roles/storage.objectCreator` plus `roles/storage.objectViewer` (no delete) in single-instance mode. Set `backup.provider: gcp` plus `backup.gcp.bucket` and `cloudAccountName`.
- **MinIO / S3-compatible** — create the bucket on your server. Set `backup.provider: minio` plus `backup.minio.endpoint` (scheme + port) and `bucket`. On both paths the keys are a prerequisite dictionary secret, named by `postgresHA.backup.minio.credentialsSecretName` or `postgres.backup.minio.credentialsSecretName`. The same secret serves either:

  ```bash
  cpln secret create-dictionary --name my-chatwoot-minio-credentials \
    --entry accessKey=YOUR_ACCESS_KEY \
    --entry secretKey=YOUR_SECRET_KEY
  ```

### Backup retention

The backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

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
| Public UI / widget | the canonical endpoint — read `status.canonicalEndpoint` (below) | the super admin's `email` and `password` from the admin secret (`cpln secret reveal SECRET_NAME -o yaml`) |
| Internal (same GVC) | `http://{release}-chatwoot.{gvc}.cpln.local:3000` | account login |
| Health | `GET /api` (readiness — checks Postgres + Redis), `GET /health` (liveness) | none |
| Database | `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432` (HA) or `{release}-postgres.{gvc}.cpln.local:5432` | your database credentials secret (`postgresHA.config.credentialsSecretName` or `postgres.config.credentialsSecretName`) — `cpln secret reveal SECRET_NAME -o yaml` |

The canonical `*.cpln.app` hostname appears under `status.canonicalEndpoint` (`cpln workload get {release}-chatwoot --gvc {gvc} -o yaml`).

## Rotating the database password

PostgreSQL keeps the password it was initialized with, and a running workload keeps the values it started with, so a rotation takes three steps in order (single-instance; in HA mode follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) instead):

1. Change it in the database: `ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD';` (connected as that user, from inside the GVC).
2. Update the secret: `cpln secret edit SECRET_NAME`.
3. Right away, redeploy Chatwoot: `cpln workload force-redeployment RELEASE_NAME-chatwoot-worker --gvc GVC_NAME`, then `RELEASE_NAME-chatwoot`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.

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

Then force-redeploy `RELEASE_NAME-chatwoot-worker`, then `RELEASE_NAME-chatwoot`, which keep the old password until they restart. The database itself drops connections for roughly 10–60 s at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes (several minutes in all), so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Rotating the Redis password

Redis keeps no password on disk: it takes the password from the secret each time it starts, and so do the Chatwoot workloads.

1. Update the secret: `cpln secret edit SECRET_NAME`, then check it with `cpln secret reveal SECRET_NAME -o yaml`.
2. Redeploy Redis: `cpln workload force-redeployment RELEASE_NAME-chatwoot-redis --gvc GVC_NAME`, and wait until `get-deployments` shows a higher version number, alone and ready.
3. Then redeploy `RELEASE_NAME-chatwoot-worker`, then `RELEASE_NAME-chatwoot`, the same way. The web workload must restart after Redis in any case (see Important Notes).

Chatwoot cannot reach Redis from step 2 until its own redeploys finish, so expect a few minutes of interruption and rotate in a quiet window.

## Upgrading from 4.1.1

4.2.0 moves Chatwoot to `v4.21.0-ce` (Rails 8, Ruby 3.4), which fixes a help center portal spoofing through a forged `Host` header (CVE-2026-158804). Your values, secrets and attachment storage settings stay the same; no new value is needed.

1. **Back up the database first** (see [Database backups](#database-backups), or take a volume snapshot): the web tier runs the new version's database migrations when it starts, and there is no way back to 4.16 on migrated data.
2. `helm upgrade` in place. Chatwoot is unavailable while the new web container migrates and starts; the worker picks up the new version alongside it.

## Upgrading from 4.1.0

4.1.1 moves the bundled high-availability database to `postgres-highly-available` 4.0.2, whose proxy runs HAProxy 3.0.33 (2.9 is end of life and carries the critical CVE-2026-55203) and whose optional PgBouncer runs 1.25.2 (CVE-2026-6665). Chatwoot, your values and your data are unchanged; `helm upgrade` in place. With `postgresHA.enabled: true` (the default) the database members restart one at a time, so writes pause briefly while the leader changes.

## Upgrading from 3.x

4.0.0 moves the highly available database to `postgres-highly-available` 4.0.0 and the single-instance one to `postgres` 4.2.0, in place: same data, credentials and endpoints. No new secret or value is needed.

- **HA mode: the members and etcd accept connections only from this release's own database workloads** (the members, HAProxy and, when on, the logical backup). Chatwoot already connects through `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` and is unaffected. Anything else that connected to a member directly (`replica-N.RELEASE_NAME-postgres-ha…:5432`, for example to read from a replica) or to etcd stops working: point it at the HAProxy endpoint before you upgrade. `postgresHA.internal_access` now governs only HAProxy; a value under `postgresHA.etcd.internal_access` is ignored. The firewall change takes from about 30 seconds to 10 minutes to apply everywhere.
- **HA mode: Patroni's REST API on port 8008 needs basic auth for every change** (user `patroni`, the `password` key of your database credentials secret): switchover, restart, reinitialize and configuration changes. Reads such as `/cluster` stay open. Inside a member, `patronictl -c /tmp/patroni_config.yml` uses those credentials for you, as in [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode).
- **HA mode: the members restart one after another**, so writes pause briefly while the leader changes; Chatwoot reconnects by itself.
- **Single-instance mode: backups are verified** (each upload is read back and checked against a manifest), and the backup job needs less: GCS backups get create and read only, and on AWS or MinIO its credential can be narrowed to write and read. Your current credential keeps working; to tighten it, see "Upgrading to 4.2.0" in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential).

## Upgrading from 2.x

Up to 2.1.0 a fresh install served `/installation/onboarding` on its public endpoint, and the first visitor to submit it became the super admin. 3.0.0 closes that page: on a database with no users the worker creates the super admin from a prerequisite secret before the web tier serves, and it clears the onboarding flag on every start.

1. **Create the admin secret before upgrading** (see [Prerequisites](#prerequisites)) and set `admin.secretName` to its name (also `admin.name` and `admin.accountName` if you want other names). Without the secret the upgraded worker waits, with no logs; after you create it, run `cpln workload force-redeployment RELEASE_NAME-chatwoot-worker --gvc GVC_NAME`.
2. **An install that already has users keeps them.** The worker sees existing users and skips the seed: nobody is added, no password changes, and the secret is never used. Sign in as before.
3. **If onboarding was never completed, close it before upgrading.** The 2.x web replica keeps serving `/installation/onboarding` until the upgraded one replaces it, and a stranger who claims it in that time keeps the super admin (the worker then sees a user and skips the seed). Turn `publicAccess.enabled` off for the upgrade, or complete onboarding yourself first. With no users left, the worker creates the super admin from the secret.
4. **Check who owns your install.** Sign in at `/super_admin` and review the super admin list: 3.0.0 does not remove an owner a stranger already claimed on 2.x.

The worker moves to its own identity and policy (only it can reveal the admin secret). The upgraded worker usually starts within a minute; if it has not started after 5 minutes, run `cpln workload force-redeployment RELEASE_NAME-chatwoot-worker --gvc GVC_NAME`.

In highly available mode (`postgresHA.enabled: true`), the upgrade also turns on daily snapshots of the highly available database's etcd volumes, kept 7 days; its database volumes already snapshot daily. Set `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.

## Upgrading from 1.x

**HA mode (the default)** moves to the `postgres-highly-available` 3.0.0 template (4.0.0 from Chatwoot 4.0.0; also read [Upgrading from 3.x](#upgrading-from-3x)). New clusters run PostgreSQL 18; an existing cluster keeps PostgreSQL 17 in place, because the new image (`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so writes pause briefly while the leader changes. Chatwoot reconnects by itself.
- If your values set `postgresHA.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster running); tags `0.1` to `0.7` are refused at render.
- The default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and 18 clusters, and the backup job gets 512Mi of memory.
- The backup identity no longer carries `aws::ReadOnlyAccess`. With AWS backups, **update your IAM policy to the action list in [Database backups](#database-backups) before upgrading.**

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new Chatwoot release (same prerequisite secrets) in place of the second database release, and the old release's `-chatwoot` and `-chatwoot-worker` workloads stopped during the copy.

**Single-instance mode** (`postgres.enabled: true`) now installs PostgreSQL 19 (`pgvector/pgvector:0.8.7-pg19`), while a 1.x release's database is PostgreSQL 18 (`pgvector/pgvector:pg18`). A data directory only opens with its own major, and the chart converts it only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two, and on a mismatch it does not start the server and changes nothing on the volume. `cpln workload get-deployments RELEASE_NAME-postgres --gvc GVC_NAME` then stays not ready, Chatwoot cannot reach its database, and the logs repeat `[pg-guard] REFUSING TO START` every 30 seconds:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18:** upgrade with the image pinned, and keep `postgres.image: pgvector/pgvector:0.8.7-pg18` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). It is the same PostgreSQL 18 with pgvector 0.8.7, under a fixed tag instead of 1.x's floating `pg18`. The Console upgrade wizard keeps the installed image for you.

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set postgres.image=pgvector/pgvector:0.8.7-pg18
```

**Move to PostgreSQL 19 in place (recommended):** the chart converts the existing data with `pg_upgrade`
(the [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image), keeping the same release, endpoint
and credentials. The database is down while its data is converted, and the app reconnects when it is back. The upgrade installs pgvector for both majors from the PostgreSQL apt repository, so the database needs outbound HTTPS to `apt.postgresql.org` and `deb.debian.org`.

1. Take a backup first, or a snapshot of the `RELEASE_NAME-pg-vs` volume set.
2. Upgrade with the in-place upgrade on, and remove any `postgres.image: pgvector/pgvector:0.8.7-pg18` pin from your values file:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=true \
     --set postgres.image=pgvector/pgvector:0.8.7-pg19
   ```

3. Wait until the logs show the conversion finished:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "Upgrade to PostgreSQL"' --since 30m
   ```

4. Upgrade again with it off. The database restarts once more, on the `pgvector/pgvector:0.8.7-pg19` image:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=false \
     --set postgres.image=pgvector/pgvector:0.8.7-pg19
   ```

If the logs repeat `[pg-upgrade] HOLDING` instead, the conversion stopped before it finished and the original
PostgreSQL 18 files are in `PGDATA/old`: follow "If the upgrade is interrupted" under
[Upgrading from 3.x](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.3.0/README.md#upgrading-from-3x) in the postgres README, with `postgres.majorUpgrade.enabled=false` and
`postgres.image=pgvector/pgvector:0.8.7-pg18` in place of the keys shown there.

**Or move to PostgreSQL 19 side by side** (Chatwoot gets a new endpoint; conversations are down during the copy). Do it in a quiet window: anything written to the old release after step 3 is not copied.

1. Install this version as a NEW release in single-instance mode with the **same prerequisite secrets** (`secrets.name`, `postgres.config.credentialsSecretName`, `redis.credentialsSecretName`) and the same `storage` settings. The root keys must be the same, or the two-factor secrets in the copied database cannot be decrypted; with `s3` or `s3-compatible` storage both releases read the same bucket.
2. With `storage.type: local` only, copy the attachments through your machine while both releases run:

   The files travel in 8 MB pieces, each checked against its checksum, because `cpln workload exec` can cut off long output without reporting an error. The old container needs free space in `/tmp` for one compressed copy of the files.

   ```bash
   OLD=OLD_RELEASE-chatwoot NEW=NEW_RELEASE-chatwoot GVC=GVC_NAME C=chatwoot
   # pack the files in the old container, split them, and list each piece's checksum
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c \
     'cd /app/storage && tar czf /tmp/copy.tgz --exclude="./.*" . && cd /tmp && split -b 8m copy.tgz copypart. && rm copy.tgz && md5sum copypart.*; sleep 3' > copyparts.md5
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
     'cd /tmp && md5sum -c copyparts.md5 && cat copypart.* | tar xzf - -C /app/storage && rm -f /tmp/copypart.* /tmp/copyparts.md5; sleep 3'
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c 'rm -f /tmp/copypart.* /tmp/copyparts.md5'
   ```

   If `md5sum -c` reports a piece as `FAILED`, nothing was unpacked: delete that piece from `./copyparts`, then run the fetch loop and the last three commands again.

3. Stop the old Chatwoot, so nothing writes to its database: `cpln workload stop OLD_RELEASE-chatwoot --gvc GVC_NAME` and `cpln workload stop OLD_RELEASE-chatwoot-worker --gvc GVC_NAME`.
4. Stop the new Chatwoot the same way (`NEW_RELEASE-chatwoot` and `NEW_RELEASE-chatwoot-worker`), then replace its empty database with a copy of the old one, from inside the new PostgreSQL container. The PostgreSQL 19 `pg_dump` reads the old server, and the dump recreates the `vector` extension:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'export PGPASSWORD="$POSTGRES_PASSWORD"
      psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DROP DATABASE \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\"" &&
      pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" |
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

5. The copy replaces the super admin the new release created from its admin secret: sign in with the accounts of the old release.
6. Start the new worker, then the web tier (`cpln workload start NEW_RELEASE-chatwoot-worker --gvc GVC_NAME`, then `cpln workload start NEW_RELEASE-chatwoot --gvc GVC_NAME`), log in, and check your inboxes, conversations and attachments.
7. Move what points at the old endpoint: the website widget script, channel webhooks and callback URLs (or set `chatwoot.frontendUrl` and move your custom domain). Then uninstall the old release (this deletes its volumes).

## Upgrading from 1.3.0 or earlier

1.3.1 moves the HA database (`postgresHA`) to `controlplanecorporation/patroni-postgres:0.8`, which carries
pgvector 0.8.7 (CVE-2026-103484). The fix is in the server library and takes effect when the upgrade restarts
the Patroni members; existing data needs nothing. Nothing limits that rollout, so expect a
brief interruption of writes while the leader changes. Chatwoot itself restarts as on any upgrade; with a single Chatwoot web replica (the default) that is the longer interruption, because the old replica stops before the new one serves. Upgrade in a quiet window. If you pinned
`postgresHA.image` in your values, set it to the `0.9` tag: tags `0.1` to `0.7` are refused at render. Chatwoot's schema creates the `vector` extension, so in the Chatwoot database `\dx` keeps reporting the old version until you run `ALTER EXTENSION vector UPDATE;` as the database user, through the proxy endpoint `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432`; it only updates that record.
1.3.1 left single-instance mode (`postgres`) unchanged; for 2.0.0 see [Upgrading from 1.x](#upgrading-from-1x).

## Upgrading from 1.2.x

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the database templates require on their own. Carrying the old key forward fails the render.

1.2.x created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Chatwoot loses its database connection:

```bash
cpln secret reveal my-chatwoot-db-credentials -o yaml   # default name: use your credentialsSecretName if you changed it
cpln secret create-dictionary --name RELEASE_NAME-chatwoot-db \
  --entry username='YOUR_CURRENT_USERNAME' --entry password='YOUR_CURRENT_PASSWORD' --entry database='YOUR_CURRENT_DATABASE'
```

Then upgrade with `postgresHA.config.credentialsSecretName` (HA mode) or `postgres.config.credentialsSecretName` (single-instance mode) set to that name, and `postgres.credentials` removed. Your current values are also in `postgres.credentials` of the 1.2.x release.

`redis.auth.password` was removed too: the Redis password is now a prerequisite secret. 1.2.x kept it in `RELEASE_NAME-chatwoot-creds` (key `redisPassword`), which this upgrade also deletes. Create a secret under a different name holding the **current** password:

```bash
cpln secret reveal RELEASE_NAME-chatwoot-creds -o yaml   # redisPassword is the CURRENT Redis password
cpln secret create-dictionary --name RELEASE_NAME-chatwoot-redis \
  --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Then set `redis.credentialsSecretName` to that name and remove `redis.auth`. The current password is also in `redis.auth.password` of the 1.2.x release.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so Chatwoot can briefly lose its database; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.1.x (HA mode)

`postgresHA.postgres.username/password/database` were removed in 1.2.0 (postgres-highly-available 2.5.0). Put those three values **unchanged** into the database credentials secret under [Prerequisites](#prerequisites), set `postgresHA.config.credentialsSecretName` to its name, and delete the `postgresHA.postgres` block. `postgresHA.backup.minio.accessKey`/`secretKey` moved to a prerequisite secret named by `postgresHA.backup.minio.credentialsSecretName` (see Storage setup). Then move the Redis password as described in [Upgrading from 1.2.x](#upgrading-from-12x).

## Upgrading from 1.0.x

`postgres.config.username/password/database` were removed. Put the values your single-instance database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. `postgres.backup.minio.accessKey`/`secretKey` were removed the same way (see Storage setup). Then move the Redis password as described in [Upgrading from 1.2.x](#upgrading-from-12x).

## Important Notes

- **Upgrading from 3.x cuts off direct connections to the HA database's members and to etcd.** Move such clients to the HAProxy endpoint first (see [Upgrading from 3.x](#upgrading-from-3x)).
- **Patroni REST API changes need the database credentials secret's password** (user `patroni`). Inside a member, `patronictl -c /tmp/patroni_config.yml` reads it from the configuration; with `curl`, pass it on stdin (`curl -K -`), never on the command line.
- **Upgrading from 2.0.0 or earlier turns on daily snapshots of the database and local attachment volumes.** Earlier versions never scheduled any. Set `storage.local.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgres.volumeset.snapshots.schedule: ""` to keep them off.
- **Restart the web workload after any Redis restart.** If the bundled Redis restarts (a redeploy, a reschedule, or an upgrade), background jobs and the cache reconnect on their own, but the web tier's real-time subscriber does **not** — live updates stop silently. Nothing is logged and the health endpoint stays green, so the only symptom is that agents and visitors stop seeing new messages until they refresh. Force-redeploy the `{release}-chatwoot` workload to restore it (about 3–4 minutes).
- **Expect some failed requests for a few minutes during `helm upgrade`.** The upgrade restarts the bundled Redis, and the web readiness endpoint reports unhealthy without Redis, so every replica leaves the load balancer until Redis is back. Upgrade during a quiet period.

- **Choose the database mode before installing — it cannot be switched later.** Flipping `postgresHA.enabled` / `postgres.enabled` on a live release points Chatwoot at a different, empty database (separate volume set, and a different PostgreSQL major: 18 for a new HA cluster, 19 for single-instance), so Chatwoot starts over with a new super admin from the admin secret and your existing data is orphaned rather than migrated.

- **All four prerequisite secrets must exist before install** — a missing `secrets.name`, admin, database credentials or Redis password secret wedges the deployment with zero log lines; see Prerequisites for the diagnostic.
- **Rotating the database password needs `ALTER ROLE` plus a forced redeployment of Chatwoot** (not the database) — see [Rotating the database password](#rotating-the-database-password). Rotating the Redis password needs a forced redeployment of Redis, then the worker and web — see [Rotating the Redis password](#rotating-the-redis-password).
- **The admin secret is read only while Chatwoot has no users** — change the super admin's password in the dashboard; editing the secret afterwards changes nothing. Keep the secret: the worker references it on every start.
- **2.0.0 moves new databases to PostgreSQL 18 (HA, the default) and 19 (single-instance).** An existing HA cluster keeps PostgreSQL 17 with no action. A single-instance release from 1.x keeps PostgreSQL 18 only with `postgres.image: pgvector/pgvector:0.8.7-pg18` in its values; without it the database refuses to start and leaves the data untouched. See [Upgrading from 1.x](#upgrading-from-1x).
- **The bundled database image must carry pgvector** — Chatwoot's schema runs `CREATE EXTENSION "vector"`. The HA path has it natively; in single-instance mode keep `postgres.image` on a pgvector build (the chart refuses to render against a stock `postgres:` image).
- **`chatwoot.replicas > 1` requires `storage.type` `s3` or `s3-compatible`** — local attachments live on a per-replica volumeset; the chart refuses to render otherwise.
- **In `local` storage mode the Sidekiq worker cannot read attachments** — the volumeset is attached to the web workload only, so attachment emails and ActiveStorage analyze/purge jobs fail. Use object storage for production.
- **With SMTP off, no mail is delivered** — agent invites, password resets, and email-channel replies fail. Configure `smtp.*` before inviting agents.
- **The worker stays at one replica** — it also runs migrations and creates the first super admin. Scale background throughput with `worker.concurrency` instead.
- **Redis is a single node and cannot be scaled** — Chatwoot's ActionCable adapter reads `REDIS_URL` directly (no Sentinel support), and Redis does not propagate pub/sub between replicas, so a second node would silently drop live updates.
- **Self-serve signup is toggled after install, not in values** — Chatwoot stores the flag in its database, so sign in as the super admin at `/super_admin`, open **Settings**, and set `ENABLE_ACCOUNT_SIGNUP`. It is disabled on a fresh install.
- **Enterprise features are not included** — the `-ce` image omits SSO/SAML, audit logs, agent capacity management, custom branding, SLA policies, and Captain AI.
- **Uninstalling deletes all data** — `helm uninstall` removes the database and storage volumesets with the release, so conversations and local attachments are gone. Back up first if you need them.
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.

## Links

- [Chatwoot self-hosted docs](https://developers.chatwoot.com/self-hosted/deployment/docker)
- [Environment variables reference](https://developers.chatwoot.com/self-hosted/configuration/environment-variables)
- [System requirements](https://developers.chatwoot.com/self-hosted/deployment/requirements)
- [Community vs Enterprise edition](https://developers.chatwoot.com/self-hosted/enterprise-edition)
- [GitHub](https://github.com/chatwoot/chatwoot)
