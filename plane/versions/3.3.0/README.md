# Plane

> **Upgrading from 2.x:** in HA mode the database members and etcd stop accepting connections from outside the
> release, and Patroni's REST API needs a password for changes — see [Upgrading from 2.x](#upgrading-from-2x).

[Plane](https://plane.so) is an open-source project tracker: work items, cycles, modules, roadmaps and wiki pages with a real-time collaborative editor. This template deploys **Plane Community Edition** (AGPL-3.0) with its PostgreSQL (single-instance, or highly available as an option), Redis, RabbitMQ and object store. It installs **private**: you claim the instance over a port-forward, then publish.

## Architecture

- **`{release}-plane`**: one workload, six containers on one network namespace: `proxy` (Caddy, the only exposed port), `web`, `space`, `admin` (God Mode), `live` (collaborative editor) and `api` (Django). Plane's frontends call the API on their own origin, so all six sit behind the one proxy.
- **`{release}-plane-worker`**: Celery workers for notifications, activity, imports, exports and invites.
- **`{release}-plane-beat`**: the Celery scheduler, always one replica. It also applies the database migrations on every start; on a first install the API turns ready once they have run.
- **`{release}-plane-redis`**: Valkey on a volume set, the Django cache and the live editor's channel.
- **`{release}-plane-mq`**: RabbitMQ on a volume set, the Celery broker.
- **`{release}-plane-minio`**: a single-node object store on a volume set ([Silo](https://github.com/pgsty/silo), the maintained MinIO fork). Not created with `storage.type: s3`.
- **`{release}-postgres`** (default): the bundled `postgres` template, on PostgreSQL 19. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched. Optional scheduled backups to object storage.
- **`{release}-postgres-ha`** (optional, instead of `{release}-postgres`): the `postgres-highly-available` template, on PostgreSQL 18: 3 Patroni members with automatic failover, 3 etcd members and an HAProxy leader endpoint (`{release}-postgres-ha-proxy`) that Plane connects through. The members and etcd accept connections only from the release's own database workloads. Optional scheduled backups (`pg_dumpall` or WAL-G).
- Every Plane workload is pinned to the single `location`; the database is not (see Important Notes).
- **Identity and policies**: `reveal` on exactly the secrets this release reads, and `view` on the install GVC, which the scheduler reads at start to report GVC locations Plane does not use.

## Prerequisites

A GVC with **one location**, and these `dictionary` secrets created **before** you install. If one is missing, the deployment waits with no log lines; `cpln workload get-deployments {release}-plane --gvc {gvc} -o yaml` names it under `status.versions[].message`. The database, Redis and RabbitMQ values go into connection URLs, so keep them URL-safe (letters, digits, `-`, `_`, `.`).

```bash
# 1. Application keys (secrets.name)
cpln secret create-dictionary --name my-plane-secrets \
  --entry SECRET_KEY="$(openssl rand -hex 32)" --entry LIVE_SERVER_SECRET_KEY="$(openssl rand -hex 32)"
# 2. Database credentials (postgres.config.credentialsSecretName, or postgresHA.config.credentialsSecretName in HA mode)
cpln secret create-dictionary --name my-plane-db-credentials \
  --entry username=plane --entry password="$(openssl rand -hex 24)" --entry database=plane
# 3. Redis password (redis.credentialsSecretName)
cpln secret create-dictionary --name my-plane-redis-credentials --entry password="$(openssl rand -hex 24)"
# 4. RabbitMQ login (rabbitmq.credentialsSecretName)
cpln secret create-dictionary --name my-plane-mq-credentials --entry username=plane --entry password="$(openssl rand -hex 24)"
# 5. Object store keys (storage.minio.credentialsSecretName), only with the default storage.type: minio
cpln secret create-dictionary --name my-plane-minio-credentials \
  --entry accessKey=plane --entry secretKey="$(openssl rand -hex 24)"
```

`SECRET_KEY` signs sessions and encrypts the instance settings Plane stores (SMTP password, OAuth secrets): replacing it signs everyone out and makes those unreadable. For `storage.type: s3`, see **Storage setup**; for database backups, a bucket and cloud account (or, with `provider: minio`, a keys secret), see **Backups**.

## Configuration

### Location, Plane and background jobs

```yaml
location: aws-us-east-1   # the ONE location of your GVC that Plane runs in; it must already be a GVC location

plane:
  imageTag: v1.5.3        # one tag for all six Plane images
  replicas: 1             # the whole HTTP tier; 2+ keeps Plane up through a rolling restart
  appUrl: ""              # empty = canonical endpoint; a custom domain with its scheme, e.g. https://plane.example.com
  fileSizeLimit: 5242880  # max upload in bytes (5 MiB)
  api:
    gunicornWorkers: 1    # each needs ~1 more CPU and ~300Mi
  resources:
    proxy: { minCpu: 50m, maxCpu: 200m, minMemory: 64Mi, maxMemory: 256Mi }
    ui: { minCpu: 50m, maxCpu: 250m, minMemory: 96Mi, maxMemory: 384Mi }      # each of web, space and admin
    live: { minCpu: 100m, maxCpu: 500m, minMemory: 192Mi, maxMemory: 512Mi }
    api: { minCpu: 250m, maxCpu: 1000m, minMemory: 512Mi, maxMemory: 1536Mi }

secrets:
  name: my-plane-secrets  # application keys (Prerequisites 1)

worker:
  replicas: 1
  concurrency: 4          # Celery children per replica (Celery's default follows the host CPU count); raise maxMemory with it
  resources: { minCpu: 200m, maxCpu: 1000m, minMemory: 384Mi, maxMemory: 2Gi }
beat:                     # always one replica
  resources: { minCpu: 50m, maxCpu: 1000m, minMemory: 192Mi, maxMemory: 512Mi }   # migrations run on the CPU ceiling
```

### Storage and datastores

```yaml
storage:
  type: minio             # minio (bundled) | s3 (your bucket)
  minio:
    image: pgsty/silo:RELEASE.2026-10-18T00-00-00Z
    credentialsSecretName: my-plane-minio-credentials   # Prerequisites 5
    bucket: uploads
    volumeset:
      snapshots:
        schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
        retentionDuration: 7d    # how long each snapshot is kept
  s3:
    bucket: my-plane-bucket
    region: us-east-1
    endpoint: ""          # S3-compatible servers only; users' browsers must reach it, e.g. https://s3.example.com
    cloudAccountName: my-s3-cloud-account   # AWS keyless
    policyName: my-plane-s3-policy          # AWS keyless
    auth:
      secretName: ""      # S3-compatible only: dictionary with AWS_ACCESS_KEY_ID + AWS_SECRET_ACCESS_KEY

postgres:
  enabled: true           # set postgresHA.enabled: true (and this false) for near-zero-downtime upgrades and failover
  image: postgres:19      # a release upgraded from 1.x keeps postgres:16 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-plane-db-credentials   # Prerequisites 2
  backup:
    enabled: false        # scheduled backups to object storage, see Backups
redis:
  image: valkey/valkey:8.1.13
  credentialsSecretName: my-plane-redis-credentials  # Prerequisites 3
rabbitmq:
  image: rabbitmq:4.4.2-management-alpine
  credentialsSecretName: my-plane-mq-credentials     # Prerequisites 4; read on first boot only
  vhost: plane
```

Each datastore and the object store also takes `resources` and `volumeset.capacity` (GiB, minimum 10).

The object store volume (uploads and attachments) is snapshotted on the schedule above (a 5-field cron in UTC with a
single fixed minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at
render); deleting the volume set (uninstall) takes a final snapshot whatever the schedule. The database volumes are
snapshotted daily at 03:00 UTC and kept 7 days by default (`postgres.volumeset.snapshots.schedule` /
`postgresHA.volumeset.snapshots.schedule` and `retentionDuration`; `""` turns the schedule off). The Redis and
RabbitMQ volumes are not snapshotted.

### Highly available database

Exactly one database is on (the chart refuses both or neither). The HA cluster keeps Plane writing through a database restart or the loss of a member, at more than three times the database's compute and storage (three members plus etcd and the HAProxy workloads):

```yaml
postgres:
  enabled: false
postgresHA:
  enabled: true
  config:
    credentialsSecretName: my-plane-db-credentials   # Prerequisites 2, the same kind of secret
  replicas: 3
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18; tags 0.1-0.7 are refused (CVE-2026-103484)
  volumeset:
    capacity: 10          # GiB per replica
  backup:
    enabled: false        # see Backups
    mode: logical         # logical (pg_dumpall on a schedule) | wal-g (continuous, point-in-time)
```

Choose the mode at install: switching an existing release is not in place, see [Switching database mode](#switching-database-mode).

### Access

```yaml
publicAccess:
  enabled: false          # claim /god-mode over port-forward first, then set true
internalAccess:
  type: same-gvc          # same-gvc | same-org | workload-list
  workloads: []           # workload-list only; this release's own workloads are always allowed
```

The bundled PostgreSQL has its own `postgres.internalAccess`. With `workload-list` there, list `//gvc/{gvc}/workload/{release}-plane`, `{release}-plane-worker` and `{release}-plane-beat`; the chart refuses a list without them. The HA database's setting is `postgresHA.internal_access`, which governs its HAProxy endpoint only; with `workload-list` there, list the same three (the logical backup is added automatically). The members and etcd always admit only the database's own workloads, so the list no longer needs them.

## Connecting

Plane has no bootstrap credential: whoever completes `/god-mode` first becomes the instance admin. Claim it privately, then publish:

```bash
cpln port-forward {release}-plane 8080:80 --gvc {gvc}
# open http://localhost:8080/god-mode/ and create the admin, then http://localhost:8080/ for your workspace
# (after each form submit Plane redirects to the public URL, which is closed until you publish: reopen the localhost URL)
cpln helm upgrade {release} oci://ghcr.io/controlplane-com/templates/plane --version 3.3.0 --gvc {gvc} \
  -f values.yaml --set publicAccess.enabled=true   # the public firewall can take a few minutes to open
```

| What | Where |
|---|---|
| Plane UI | `status.canonicalEndpoint` of `{release}-plane` (`cpln workload get {release}-plane --gvc {gvc} -o yaml`) |
| God Mode | `{plane-url}/god-mode/` |
| Published views | `{plane-url}/spaces/` |
| REST API | `{plane-url}/api/v1/`, with a personal API token from the UI's settings |
| Plane (internal, same GVC) | `http://{release}-plane.{gvc}.cpln.local:80` |
| PostgreSQL (internal) | `{release}-postgres.{gvc}.cpln.local:5432`, or `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432` in HA mode, with the keys of the database credentials secret |

### God Mode (instance administration)

Instance settings live in God Mode (`{plane-url}/god-mode/`, the admin claimed above), not in chart values, and are stored in the database:

- **Email** (God Mode → Email): SMTP host, port, sender and security, required for invites, notifications and sign-in codes. A relay in the same GVC is `{smtp-workload}.{gvc}.cpln.local`.
- **Authentication** (God Mode → Authentication): "Unique codes" (emailed sign-in codes, needs Email), password sign-in, "Allow anyone to sign up", and GitHub, Google or GitLab sign-in. Each provider's OAuth app needs the callback `{plane-url}/auth/{github|google|gitlab}/callback/`; changing `plane.appUrl` means registering it again.
- **General**: instance name, admins and telemetry.

Webhooks (workspace settings → Webhooks) must point at a public URL; internal and private addresses are refused. Plane generates each webhook's signing secret and signs the body in `x-plane-signature` (HMAC-SHA256). Exports appear as download links under workspace settings → Exports. Uploads larger than `plane.fileSizeLimit` are refused with HTTP 413.

## Storage setup

Only for `storage.type: s3`. Browsers upload to and download from the bucket directly, so it needs a CORS rule for your Plane origin:

```json
[{ "AllowedHeaders": ["*"], "AllowedMethods": ["GET", "PUT", "POST", "HEAD"],
   "AllowedOrigins": ["{plane-url}"], "ExposeHeaders": ["ETag"], "MaxAgeSeconds": 3000 }]
```

**AWS S3 (keyless).** Create the bucket and its CORS rule, create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for AWS, and create this IAM policy (replace `{bucket}`). Set `storage.s3.bucket`, `region`, `cloudAccountName` and `policyName` (the IAM policy's name); leave `auth.secretName` empty.

```json
{ "Version": "2012-10-17", "Statement": [
  { "Sid": "PlaneBucketObjects", "Effect": "Allow", "Resource": "arn:aws:s3:::{bucket}/*",
    "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts"] },
  { "Sid": "PlaneBucketList", "Effect": "Allow", "Resource": "arn:aws:s3:::{bucket}",
    "Action": ["s3:ListBucket", "s3:GetBucketLocation", "s3:ListBucketMultipartUploads"] } ] }
```

**S3-compatible servers** (MinIO, SeaweedFS, Google Cloud Storage [interoperability](https://cloud.google.com/storage/docs/interoperability) with an HMAC key). Create the bucket and its CORS rule, store the keys as `cpln secret create-dictionary --name my-plane-s3-keys --entry AWS_ACCESS_KEY_ID={access-key} --entry AWS_SECRET_ACCESS_KEY={secret-key}`, and set `storage.s3.bucket`, `storage.s3.endpoint` and `storage.s3.auth.secretName: my-plane-s3-keys`. Plane gives browsers presigned URLs built from `endpoint`, so it must be a full URL that users' browsers can reach, such as a public HTTPS endpoint; an internal `*.cpln.local` address serves the API but not browser uploads and downloads.

## Backups

Off by default. Set `postgres.backup.enabled: true` (single-instance) or `postgresHA.backup.enabled: true` (HA) and configure a `provider`; the job runs in the database template and uploads under `plane/backups` in your bucket. Back up the attachments separately: they live in the object store, not the database.

**AWS S3.** Create the bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for its AWS account, and this IAM policy scoped to the bucket (replace `my-backup-bucket`). The backup identity carries no other AWS policy. Set `provider: aws` and `aws.{bucket,region,cloudAccountName,policyName}`. The single-instance backup needs less: only `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::my-backup-bucket/plane/backups/*`, with no delete (the [`postgres` README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3) has the JSON).

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject",
               "s3:DeleteObject", "s3:GetObjectVersion", "s3:DeleteObjectVersion",
               "s3:AbortMultipartUpload", "s3:ListBucketMultipartUploads", "s3:ListMultipartUploadParts"],
    "Resource": ["arn:aws:s3:::my-backup-bucket", "arn:aws:s3:::my-backup-bucket/*"]
  }]
}
```

**Google Cloud Storage.** Create the bucket and a cloud account for its project, and grant the cloud account's service account **Storage Admin** (`roles/storage.admin`); the chart binds the backup identity to that bucket only (Storage Object Creator and Viewer for the single-instance database, `roles/storage.objectAdmin` for HA). Set `provider: gcp` and `gcp.{bucket,cloudAccountName}`.

**MinIO / S3-compatible.** No cloud account. Create the bucket and a `dictionary` secret with the endpoint's keys (for the single-instance database, a user that can write and read under the prefix but not list or delete), then set `provider: minio`, `minio.{endpoint,bucket}` and `minio.credentialsSecretName`:

```bash
cpln secret create-dictionary --name my-plane-backup-minio-credentials \
  --entry accessKey=MINIO_ACCESS_KEY --entry secretKey=MINIO_SECRET_KEY
```

The job only uploads and never deletes old backups; expire them with a lifecycle rule on the `plane/backups/` prefix. On the single-instance database with AWS S3 or MinIO, `postgres.backup.retention` can instead run a separate cleanup job with its own delete-only credential. Retention rules and restore steps are in the [`postgres`](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md) and [`postgres-highly-available`](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md) READMEs.

## Upgrading from 3.2.0

3.3.0 moves Plane from v1.5.2 to v1.5.3, a security release (access control, sessions, sanitized API comments), the bundled RabbitMQ from 4.3.7 to 4.4.2 and Valkey from 8.1.11 to 8.1.13. Keep the same values file and secrets; there are no database migrations. If your values set `plane.imageTag`, set it to `v1.5.3`: this version refuses tags older than v1.5.3. If they set `rabbitmq.image` or `redis.image`, set them to the images above.

- **God Mode admins sign in again:** the admin API now accepts only sessions created by the God Mode sign-in.
- **Accounts with an unverified email:** the first magic-code, OAuth or password-reset sign-in to such an account replaces its password, ends its other sessions and turns off its API tokens. Changing an account's email now signs out every session.
- **RabbitMQ 4.4 is one-way:** once the broker has started on 4.4.2 its data cannot run on 4.3 again, and the RabbitMQ volume is not snapshotted, so going back to 3.2.0 means starting RabbitMQ on a fresh volume. It holds only queued background tasks, not Plane data. From this version the broker turns on every stable feature flag each time it starts, so the next RabbitMQ release series can start on its data.

## Upgrading from 3.1.0

3.2.0 moves Plane from v1.4.3 to v1.5.2, a security release (access control between workspaces and projects, invitations, stored XSS). Keep the same values file and secrets. If your values set `plane.imageTag`, set it to `v1.5.3`: this version refuses tags older than v1.5.3. The notes for 3.2.0 above apply as well.

- **Take a backup first.** On its next start the scheduler applies three database migrations; one removes two unused API-token columns. Run a backup (see [Backups](#backups)) before you upgrade.
- **Going back to 3.1.0** needs those migrations undone first. Run this against the 3.2.0 release right before you upgrade to 3.1.0, or restore the backup instead:

  ```bash
  cpln workload exec RELEASE_NAME-plane --gvc GVC_NAME --container api -- python manage.py migrate db 0122
  ```

- **What users notice:** rich text keeps only text color, background color, alignment and width as inline styles, and other inline CSS is removed the next time content is saved. With SMTP configured, an account that signed up with a password accepts invitations through the emailed link, or after verifying its email. API integrations that send `created_by` or `created_at` get the token's user and the current time.

## Upgrading from 2.x

3.0.0 moves the bundled databases to `postgres-highly-available` 4.0.0 and `postgres` 4.2.0. Plane itself, its values and its data are unchanged.

**HA mode (`postgresHA.enabled: true`)** upgrades in place: same data, credentials and endpoint, and the members restart one after another, so writes pause briefly while the leader changes. The members and etcd then accept connections only from this release's own database workloads, so anything else that connected to a member (`replica-N.RELEASE_NAME-postgres-ha…:5432`) or to etcd directly stops working: point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you upgrade. Plane already connects through that endpoint. With `postgresHA.internal_access.type: workload-list`, the list now governs only the HAProxy endpoint: keep the three Plane workloads; the database's own entries can go. Changes through Patroni's REST API on port 8008 now need user `patroni` and the database `password` (inside a member, `patronictl -c /tmp/patroni_config.yml` reads them from its configuration). A firewall change takes from about 30 seconds to 10 minutes to apply everywhere.

**Single-instance mode (the default)** with backups on: backups keep working with the credential you have. The backup job no longer needs delete or list, so you can tighten it: on AWS, replace the policy named in `postgres.backup.aws.policyName` with the write-and-read policy in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3); on MinIO, put a write-and-read user's keys in a NEW secret and set `postgres.backup.minio.credentialsSecretName` to it; on GCS nothing. If your values set `postgres.backup.image`, use `postgres-backup:19.2.0` or later, which verifies each upload.

## Upgrading from 1.x

New installs run PostgreSQL 19, while a 1.x release's database is PostgreSQL 16 (or the major of the `postgres.image` it ran). A data directory only opens with its own major, and the chart converts it only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `{release}-postgres` then stays not ready, the api and worker wait for the database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 16:** run the upgrade with the image pinned, and keep `postgres.image: postgres:16` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). The Console upgrade wizard keeps the installed image for you (Datastores, PostgreSQL image).

```bash
cpln helm upgrade RELEASE_NAME oci://ghcr.io/controlplane-com/templates/plane --version 3.3.0 --gvc GVC_NAME \
  -f my-values.yaml --set postgres.image=postgres:16
```

**Move to PostgreSQL 19 in place (recommended):** the chart converts the existing data with `pg_upgrade`
(the [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image), keeping the same release, endpoint
and credentials. The database is down while its data is converted, and the app reconnects when it is back.

1. Take a backup first, or a snapshot of the `RELEASE_NAME-pg-vs` volume set.
2. Upgrade with the in-place upgrade on, and remove any `postgres.image: postgres:16` pin from your values file:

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
PostgreSQL 16 files are in `PGDATA/old`: follow "If the upgrade is interrupted" under
[Upgrading from 3.x](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.3.0/README.md#upgrading-from-3x) in the postgres README, with `postgres.majorUpgrade.enabled=false` and
`postgres.image=postgres:16` in place of the keys shown there.

**Or move to PostgreSQL 19 side by side** (Plane gets a new endpoint and is unavailable during the copy):

1. Install this version as a NEW release in the same GVC and `location`, with the **same** `secrets.name` (its `SECRET_KEY` decrypts the stored SMTP and OAuth settings), `postgres.config.credentialsSecretName` and storage settings (the same `storage.minio.credentialsSecretName` and `bucket`, or the same `storage.s3` bucket). Keep it private and do not open `/god-mode` on it. Wait until `NEW_RELEASE-plane` is ready (its scheduler migrates an empty database).
2. Stop every Plane workload of both releases, so nothing writes during the copy (the databases and object stores keep running):

   ```bash
   cpln workload stop OLD_RELEASE-plane OLD_RELEASE-plane-worker OLD_RELEASE-plane-beat --gvc GVC_NAME
   cpln workload stop NEW_RELEASE-plane NEW_RELEASE-plane-worker NEW_RELEASE-plane-beat --gvc GVC_NAME
   ```

3. Replace the new release's database with the old one, from inside the new database container. The PostgreSQL 19 `pg_dump` reads the old server, and `--clean --if-exists` first drops what the new Plane created:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q'
   ```

4. With the bundled object store (`storage.type: minio`), copy the attachments into the new one (replace `uploads` if you changed `storage.minio.bucket`). With `storage.type: s3` both releases use the same bucket, so skip this step.

   ```bash
   cpln workload exec NEW_RELEASE-plane-minio --gvc GVC_NAME --container minio -- sh -c \
     'export MC_CONFIG_DIR=/tmp/mc; mc alias set old http://OLD_RELEASE-plane-minio.GVC_NAME.cpln.local:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" && mc alias set new http://127.0.0.1:9000 "$MINIO_ROOT_USER" "$MINIO_ROOT_PASSWORD" && mc mirror --overwrite old/uploads new/uploads'
   ```

5. Start the new release's Plane workloads (`cpln workload start NEW_RELEASE-plane NEW_RELEASE-plane-worker NEW_RELEASE-plane-beat --gvc GVC_NAME`) and sign in with your existing account to check your workspaces, work items and attachments. Then set `publicAccess.enabled: true` on it, point your custom domain (`plane.appUrl`) at it or register the new endpoint's OAuth callbacks, and uninstall the old release.

With `postgres.internalAccess.type: workload-list` on the old release, add `//gvc/GVC_NAME/workload/NEW_RELEASE-postgres` to its list before step 3.

To move a 1.x release to the highly available database instead, follow [Switching database mode](#switching-database-mode) with the 1.x release as the old one.

## Switching database mode

Changing `postgres.enabled` / `postgresHA.enabled` on an existing release does not move the data: the new database starts empty, and the old one is deleted with its volumes. Move side by side instead, as in [Upgrading from 1.x](#upgrading-from-1x): install a NEW release in the other mode with the same `secrets.name`, database credentials secret and storage settings, then do steps 2, 4 and 5 there, with this copy as step 3.

To the HA database (from a single-instance release, including a 1.x one), run the copy in the old database container:

```bash
cpln workload exec OLD_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
  'export PGPASSWORD="$POSTGRES_PASSWORD"; pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -h NEW_RELEASE-postgres-ha-proxy.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q'
```

To the single-instance database (from an HA release), run it in the new database container:

```bash
cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
  'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres-ha-proxy.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q'
```

## Important Notes

- **In HA mode, connect only through `{release}-postgres-ha-proxy`**: the members and etcd refuse every workload outside the release's database, and Patroni REST changes need user `patroni` and the database password.
- **Upgrading from 2.1.0 or earlier turns on daily snapshots of the etcd volumes** of the highly available database (in highly available mode), kept 7 days; its database volumes already snapshot daily. Set `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **Upgrading from 2.0.0 or earlier turns on daily snapshots of the database and object store volumes.** Earlier versions never scheduled any. Set `storage.minio.volumeset.snapshots.schedule: ""`, `postgres.volumeset.snapshots.schedule: ""` and `postgresHA.volumeset.snapshots.schedule: ""` to keep them off.
- **A `location` the GVC lacks runs nothing**: every Plane workload reports *"deactivated because maxScale is set to 0"* under `status.versions[].message` and logs nothing.
- **"Waiting for migrations" on the api or worker means `{release}-plane-beat` is not running**: only the scheduler applies migrations.
- **Backups are off by default, and they cover the database only**: turn them on under [Backups](#backups); attachments live in the object store, so back that up too.
- **Choose the database mode at install**: switching `postgres.enabled` / `postgresHA.enabled` on an existing release starts an empty database and deletes the old one. See [Switching database mode](#switching-database-mode).
- **2.0.0 moves new single-instance databases to PostgreSQL 19.** A release from 1.x keeps PostgreSQL 16 only with `postgres.image: postgres:16` in its values; without it the database refuses to start and leaves the data untouched. See [Upgrading from 1.x](#upgrading-from-1x).
- **The bundled database (either mode) is not pinned to `location`**: in a multi-location GVC an unused copy runs in every other location. Use a one-location GVC.
- **Secrets are read at replica start.** A deployment paused on a missing prerequisite secret recovers on its own within about 10 minutes after you create it (a force-redeployment skips the wait). After changing a secret, or an upgrade that changes which secrets the release reads, run `cpln workload force-redeployment {release}-plane --gvc {gvc}` and the same for `{release}-plane-worker`, `{release}-plane-beat` and the datastore whose secret it is (`{release}-postgres` or `{release}-postgres-ha`, `{release}-plane-redis`, `{release}-plane-mq` or `{release}-plane-minio`). RabbitMQ creates its user on first boot only, and PostgreSQL its user on first initialization.
- **Plane sends usage telemetry to `telemetry.plane.so`**: turn it off in God Mode → General. Plane's integrations service (also named Silo, unrelated to the object store), Intake and Monitor are not in the Community Edition.

## Links

- [Plane self-hosting documentation](https://developers.plane.so/self-hosting/overview)
- [Plane architecture](https://developers.plane.so/self-hosting/plane-architecture)
- [External database and storage](https://developers.plane.so/self-hosting/govern/database-and-storage)
- [Plane REST API reference](https://developers.plane.so/api-reference/introduction)
- [Plane on GitHub](https://github.com/makeplane/plane)
