# Twenty

> **Upgrading from 4.1.0 or earlier:** Twenty moves from v2.26 to v2.74 and upgrades its database on first boot,
> one way. Back up the database first — see [Upgrading from 4.1.0](#upgrading-from-410).
>
> **Upgrading from 3.x:** in HA mode the database members and etcd stop accepting connections from outside the
> release, and Patroni's REST API needs a password for changes — see [Upgrading from 3.x](#upgrading-from-3x).
>
> **Upgrading from 2.x:** 3.0.0 installs private. To keep a public release public, add `publicAccess.enabled: true`
> to your values file and keep it there (with your `twenty.serverUrl`) — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** the single-instance database (the default) needs `postgres.image: postgres:18` in
> your values; an HA database upgrades in place and keeps PostgreSQL 17 — see [Upgrading from 1.x](#upgrading-from-1x).
> From 1.3.x, also create the database and Redis secrets first — see [Upgrading from 1.3.x](#upgrading-from-13x).

[Twenty](https://twenty.com) is an open-source CRM — customizable objects, pipelines, views and workflows, with a REST and GraphQL API. This template deploys the Twenty server, its background worker, a bundled Redis job queue, and a PostgreSQL database (single-instance by default, or highly available). It installs private: you claim the first workspace over `cpln port-forward`, then turn on the HTTPS endpoint (see [First run](#first-run)).

## Architecture

- **Twenty server** — one image serving the React front end and the NestJS API on HTTP `:3000`; scales horizontally via `twenty.replicas`.
- **Background worker** — the same image running `yarn worker:prod`; always exactly one replica (it registers cron jobs, and owns boot migrations when `twenty.replicas > 1`).
- **Redis** — bundled single node with AOF persistence and `maxmemory-policy noeviction`, for BullMQ job queues and cache.
- **PostgreSQL** — the `postgres` template (single instance, PostgreSQL 19) by default, or the `postgres-highly-available` template (3 Patroni replicas, 3 etcd replicas, HAProxy leader endpoint; PostgreSQL 18 for new clusters) as an opt-in, whose members and etcd accept connections only from the release's own database workloads; Twenty and its worker connect through HAProxy. Twenty keeps its data in one database, in the `core` and `public` schemas plus one `workspace_…` schema per workspace. The single-instance database has a boot guard that refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Volume sets** — Redis AOF at `/data`; local attachment storage at `/app/packages/twenty-server/.local-storage` (*only* in `storage.type: local`).
- **Identity + policy** — one identity shared by the three workloads, granted `reveal` on exactly the secrets they mount.
- **Secrets** — template-created secrets for the server and worker start scripts; the app key, the database credentials, the Redis password and any S3 static keys come from secrets you create.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. The bundled PostgreSQL initializes from it and Twenty connects with it, in either database mode.
- **Redis credentials secret** (dictionary) — *not created by this template*; you create it before install. Redis requires its password and the server and worker connect with it.

## Prerequisites

**Three secrets must exist BEFORE you install.** They hold credentials, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

- **Database credentials** — a dictionary secret; the bundled PostgreSQL initializes with these and Twenty connects with them:

  ```bash
  cpln secret create-dictionary --name my-twenty-db-credentials \
    --entry username=twenty \
    --entry password="$(openssl rand -hex 24)" \
    --entry database=twenty
  ```

  Set its name in the key of the database mode you use: `postgres.config.credentialsSecretName` (single-instance, the default) or `postgresHA.config.credentialsSecretName` (HA). Use only letters, digits, `-` and `_` in all three values — Twenty puts them in its database connection URL, and other characters break it (the `openssl rand -hex` password above is safe). Secret names are org-wide, so give each twenty release its own secret. PostgreSQL reads the secret only when its data is first initialized — see [Rotating the database password](#rotating-the-database-password).

- **Redis password** — a dictionary secret; the bundled Redis requires it and the server and worker connect with it:

  ```bash
  cpln secret create-dictionary --name my-twenty-redis \
    --entry password="$(openssl rand -hex 24)"
  ```

  Set its name in `redis.credentialsSecretName`. Use only letters, digits, `-` and `_`: Twenty receives the password inside its `REDIS_URL`, unencoded. Give each twenty release its own secret. To change it later, see [Rotating the Redis password](#rotating-the-redis-password).

- **An opaque secret holding the app key.** Twenty uses it as both `APP_SECRET` and `ENCRYPTION_KEY` (at-rest encryption of OAuth tokens, TOTP secrets and app variables). Reference it with `secrets.name`.

  ```bash
  printf '%s' "$(openssl rand -base64 32)" | \
    cpln secret create-opaque --name my-twenty-app-secret --encoding plain --file -
  ```

- **(Only for S3 attachment storage)** a bucket on AWS S3 (keyless via a cloud account + IAM policy — static keys are not accepted for AWS) or a MinIO/S3-compatible server with a static-key dictionary secret — see Storage setup.
- **(Only during a key rotation)** a second opaque secret holding the *previous* app key, referenced via `secrets.fallbackName`.
- **(Only for database backups)** a bucket on AWS S3, Google Cloud Storage or a MinIO/S3-compatible server, plus a Control Plane cloud account — see Storage setup.

**If any of these secrets does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the containers never start, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-twenty --gvc GVC_NAME -o yaml` — for the Redis secret, also `RELEASE_NAME-twenty-redis` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own, but Twenty can take up to about 12 minutes to serve again — poll rather than giving up — or skip the wait with `cpln workload force-redeployment`.

## Configuration

### Twenty server

```yaml
twenty:
  # One image serves the React front end and the NestJS API on :3000.
  # Docker tag keeps the leading "v"; Chart appVersion drops it.
  image: twentycrm/twenty:v2.74.0
  # Stateless web tier. >1 REQUIRES storage.type: s3 and moves boot migrations
  # to the worker (they must run in exactly one container).
  replicas: 1
  # Base URL browsers use; MUST match it or the UI cannot reach the API. Empty =
  # http://localhost:3000 while private (cpln port-forward ... 3000:3000), the
  # canonical endpoint once public. Set WITH https:// only for a custom domain.
  serverUrl: ""
  # Postgres connections per pool, per process. Raise replicas and this together
  # with care — the database has a finite connection limit.
  dbPoolMaxConnections: 10
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi   # headroom for first-boot migrations and upgrade backfills
```

### Background worker

```yaml
# Same image, `yarn worker:prod`. Always exactly one replica: it owns cron
# registration, and boot migrations when twenty.replicas > 1.
worker:
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi
```

### App key secret

```yaml
secrets:
  name: my-twenty-app-secret
  # Optional: opaque secret holding the PREVIOUS key, only during a rotation
  # (e.g. my-twenty-app-secret-old). Empty = no fallback.
  fallbackName: ""
```

### Attachment storage

```yaml
storage:
  type: local                 # local | s3  (s3 required for twenty.replicas > 1)
  local:
    volumeset:
      capacity: 10            # GiB (minimum 10); mounted at /app/packages/twenty-server/.local-storage
  s3:
    bucket: my-twenty-bucket
    region: us-east-1
    endpoint: ""              # set for S3-compatible servers (e.g. http://my-minio:9000)
    cloudAccountName: my-s3-cloud-account
    policyName: my-twenty-s3-policy
    auth:
      secretName: ""          # static-key dictionary secret; S3-compatible endpoints only
```

### Access

```yaml
publicAccess:
  enabled: false              # true = HTTPS UI + API on the auto *.cpln.app endpoint; claim the workspace first (First run)
internalAccess:
  type: same-gvc              # none | same-gvc | same-org | workload-list
  workloads: []               # used only with workload-list
```

### Redis

```yaml
redis:
  image: redis:8.10.0
  credentialsSecretName: my-twenty-redis   # PREREQUISITE dictionary secret (key: password; letters/digits/-/_ only) — must exist BEFORE install
  resources:
    minCpu: 100m
    maxCpu: 400m
    minMemory: 256Mi
    maxMemory: 512Mi
  volumeset:
    capacity: 10              # GiB (minimum 10); AOF at /data
```

### Database — single instance (default)

```yaml
postgres:
  enabled: true
  image: postgres:19          # new installs; a release upgraded from 1.x keeps postgres:18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-twenty-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 1Gi
  volumeset:
    capacity: 10              # GiB (minimum 10)
  backup:
    enabled: false            # see Storage setup; provider: aws | gcp | minio
```

### Database — highly available (opt-in)

Set `postgres.enabled: false` and `postgresHA.enabled: true`. Exactly one database must be enabled.

```yaml
postgresHA:
  enabled: false
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters (bundles 14-18); tags 0.1-0.7 are refused
  config:
    credentialsSecretName: my-twenty-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3                 # new clusters PostgreSQL 18; a 1.x cluster stays on 17
  resources:
    minCpu: 500m
    maxCpu: 1000m
    minMemory: 1Gi
    maxMemory: 2Gi
  volumeset:
    capacity: 10              # GiB per replica (minimum 10)
  backup:
    enabled: false            # see Storage setup; mode: logical | wal-g, provider: aws | gcp | minio
```

## Storage setup

Needed for `storage.type: s3` (required when `twenty.replicas > 1`) and for database backups. The default install — local attachments, backups off — needs none of it.

### AWS S3 (keyless, preferred)

1. Create your bucket. Set `storage.s3.bucket` and `storage.s3.region`.
2. If you do not have a Cloud Account, follow [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `storage.s3.cloudAccountName`.
3. Create an AWS IAM policy with the JSON below (replace `YOUR_BUCKET_NAME` with your `storage.s3.bucket` value) and set `storage.s3.policyName` to its name:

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

4. Leave `storage.s3.auth.secretName` empty — the workload identity authenticates through the cloud account with no static keys. (AWS S3 is keyless-only here: the chart rejects static keys unless an S3-compatible `endpoint` is set.)

### MinIO / S3-compatible (static keys)

1. Create the bucket on your server (for the in-catalog `minio` template in the same GVC: `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`).
2. Set `storage.s3.endpoint` to the S3 API address, with scheme and port.
3. Create a static-key dictionary secret with the server's access/secret keys (for the MinIO template: its `admin.username` / `admin.password`) and set `storage.s3.auth.secretName` to its name:

```bash
cpln secret create-dictionary --name my-twenty-s3-keys \
  --entry STORAGE_S3_ACCESS_KEY_ID=... --entry STORAGE_S3_SECRET_ACCESS_KEY=...
```

### Database backups (AWS S3 and MinIO)

Scheduled database backups are configured on whichever database path you enabled — `postgres.backup.*` (single instance) or `postgresHA.backup.*` (highly available). They are off by default.

**AWS S3** — create the bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account), and an IAM policy scoped to that bucket, then set `…backup.enabled: true`, `…backup.provider: aws`, and `…backup.aws.{bucket,region,cloudAccountName,policyName}`. The backup identity carries only this policy. On the single-instance path the backup job only writes and reads back what it uploaded, so it needs just `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::YOUR_BUCKET_NAME/PREFIX/*`, with no delete (the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3) has the JSON). The HA path needs the full action list below (replace `YOUR_BUCKET_NAME` with the backup bucket):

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

**MinIO / S3-compatible** — set `…backup.provider: minio` and `…backup.minio.{endpoint,bucket}`; no cloud account is involved because keys authenticate directly. The two database paths take those keys differently:

- **Single instance** — create a dictionary secret with the keys of a MinIO user that can write and read under the prefix but not list or delete ([postgres README, MinIO](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#minio--s3-compatible)), and name it in `postgres.backup.minio.credentialsSecretName`:

  ```bash
  cpln secret create-dictionary --name my-twenty-minio-credentials \
    --entry accessKey=ACCESS_KEY \
    --entry secretKey=SECRET_KEY
  ```
- **Highly available** — set `postgresHA.backup.minio.credentialsSecretName` to a dictionary secret of the same form.

The backing database template's own README carries the full per-provider walkthrough.

### Google Cloud Storage (database backups only)

1. Create the bucket and set `postgres.backup.gcp.bucket` (or `postgresHA.backup.gcp.bucket`).
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for GCP and set `…backup.gcp.cloudAccountName`.
3. Grant that account's service account the **Storage Admin** role (`roles/storage.admin`), so Control Plane can bind the workload identity to the bucket. The template binds the identity to exactly that bucket: Storage Object Creator and Storage Object Viewer on the single-instance path, `roles/storage.objectAdmin` on the HA path.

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

| What | Where |
|---|---|
| Web UI + REST + GraphQL (private, the default) | `http://localhost:3000` while `cpln port-forward RELEASE_NAME-twenty 3000:3000 --gvc GVC_NAME` runs |
| Web UI + REST + GraphQL (`publicAccess.enabled: true`) | the workload's canonical `cpln.app` HTTPS endpoint — read it from `status.canonicalEndpoint` in `cpln workload get RELEASE_NAME-twenty --gvc GVC_NAME -o yaml` |
| Health check | `GET /healthz` on the same endpoint |
| From another workload in the GVC | `http://RELEASE_NAME-twenty.GVC_NAME.cpln.local:3000` |
| Redis (internal only) | `RELEASE_NAME-twenty-redis.GVC_NAME.cpln.local:6379`, `password` key of the secret named by `redis.credentialsSecretName` |
| Database (internal only) | `RELEASE_NAME-postgres.GVC_NAME.cpln.local:5432`, or `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` in HA mode |
| Database credentials | `username` / `password` / `database` keys of the secret named by `postgres.config.credentialsSecretName` (HA mode: `postgresHA.config.credentialsSecretName`) — `cpln secret reveal SECRET_NAME -o yaml` |
| First login | no seeded account: you sign up in the step below |

### First run

Twenty has no seeded account. The first person to sign up creates the only workspace and becomes its admin; after that, sign-up is closed and people join by invitation. The template therefore installs private, and you claim the workspace before anyone else can reach it:

1. Wait until `cpln workload get-deployments RELEASE_NAME-twenty --gvc GVC_NAME` shows `ready: true`.
2. Forward local port **3000** (the web app calls `http://localhost:3000`, so another local port does not work):

   ```bash
   cpln port-forward RELEASE_NAME-twenty 3000:3000 --gvc GVC_NAME
   ```

3. Open `http://localhost:3000`, sign up, and finish the workspace setup. If the page stalls, restart the port-forward, or fully quit and reopen the browser.
4. To serve Twenty publicly, add `publicAccess.enabled: true` to your values file and upgrade. Keep it in that file for every later upgrade: `cpln helm upgrade` does not reuse the installed values, and the default (`false`) closes the endpoint again. Leave `twenty.serverUrl` empty and Twenty moves to the canonical endpoint; for a custom domain, set it in the same file, with `https://`:

   ```yaml
   publicAccess:
     enabled: true
   ```

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml
   ```

5. The endpoint opens within 30 seconds to about 10 minutes. Read it from `status.canonicalEndpoint` (see the table above) and sign in with the same email and password.

To keep Twenty private, skip steps 4 and 5 and use the port-forward whenever you need the web app.

## Rotating the database password

PostgreSQL keeps the password it was initialized with, and a running workload keeps the values it started with, so a rotation takes three steps in order (single-instance; in HA mode follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) instead):

1. Change it in the database: `ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD';` (connected as that user, from inside the GVC; letters, digits, `-` and `_` only).
2. Update the secret: `cpln secret edit SECRET_NAME`.
3. Right away, redeploy Twenty: `cpln workload force-redeployment RELEASE_NAME-twenty-worker --gvc GVC_NAME`, then `RELEASE_NAME-twenty`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.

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

Then force-redeploy `RELEASE_NAME-twenty-worker`, then `RELEASE_NAME-twenty`, which keep the old password until they restart. The database itself drops connections for roughly 10–60 s at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes (several minutes in all), so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Rotating the Redis password

Redis keeps no password on disk: it takes the password from the secret each time it starts, and the server and worker do the same. So rotation is the secret and then the restarts:

1. Update the secret: `cpln secret edit SECRET_NAME` (letters, digits, `-` and `_` only), and check the new value with `cpln secret reveal SECRET_NAME -o yaml`.
2. Redeploy Redis, the worker and the server together: `cpln workload force-redeployment RELEASE_NAME-twenty-redis --gvc GVC_NAME`, then the same for `RELEASE_NAME-twenty-worker` and `RELEASE_NAME-twenty`. None of them picks up the change without its redeploy.

Expect a short interruption: until all three have restarted, Redis and the app hold different passwords, so queued jobs wait and the server cannot reach its cache.

## Upgrading from 4.1.0

4.2.0 moves Twenty from v2.26.1 to v2.74.0, which carries upstream's security fixes since v2.26 (among them an unauthenticated workspace takeover through approved-domain auto-join, brute force of two-factor codes, and a bypass of the private-network block on outbound requests). Values, secrets, endpoints and the bundled databases are unchanged. What changes:

- **The first boot upgrades the database in place, in one step.** Twenty supports a direct jump from v1.23 or later, so no intermediate version is needed. The server is not ready until the upgrade finishes (with `twenty.replicas` above 1, the worker runs it while the servers may answer with errors). The change is one-way: v2.26 cannot run on the upgraded database, so the way back is the backup below, not the old image.
- **Everyone signs in again once.** The web app now keeps its session in a cookie instead of browser storage.
- **Single sign-on to a private network is blocked unless you allow it.** Twenty already refused webhooks, workflow HTTP requests and mail connections to private network addresses; v2.74 applies the same block to OIDC/SAML identity providers. If your identity provider, mail server or webhook receiver runs inside your GVC or private network, add its hostname to `OUTBOUND_HTTP_ALLOWED_INTERNAL_HOSTS` in *Settings → Admin Panel → Configuration Variables* (comma-separated, exact hostnames). Do it before you upgrade if sign-in depends on it.

**1. Back up the database.** Single-instance (the default): take a snapshot of the database volume, and wait until `snapshot get` lists it as ready:

```bash
cpln volumeset snapshot create RELEASE_NAME-pg-vs --gvc GVC_NAME --snapshot-name before-twenty-4-2-0
cpln volumeset snapshot get RELEASE_NAME-pg-vs --gvc GVC_NAME
```

Highly available: run a logical backup with `postgresHA.backup` (see [Database backups](#database-backups-aws-s3-and-minio)) and check that its object is larger than a few bytes.

**2. Upgrade**, with your values file as for every upgrade:

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml
```

**3. Check the result.** Once `RELEASE_NAME-twenty` is ready, the upgrade status must show the instance up to date and no workspace behind or failed:

```bash
cpln workload exec RELEASE_NAME-twenty --gvc GVC_NAME --container twenty -- sh -c \
  'cd /app/packages/twenty-server && yarn command:prod upgrade:status --failed-only'
```

The first pass of this upgrade can leave a workspace failed; the container that runs the upgrade (the server, or the worker when `twenty.replicas` is above 1) checks this status itself and runs the upgrade again, up to twice, before it starts. If a workspace is still failed, restart that container (`cpln workload force-redeployment RELEASE_NAME-twenty --gvc GVC_NAME`, or `RELEASE_NAME-twenty-worker` when `twenty.replicas` is above 1): the upgrade resumes where it stopped.

**To roll back to 4.1.0**, put the database back as it was before the upgrade, then return the release to its previous revision:

1. Stop Twenty: `cpln workload stop RELEASE_NAME-twenty --gvc GVC_NAME` and `cpln workload stop RELEASE_NAME-twenty-worker --gvc GVC_NAME`.
2. Restore the database. Single-instance: restore the snapshot (PostgreSQL restarts onto it by itself; LOCATION is your GVC's location, for example `aws-us-east-1`):

   ```bash
   cpln volumeset snapshot restore RELEASE_NAME-pg-vs --gvc GVC_NAME --snapshot-name before-twenty-4-2-0 --location LOCATION --volume-index 0
   ```

   Highly available: drop the Twenty database, then restore your backup as in [Restoring Backup](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#restoring-backup) in the `postgres-highly-available` README (the dump creates the database again). USERNAME and DATABASE are the `username` and `database` keys of your database credentials secret:

   ```bash
   cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --container patroni-postgres -- bash -c \
     'psql -h RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local -U USERNAME -d postgres -c "DROP DATABASE \"DATABASE\" WITH (FORCE)"'
   ```

3. Empty the Redis cache, so nothing cached by v2.74 survives: `cpln workload exec RELEASE_NAME-twenty-redis --gvc GVC_NAME --container redis -- sh -c 'redis-cli -a "$REDIS_PASSWORD" --no-auth-warning FLUSHALL'`.
4. Return the release to its 4.1.0 revision (the last revision before the upgrade in `cpln helm history RELEASE_NAME --gvc GVC_NAME`); this starts Twenty again:

   ```bash
   cpln helm rollback RELEASE_NAME REVISION --gvc GVC_NAME
   ```

Records created after the backup are lost.

## Upgrading from 3.x

4.0.0 moves the bundled databases to `postgres-highly-available` 4.0.0 and `postgres` 4.2.0. Twenty itself, its values and its data are unchanged.

**HA mode (`postgresHA.enabled: true`)** upgrades in place: same data, credentials and endpoint, and the members restart one after another, so writes pause briefly while the leader changes. The members and etcd then accept connections only from this release's own database workloads, so anything else that connected to a member (`replica-N.RELEASE_NAME-postgres-ha…:5432`) or to etcd directly stops working: point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you upgrade. Twenty and its worker already connect through that endpoint. Changes through Patroni's REST API on port 8008 now need user `patroni` and the database `password`: use `patronictl`, as in [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A firewall change takes from about 30 seconds to 10 minutes to apply everywhere.

**Single-instance mode (the default)** with backups on: backups keep working with the credential you have. The backup job no longer needs delete or list, so you can tighten it: on AWS, replace the policy named in `postgres.backup.aws.policyName` with the write-and-read policy in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3); on MinIO, put a write-and-read user's keys in a NEW secret and set `postgres.backup.minio.credentialsSecretName` to it; on GCS nothing (the chart now grants Storage Object Creator and Viewer instead of Storage Object Admin). If your values set `postgres.backup.image`, use `postgres-backup:19.2.0` or later, which verifies each upload.

## Upgrading from 2.x

3.0.0 changes one default: `publicAccess.enabled` is now `false` (2.x: `true`). `cpln helm upgrade` does not reuse the installed values, so what you pass decides the access:

- **Your 2.x release is public (the 2.x default):** add `publicAccess.enabled: true` to your values file, keep it there for every later upgrade, and keep `twenty.serverUrl` if you set one. The release then renders the same workloads as 2.1.0. Without it, the upgrade closes the public endpoint and the web app moves to `http://localhost:3000`; add it and upgrade again to reopen the endpoint. The Console upgrade wizard keeps the access the release was installed with.
- **Your 2.x release is private, with `twenty.serverUrl` empty:** Twenty now uses `http://localhost:3000` (the port-forward address) as its base URL instead of `http://RELEASE_NAME-twenty.GVC_NAME.cpln.local:3000`, so the web app works over `cpln port-forward`. The links Twenty generates (file downloads, uploads, the API docs) now start with that address. If a workload in the GVC uses those links, set `twenty.serverUrl: http://RELEASE_NAME-twenty.GVC_NAME.cpln.local:3000`.

The workspace, accounts and data are not touched.

## Upgrading from 2.0.0 or earlier

The database volumes (and, in highly available mode, the etcd volumes) get a daily snapshot, kept 7 days. To keep them off, set `postgres.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgresHA.etcd.volumeset.snapshots.schedule: ""`.

## Upgrading from 1.x

New single-instance databases (the default) run PostgreSQL 19 and new HA clusters PostgreSQL 18. A single-instance release from 1.x keeps PostgreSQL 18 only with `postgres.image: postgres:18` in its values; without it the database refuses to start and leaves the data untouched. An existing HA cluster keeps PostgreSQL 17 with no action.

**Highly available database (`postgresHA.enabled: true`):** this version moves to the `postgres-highly-available` 3.0.0 template (4.0.0 from this version; also read [Upgrading from 3.x](#upgrading-from-3x)). New clusters run PostgreSQL 18; an existing cluster keeps PostgreSQL 17 in place, because the new image (`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so writes pause briefly while the leader changes. Twenty reconnects by itself.
- If your values set `postgresHA.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster running); tags `0.1` to `0.7` are refused at render.
- The default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and 18 clusters, and the backup job gets 512Mi of memory.
- The backup identity no longer carries `aws::ReadOnlyAccess`. With AWS backups, **update your IAM policy to the action list in [Database backups](#database-backups-aws-s3-and-minio) before upgrading.**

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new Twenty release (same app key and database secret) in place of the second database release, and the old release's `-twenty` and `-twenty-worker` workloads stopped during the copy. Attachments move as in step 2 below.

**Single-instance database (`postgres.enabled: true`, the default):** new installs run PostgreSQL 19. A 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran), and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, Twenty waits for its database (`twenty: waiting for Postgres`), and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run.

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

**Or move to PostgreSQL 19 side by side** (Twenty gets a new endpoint, and the CRM is down during the copy):

1. Install this version as a NEW release in the same GVC with the **same** `secrets.name` (the app key decrypts the OAuth tokens, two-factor secrets and app variables stored in the database) and the same `postgres.config.credentialsSecretName` (the copied database role keeps its password). With `storage.type: s3`, use the same `storage.s3` settings: the attachments stay in the bucket, and the copied database points at them. Do not sign up in the new release.
2. With `storage.type: local` only, copy the attachments through your machine while the old Twenty still runs (do this in a quiet window: a file uploaded after this step is not copied):

   The files travel in 8 MB pieces, each checked against its checksum, because `cpln workload exec` can cut off long output without reporting an error. The old container needs free space in `/tmp` for one compressed copy of the files.

   ```bash
   OLD=OLD_RELEASE-twenty NEW=NEW_RELEASE-twenty GVC=GVC_NAME C=twenty
   # pack the files in the old container, split them, and list each piece's checksum
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c \
     'cd /app/packages/twenty-server/.local-storage && tar czf /tmp/copy.tgz --exclude=./.accesslog --exclude=./.config --exclude=./.stats . && cd /tmp && split -b 8m copy.tgz copypart. && rm copy.tgz && md5sum copypart.*; sleep 3' > copyparts.md5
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
     'cd /tmp && md5sum -c copyparts.md5 && cat copypart.* | tar xzf - -C /app/packages/twenty-server/.local-storage && rm -f /tmp/copypart.* /tmp/copyparts.md5; sleep 3'
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c 'rm -f /tmp/copypart.* /tmp/copyparts.md5'
   ```

   If `md5sum -c` reports a piece as `FAILED`, nothing was unpacked: delete that piece from `./copyparts`, then run the fetch loop and the last three commands again.

3. Stop the old Twenty, so nothing writes to its database: `cpln workload stop OLD_RELEASE-twenty --gvc GVC_NAME` and `cpln workload stop OLD_RELEASE-twenty-worker --gvc GVC_NAME`.
4. Stop the new release's Twenty too (`cpln workload stop NEW_RELEASE-twenty --gvc GVC_NAME` and `cpln workload stop NEW_RELEASE-twenty-worker --gvc GVC_NAME`), then replace its empty database with a copy of the old one, from inside the new PostgreSQL container. The dump carries every schema (`core`, `public` and each `workspace_…`) and the extensions Twenty uses:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'export PGPASSWORD="$POSTGRES_PASSWORD"
      psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DROP DATABASE \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\"" &&
      pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" |
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

   Then empty the new release's Redis cache, so nothing cached from the empty database survives: `cpln workload exec NEW_RELEASE-twenty-redis --gvc GVC_NAME --container redis -- sh -c 'redis-cli -a "$REDIS_PASSWORD" --no-auth-warning FLUSHALL'`.

5. Start the new worker, then the server (`cpln workload start NEW_RELEASE-twenty-worker --gvc GVC_NAME`, then `cpln workload start NEW_RELEASE-twenty --gvc GVC_NAME`), sign in with your existing account, and check your records and an attachment.
6. Move your custom domain (and `twenty.serverUrl`) to the new release, and update the redirect URLs of any Google or Microsoft app you connected for sign-in or email sync. Then uninstall the old release (this deletes its volumes; an S3 bucket is not touched).

## Upgrading from 1.4.0 or earlier (HA mode)

1.4.1 runs the highly available database (`postgresHA`) on `controlplanecorporation/patroni-postgres:0.8`, which carries pgvector 0.8.7 (CVE-2026-103484); earlier versions ran `0.7`. The fix takes effect when the upgrade restarts the Patroni members, and existing data needs nothing. Nothing limits that rollout, so expect a brief interruption of writes while the leader changes. Twenty itself restarts as on any upgrade, and its worker and bundled Redis restart with it; with a single Twenty server replica (the default) that is the longer interruption, because the old replica stops before the new one serves, and writes fail while Redis restarts. Upgrade in a quiet window. Twenty does not use the `vector` extension; if you created it yourself in a database, `\dx` keeps reporting the old version until you run `ALTER EXTENSION vector UPDATE;` there. If you set `postgresHA.image` in your values, set it to the `0.9` tag: tags `0.1` to `0.7` are refused at render. 1.4.1 left single-instance installs (`postgres`) unchanged; for 2.0.0 see [Upgrading from 1.x](#upgrading-from-1x).

## Upgrading from 1.3.x

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the database templates require on their own. `redis.auth.password` was removed the same way: the Redis password is now a prerequisite secret named by `redis.credentialsSecretName`. Carrying either old key forward fails the render.

1.3.x created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Twenty loses its database connection. `OLD_SECRET_NAME` is the `credentialsSecretName` of the mode you use (default `my-twenty-db-credentials`):

```bash
cpln secret reveal OLD_SECRET_NAME -o yaml   # the CURRENT values, until the upgrade deletes this secret
cpln secret create-dictionary --name RELEASE_NAME-postgres-credentials \
  --entry username='YOUR_CURRENT_USERNAME' --entry password='YOUR_CURRENT_PASSWORD' --entry database='YOUR_CURRENT_DATABASE'
```

1.3.x also kept the Redis password in a secret it created, `RELEASE_NAME-twenty-creds` (key `redisPassword`), which this upgrade deletes too. Create the Redis secret under a different name, holding the **current** Redis password:

```bash
cpln secret reveal RELEASE_NAME-twenty-creds -o yaml   # redisPassword is the CURRENT Redis password
cpln secret create-dictionary --name RELEASE_NAME-twenty-redis \
  --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Then upgrade with `postgres.config.credentialsSecretName` (single-instance mode) or `postgresHA.config.credentialsSecretName` (HA mode) set to the database secret's name, `redis.credentialsSecretName` set to the Redis secret's name, and `postgres.credentials` and `redis.auth` removed. Your current values are also in `postgres.credentials` and `redis.auth.password` of the 1.3.x release.

The upgrade restarts the bundled PostgreSQL and Redis too (they now read the new secrets), so Twenty loses its database for up to about 3 minutes and Redis briefly; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.0.x

`postgres.config.username/password/database` were removed. Put the values your single-instance database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. `postgres.backup.minio.accessKey`/`secretKey` moved to a dictionary secret you create, named by `postgres.backup.minio.credentialsSecretName` (see Storage setup).

## Upgrading from 1.1.x (highly available path)

`postgresHA.postgres.username/password/database` were removed in 1.2.0 (postgres-highly-available 2.5.0). Put those three values **unchanged** into the database credentials secret under [Prerequisites](#prerequisites), set `postgresHA.config.credentialsSecretName` to its name, and delete the `postgresHA.postgres` block. `postgresHA.backup.minio.accessKey`/`secretKey` moved to a dictionary secret you create, named by `postgresHA.backup.minio.credentialsSecretName` (see Storage setup).

## Important Notes

- **Keep `publicAccess.enabled: true` in your values file once you go public** — every upgrade without it closes the endpoint. See [First run](#first-run).
- **Upgrading from an earlier version:** read the matching Upgrading section above (the one-way Twenty database upgrade from 4.1.0, the HA database's closed members from 3.x, database snapshots from 2.0.0 or earlier, the PostgreSQL major from 1.x). Back up the database before every Twenty version change: the upgrade on first boot cannot be undone by going back to the old image.
- **In HA mode, connect only through `RELEASE_NAME-postgres-ha-proxy`** — the members and etcd refuse every workload outside the release's database, and Patroni REST changes need user `patroni` and the database password.

- **First boot logs `relation "core.appToken" does not exist` and similar errors while migrations run** — wait for `ready: true` before intervening. The highly-available path takes longer, because the server retries the HAProxy endpoint until Patroni has elected a leader.

- **`local` storage uses a shared (read-write-many) volume mounted by both the server and the worker**, so attachments are visible to background jobs. Shared volumes support expansion only — **no snapshots** — and exist in a single location, so `storage.type: s3` remains the durable choice for production and is required for `twenty.replicas > 1`.

- **All three prerequisite secrets must exist before install** — a missing app-key, database credentials or Redis secret wedges the deployment with zero log lines; see Prerequisites for the diagnostic.
- **Changing the database credentials secret does not change the database password** — PostgreSQL keeps the password it was initialized with. Rotate with `ALTER ROLE` plus a forced redeployment of Twenty (not the database) — see [Rotating the database password](#rotating-the-database-password).
- **Rotating the Redis password needs a forced redeployment of Redis, the worker and the server** — see [Rotating the Redis password](#rotating-the-redis-password).
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.
- **Claim the workspace before you turn on public access** — whoever signs up first owns the CRM. Follow [First run](#first-run).
- **Treat the app key as write-once.** Changing `secrets.name` without pointing `secrets.fallbackName` at the old key makes stored OAuth tokens, TOTP secrets and app variables undecryptable and logs everyone out.
- **`twenty.replicas > 1` requires `storage.type: s3`**, and moves boot migrations to the worker — on a *fresh* multi-replica install the servers may serve errors for a minute or two until the worker finishes migrating.
- **`twenty.serverUrl` must be the URL your browser uses.** Leave it empty for the port-forward (`http://localhost:3000`) and for the canonical endpoint; set it, with `https://`, only for a custom domain. A mismatch leaves the web app unable to reach the API.
- **SMTP, AI provider keys, rate limits and OAuth/SSO are not values knobs** — configure them in *Settings → Admin Panel → Configuration Variables* inside the app; changes apply within about 15 seconds.
- **Outbound connections to private network addresses are refused** for webhooks, workflow HTTP requests, single sign-on and mail. Allow a mail server, identity provider or receiver inside your GVC or network by adding its hostname to `OUTBOUND_HTTP_ALLOWED_INTERNAL_HOSTS` in the same place.
- **Foreign data wrappers ("remote objects") are unavailable** — they need upstream's custom Postgres image, which this template does not deploy.
- **Data survives reinstall** unless you delete the volume sets and the database; uninstalling the release removes them.

## Links

- [Twenty documentation](https://docs.twenty.com/)
- [Self-hosting setup and configuration variables](https://docs.twenty.com/developers/self-host/capabilities/setup)
- [Upgrade guide](https://docs.twenty.com/developers/self-host/capabilities/upgrade-guide)
- [REST and GraphQL API](https://docs.twenty.com/developers/extend/api)
- [Twenty on GitHub](https://github.com/twentyhq/twenty)
