# Docmost

> **Upgrading from 2.0.0:** create the workspace owner secret first — see [Upgrading from 2.0.0](#upgrading-from-200).
>
> **Upgrading from 1.x:** the bundled database needs `postgres.image: postgres:18` in your values — see
> [Upgrading from 1.x](#upgrading-from-1x). From 1.1.0, also create the database and Redis secrets first,
> under **new** names — see [Upgrading from 1.1.0](#upgrading-from-110).

Docmost is an open-source (AGPL) knowledge base and wiki — a Confluence/Notion alternative with real-time collaborative editing, spaces, and permissions. This template deploys the Docmost server backed by Postgres (documents) and Redis (queues + realtime coordination), with local or S3 attachment storage.

## Architecture

- **Docmost server** — a `stateful` HTTP workload (`{release}-docmost`, port 3000) serving the UI, API, and websocket collab; scale with `docmost.replicas` (requires S3 storage). Runs DB migrations automatically on boot, then creates the workspace and its owner account from the workspace owner secret; it receives no traffic until a workspace exists.
- **PostgreSQL** (`postgres` subchart, PostgreSQL 19) — durable store for all pages, users, and spaces, in one database. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Redis** — bundled single-node workload with AOF persistence; BullMQ queues, socket.io adapter, and cross-replica collab sync. Required — Docmost will not report healthy without it.
- **Attachment volumeset** — local attachment storage at `/app/data/storage`; mounted only when `storage.type: local`.
- **Workspace owner secret** (dictionary) — *not created by this template*; you create it before install. On first boot it becomes the workspace and its owner account.
- **Redis password secret** (dictionary) — *not created by this template*; you create it before install. Redis requires the password and Docmost puts it in `REDIS_URL`.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. The bundled PostgreSQL initializes from it and Docmost connects with it.
- **Identity + policy** — grants the workloads `reveal` on exactly the secrets they mount; carries the AWS cloud-account link in keyless S3 mode.

## Prerequisites

**Four secrets must exist BEFORE you install.** They hold credentials, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

- **Workspace owner** — a dictionary secret with the keys `name`, `email`, `password` and `workspaceName`. On first boot Docmost creates the workspace and this owner account from it, before it serves any traffic, so nobody else can claim the workspace:

  ```bash
  cpln secret create-dictionary --name my-docmost-admin \
    --entry name=Admin \
    --entry email=admin@example.com \
    --entry password="$(openssl rand -hex 16)" \
    --entry workspaceName=Docs
  cpln secret reveal my-docmost-admin -o yaml   # the password to sign in with
  ```

  Set its name in `admin.secretName`. The password must be 8 to 70 characters; `name` and `workspaceName` 1 to 50 (a name with spaces needs quotes, `--entry name='Ada Lovelace'`). The secret is read only while no workspace exists: change the password later in Docmost (Settings → Account → Profile), since editing the secret changes no login.

- **Database credentials** — a dictionary secret; the bundled PostgreSQL initializes with these and Docmost connects with them:

  ```bash
  cpln secret create-dictionary --name my-docmost-db-credentials \
    --entry username=docmost \
    --entry password="$(openssl rand -hex 24)" \
    --entry database=docmost
  ```

  Set its name in `postgres.config.credentialsSecretName`. Secret names are org-wide, so give each docmost release its own secret. The three values are part of Docmost's connection URL, so use letters, digits, `-` and `_` only. PostgreSQL reads the secret only when its data is first initialized — see [Rotating the database password](#rotating-the-database-password).

- **Redis password** — a dictionary secret with one key, `password`; the bundled Redis requires it and Docmost connects with it:

  ```bash
  cpln secret create-dictionary --name my-docmost-redis \
    --entry password="$(openssl rand -hex 24)"
  ```

  Set its name in `redis.credentialsSecretName`. The password is part of Docmost's Redis URL, so use letters, digits, `-` and `_` only. See [Rotating the Redis password](#rotating-the-redis-password).

- **App secret** — an opaque secret; create it BEFORE installing. The server references it by name (`secrets.name`, default `my-docmost-app-secret`) and the deployment wedges on a missing secret. Its payload is `APP_SECRET` — a random string of at least 32 characters, **write-once**: rotating it logs out every user and invalidates outstanding invite/share links (stored documents are unaffected).

  ```bash
  printf '%s' "$(openssl rand -hex 32)" | \
    cpln secret create-opaque --name my-docmost-app-secret --encoding plain -f -
  ```

- **(Only for S3 attachment storage)** a bucket on AWS S3 (keyless via a cloud account + IAM policy — static keys are not accepted for AWS) or a MinIO/S3-compatible server with a static-key dictionary secret — see Storage setup.
- **(Optional, only for authenticated SMTP)** a dictionary secret with `SMTP_USERNAME` + `SMTP_PASSWORD`, referenced via `smtp.auth.secretName`.

  ```bash
  cpln secret create-dictionary --name my-docmost-smtp \
    --entry SMTP_USERNAME=apikey --entry SMTP_PASSWORD=...
  ```

**If any required secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the containers never start, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-docmost --gvc GVC_NAME -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own, but Docmost can take up to about 12 minutes to serve again — poll rather than giving up — or skip the wait with `cpln workload force-redeployment`.

## Configuration

### Docmost server

```yaml
docmost:
  image: docmost/docmost:0.95.0
  replicas: 1                 # >1 requires storage.type: s3; replicas coordinate via Redis
  appUrl: ""                  # empty = derive from the canonical *.cpln.app endpoint; set (with https://) for a custom domain
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi
```

### Prerequisite secret

```yaml
secrets:
  name: my-docmost-app-secret  # opaque secret whose payload is APP_SECRET — MUST exist before install
```

### Workspace owner

```yaml
admin:
  secretName: my-docmost-admin  # dictionary secret: name, email, password (8-70 chars), workspaceName — MUST exist before install or upgrade
```

### Attachment storage

```yaml
storage:
  type: local                 # local | s3 (s3 required for replicas > 1)
  local:
    volumeset:
      capacity: 10            # GiB (minimum 10); mounted at /app/data/storage
      snapshots:
        schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
        retentionDuration: 7d    # how long each snapshot is kept
  s3:
    bucket: my-docmost-bucket
    region: us-east-1
    endpoint: ""              # set for S3-compatible servers (e.g. http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000)
    forcePathStyle: false     # true for most S3-compatible servers (MinIO)
    cloudAccountName: my-s3-cloud-account   # keyless auth (AWS) — used only when auth.secretName is empty
    policyName: my-docmost-s3-policy        # your pre-created IAM policy (JSON below)
    auth:
      secretName: ""          # optional dictionary secret with AWS_S3_ACCESS_KEY_ID + AWS_S3_SECRET_ACCESS_KEY; required for MinIO
  fileUploadSizeLimit: 50mb   # max single attachment size
```

The local attachment volume is snapshotted on the schedule above (a 5-field cron in UTC with a single fixed
minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render).
Deleting the volume set (uninstall) takes a final snapshot whatever the schedule.

### SMTP / email (optional)

```yaml
smtp:
  enabled: false              # off = member invites cannot be delivered — enable for any multi-user workspace
  host: smtp.example.com
  port: 587
  secure: false               # false = STARTTLS/plain (587); true = implicit TLS (465)
  fromAddress: no-reply@example.com
  fromName: Docmost
  auth:
    secretName: ""            # optional dictionary secret with SMTP_USERNAME + SMTP_PASSWORD; empty = no auth
```

### Access

```yaml
publicAccess:
  enabled: true               # HTTPS UI + websockets on the auto *.cpln.app endpoint; false = internal-only
internalAccess:
  type: same-gvc              # none | same-gvc | same-org | workload-list
  workloads: []               # used only with workload-list
```

### PostgreSQL and Redis

```yaml
postgres:
  image: postgres:19          # new installs; a release upgraded from 1.x keeps postgres:18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-docmost-db-credentials   # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB (minimum 10)

redis:
  image: redis:8
  credentialsSecretName: my-docmost-redis   # PREREQUISITE dictionary secret (key: password; letters, digits, - and _) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB (minimum 10); AOF persistence
```

The database volume is snapshotted daily at 03:00 UTC and each snapshot kept 7 days by default
(`postgres.volumeset.snapshots.schedule` and `retentionDuration`; `""` turns the schedule off).

## Storage setup

Only needed for `storage.type: s3` (required for `replicas > 1`); the default local mode needs none of this.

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

4. Leave `storage.s3.auth.secretName` empty — the workload identity authenticates through the cloud account with no static keys. (AWS S3 is keyless-only: the chart rejects static keys unless an S3-compatible `endpoint` is set.)

### MinIO / S3-compatible (static keys)

1. Create the bucket on your server (for the in-catalog `minio` template in the same GVC: `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`).
2. Set `storage.s3.endpoint` to the S3 API address (with scheme and port) and `storage.s3.forcePathStyle: true`.
3. Create a static-key dictionary secret with the server's access/secret keys (for the MinIO template: its `admin.username`/`admin.password`) and set `storage.s3.auth.secretName` to its name:

```bash
cpln secret create-dictionary --name my-docmost-s3-keys \
  --entry AWS_S3_ACCESS_KEY_ID=... --entry AWS_S3_SECRET_ACCESS_KEY=...
```

## Connecting

| Target | Address | Credentials |
|---|---|---|
| Public UI | the canonical endpoint — read `status.canonicalEndpoint` (below) | the `email` and `password` of the workspace owner secret |
| Internal (same GVC) | `http://{release}-docmost.{gvc}.cpln.local:3000` | account login |
| Health | readiness = `GET /api/health` (database and Redis up) AND `POST /api/workspace/public` succeeding (a workspace exists); liveness = `GET /api/health/live` | none |
| PostgreSQL (same GVC) | `{release}-postgres.{gvc}.cpln.local:5432` | the `username` / `password` / `database` keys of the secret named by `postgres.config.credentialsSecretName` |

The canonical `*.cpln.app` hostname appears under `status.canonicalEndpoint` (`cpln workload get {release}-docmost --gvc {gvc} -o yaml`).

## Rotating the database password

PostgreSQL keeps the password it was initialized with, and a running workload keeps the values it started with, so a rotation takes three steps in order:

1. Change it in the database: `ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD';` (`DB_USERNAME` is the secret's `username`; connect as that user from inside the GVC).
2. Update the secret: `cpln secret edit SECRET_NAME`.
3. Right away, redeploy Docmost: `cpln workload force-redeployment RELEASE_NAME-docmost --gvc GVC_NAME`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.

Connections the app already has open keep working after `ALTER ROLE`; new ones fail until its redeploy finishes, so redeploy right away and rotate in a quiet window.

## Rotating the Redis password

Redis keeps no password on disk: it takes the password from the secret each time it starts, and so does Docmost.

1. Update the secret: `cpln secret edit SECRET_NAME`, then check it with `cpln secret reveal SECRET_NAME -o yaml`.
2. Redeploy Redis, then Docmost: `cpln workload force-redeployment RELEASE_NAME-docmost-redis --gvc GVC_NAME` and `cpln workload force-redeployment RELEASE_NAME-docmost --gvc GVC_NAME`. Wait until `get-deployments` shows a higher version number for each, alone and ready.

Docmost cannot reach Redis between the two redeploys, so expect a short interruption and rotate in a quiet window.

## Upgrading from 3.0.0

3.1.0 moves the bundled PostgreSQL to template version 4.2.0 (from 4.1.0). Keep the same values file and secrets. With backups on, the backup job now verifies each upload and needs only write and read: to take delete away from it, replace its credential as in the postgres template's [Upgrading to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential) (AWS: the IAM policy's JSON; MinIO: a new writer user and secret; Google Cloud Storage: nothing to do). If you set `postgres.backup.image` yourself, use 19.2.0 or later.

## Upgrading from 2.0.0

Up to 2.0.0, the first person to open a new install created the workspace and became its owner, and the endpoint is public by default. 3.0.0 creates the workspace and its owner from a secret before Docmost serves any traffic.

1. **Create the workspace owner secret from [Prerequisites](#prerequisites) before you upgrade**, and set `admin.secretName` in your values. The upgrade waits for it if it does not exist.
2. **A release that already has a workspace keeps it, its owner and its members.** Docmost refuses to set up a second workspace, so the secret's values are not used, and no login changes. It must exist all the same.
3. **A release where nobody had set up the workspace yet** gets it from the secret on the upgrade.
4. **The upgrade can wait up to ~10 minutes** while the platform grants access to the new secret; the old version keeps serving meanwhile. If `RELEASE_NAME-docmost` has not moved to the new version after 5 minutes, run `cpln workload force-redeployment RELEASE_NAME-docmost --gvc GVC_NAME`.

## Upgrading from 1.x

New installs run PostgreSQL 19. A 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran), and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, Docmost cannot reach its database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Volume snapshots:** the upgrade turns on daily snapshots of the database and local attachment volumes, which 1.x never scheduled. To keep them off, set `postgres.volumeset.snapshots.schedule: ""` and `storage.local.volumeset.snapshots.schedule: ""`.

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

**Or move to PostgreSQL 19 side by side** (Docmost gets a new endpoint; editing pauses during the copy):

1. Install this version as a NEW release in the same GVC with the **same** `secrets.name` (its `APP_SECRET` signs sessions and share and invite links, so they keep working), the same `postgres.config.credentialsSecretName` (the copied database role keeps its password) and the same `storage` settings. With `storage.type: s3`, both releases read the same bucket and the copied database points at it. The new Docmost migrates an empty database; do not set up a workspace there.
2. With `storage.type: local` only, copy the attachments through your machine while the old Docmost still runs (do this in a quiet window: a file uploaded after this step is not copied):

   The files travel in 8 MB pieces, each checked against its checksum, because `cpln workload exec` can cut off long output without reporting an error. The old container needs free space in `/tmp` for one compressed copy of the files. `lost+found` belongs to root and holds no attachments, so it stays behind, and `--strip-components=1` leaves the new volume's root directory, which belongs to root, as it is.

   ```bash
   OLD=OLD_RELEASE-docmost NEW=NEW_RELEASE-docmost GVC=GVC_NAME C=docmost
   # pack the files in the old container, split them, and list each piece's checksum
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c \
     'cd /app/data/storage && tar czf /tmp/copy.tgz --exclude=./lost+found . && cd /tmp && split -b 8m copy.tgz copypart. && rm copy.tgz && md5sum copypart.*; sleep 3' > copyparts.md5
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
     'cd /tmp && md5sum -c copyparts.md5 && cat copypart.* | tar xzf - --strip-components=1 -C /app/data/storage && rm -f /tmp/copypart.* /tmp/copyparts.md5; sleep 3'
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c 'rm -f /tmp/copypart.* /tmp/copyparts.md5'
   ```

   If `md5sum -c` reports a piece as `FAILED`, nothing was unpacked: delete that piece from `./copyparts`, then run the fetch loop and the last three commands again.

3. Stop both Docmost workloads, so nothing writes to either database (the databases and Redis keep running): `cpln workload stop OLD_RELEASE-docmost --gvc GVC_NAME` and `cpln workload stop NEW_RELEASE-docmost --gvc GVC_NAME`.
4. Replace the new release's database with the old one, from inside the new PostgreSQL container. The PostgreSQL 19 `pg_dump` reads the old server, `--clean --if-exists` first drops the objects both databases have (objects only the new database has stay), and `ON_ERROR_STOP` stops the copy at the first error instead of loading duplicate rows (if it stops on `cannot drop ... because other objects depend on it`, drop those objects in the new database and run it again). The dump also recreates the `pg_trgm` and `unaccent` extensions Docmost's search uses:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

5. Empty the new release's Redis, which still holds queue and collaboration state from the empty install, then start Docmost:

   ```bash
   cpln workload exec NEW_RELEASE-docmost-redis --gvc GVC_NAME --container redis -- \
     sh -c 'redis-cli -a "$REDIS_PASSWORD" --no-auth-warning FLUSHALL'
   cpln workload start NEW_RELEASE-docmost --gvc GVC_NAME
   ```

6. Sign in with your existing account and check your spaces, pages and an attachment. Point `docmost.appUrl` or your custom domain at the new release (email, invite and share links use it), then uninstall the old release (this deletes its volumes; an S3 bucket is not touched).

## Upgrading from 1.1.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the `postgres` template requires on its own. Carrying the old key forward fails the render.

1.1.0 created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Docmost loses its database connection:

```bash
cpln secret reveal my-docmost-db-credentials -o yaml   # default name: use your credentialsSecretName if you changed it
cpln secret create-dictionary --name RELEASE_NAME-docmost-db \
  --entry username='YOUR_CURRENT_USERNAME' --entry password='YOUR_CURRENT_PASSWORD' --entry database='YOUR_CURRENT_DATABASE'
```

Then upgrade with `postgres.config.credentialsSecretName` set to that name, and `postgres.credentials` removed. Your current values are also in `postgres.credentials` of the 1.1.0 release.

`redis.auth.password` was removed too: the Redis password is now a prerequisite secret. 1.1.0 kept it in `RELEASE_NAME-docmost-creds` (key `redisPassword`), which this upgrade also deletes. Create a secret under a different name holding the **current** password:

```bash
cpln secret reveal RELEASE_NAME-docmost-creds -o yaml   # redisPassword is the CURRENT Redis password
cpln secret create-dictionary --name RELEASE_NAME-docmost-redis \
  --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Then set `redis.credentialsSecretName` to that name and remove `redis.auth`. The current password is also in `redis.auth.password` of the 1.1.0 release.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so Docmost loses its database for a couple of minutes; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.0.0

`postgres.config.username/password/database` were removed. Put the values your database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. Then move the Redis password as described in [Upgrading from 1.1.0](#upgrading-from-110) (1.0.0 kept it in the same `RELEASE_NAME-docmost-creds` secret).

## Backing up the bundled database

The bundled PostgreSQL is the `postgres` template, so **every backup option that template has is
already available here** — there is nothing extra to install and no separate release to manage.
It is off by default:

```yaml
postgres:
  backup:
    enabled: true
    schedule: "0 2 * * *"      # daily at 02:00 UTC
    provider: aws              # aws | gcp | minio
    aws:
      bucket: my-postgres-bucket
      region: us-east-1
      cloudAccountName: my-s3-cloud-account
      policyName: my-postgres-backup-policy   # IAM policy: write + read, no delete
      prefix: postgres/backups
```

Enabling it adds one `cron` workload that runs `pg_dumpall` and uploads a gzipped dump. Its default image (`postgres-backup:19.2.0`) also backs up a server pinned to PostgreSQL 18. The
bundled database's identity picks up the bucket-scoped policy automatically.

For the bucket, cloud account and IAM policy setup — including the exact policy JSON per
provider — follow the Storage setup section of the [`postgres` template README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md). To delete old backups, use that template's retention cleanup (`postgres.backup.retention`, AWS S3 and MinIO) or a lifecycle rule on the bucket (its Backup retention section).

**Restore only from a verified backup:** the job checks each upload and then writes
`<backup>.sql.gz.manifest.json` next to it. A dump without a manifest is a failed run, or predates
verified backups.

## Important Notes

- **All four prerequisite secrets must exist before install or upgrade** — a missing `secrets.name`, workspace owner, database credentials or Redis password secret wedges the deployment with zero log lines; see Prerequisites for the diagnostic.
- **Rotating the database password needs `ALTER ROLE` plus a forced redeployment of Docmost** (not the database) — see [Rotating the database password](#rotating-the-database-password). Rotating the Redis password needs a forced redeployment of Redis and Docmost — see [Rotating the Redis password](#rotating-the-redis-password).
- **`APP_SECRET` is write-once** — rotating it logs out every user and invalidates outstanding invite/share links; stored documents are unaffected.
- **A rejected workspace owner secret keeps Docmost from ever becoming ready** — the log line `[docmost-setup] Docmost refused the values in the admin secret` gives the reason (a password under 8 characters, for one). Fix the secret, then run `cpln workload force-redeployment RELEASE_NAME-docmost --gvc GVC_NAME`.
- **The workspace owner secret is read only while no workspace exists** — change the owner's password in Docmost; editing the secret afterwards changes no login.
- **`replicas > 1` requires `storage.type: s3`** — local attachments live on per-replica volumes and would 404 across replicas; the chart refuses to render otherwise.
- **With SMTP off, member invites cannot be delivered** — the production image sends no mail and logs no invite links. Configure `smtp.*` before inviting members; the solo/first-admin experience works fine without it.
- **Uninstalling deletes your pages and local attachments** — documents live in the Postgres volumeset and local attachments in the storage volumeset, and `cpln helm uninstall` deletes both (each takes a final snapshot first; an S3 bucket is not touched). They survive restarts and upgrades of the same release; to keep data across a reinstall, back it up first.

## Links

- [Docmost docs](https://docmost.com/docs/)
- [Self-hosting environment variables](https://docmost.com/docs/self-hosting/environment-variables)
- [File storage (S3) configuration](https://docmost.com/docs/self-hosting/configuration#file-storage)
- [Email configuration](https://docmost.com/docs/self-hosting/configuration#email)
- [GitHub](https://github.com/docmost/docmost)
