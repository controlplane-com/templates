# Umami

> **Upgrading from 3.2.0 or earlier:** new installs are public, and the seeded `admin` / `umami` login is replaced
> from an admin secret before Umami serves; a release whose admin still uses `umami` needs that secret to start —
> see [Upgrading from 3.2.0](#upgrading-from-320).
>
> **Upgrading from 2.x:** in HA mode the database members and etcd stop accepting connections from outside the
> release, and Patroni's REST API needs a password for changes — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** a single-instance database (the default) needs `postgres.image: postgres:18` in your
> values; the HA database upgrades in place and keeps PostgreSQL 17 — see [Upgrading from 1.x](#upgrading-from-1x).
> **From 1.4.0:** Umami 3.4.1 fixes Critical vulnerabilities and migrates the database on first
> start — see [Upgrading from 1.4.0](#upgrading-from-140). **From 1.3.x:** the database credentials are now a
> secret you create before upgrading, under a **new** name — see [Upgrading from 1.3.x](#upgrading-from-13x).

This app deploys [Umami](https://umami.is/) — a privacy-first, cookieless web and product analytics platform (a self-hosted Google Analytics alternative, MIT-licensed). It runs the stateless Umami v3 app tier backed by a PostgreSQL store, serving the analytics dashboard and the tracking endpoint on one port. The admin login comes from a secret you create, so the install is public from the start.

## Architecture

- **Umami**: Stateless `standard` workload on port 3000 — dashboard and tracking/collect endpoint share the same port. `replicas: 1` by default (proven single-instance shape); `≥2` forms an always-on scaled tier for zero-downtime rolling restarts. All state lives in PostgreSQL, so replicas are independent (no clustering).
- **PostgreSQL (single-instance, default)**: The `postgres` template (PostgreSQL 19) — the backing store for all users, websites, sessions, and events. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **PostgreSQL (HA, optional)**: The `postgres-highly-available` template instead — 3 Patroni replicas with automatic failover and an HAProxy leader endpoint that Umami connects through, for a durable production store. The members and etcd accept connections only from the release's own database workloads. New clusters run PostgreSQL 18; a cluster created by a 1.x release stays on PostgreSQL 17.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. The bundled PostgreSQL initializes from it and Umami connects with it, in either store mode.
- **Admin login**: Umami seeds the login `admin` / `umami` in every new database. On start, a script in the Umami container renames that user and sets its password from your admin secret; the replica serves only after the seeded login is gone.
- **Identity and policy**: A least-privilege policy granting the workload `reveal` on exactly the secrets you create — the app secret, the active database's credentials secret, the admin secret and, when set, the two-factor key.

## Prerequisites

**Three secrets must exist BEFORE you install** — the deployment waits on them otherwise. They hold credentials, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

**1. Database credentials** (`dictionary`) — the bundled PostgreSQL initializes with these and Umami connects with them:

```bash
cpln secret create-dictionary --name my-umami-db-credentials \
  --entry username=umami \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=umami
```

Set its name in the key of the store you use: `postgres.config.credentialsSecretName` (single-instance, the default) or `postgresHA.config.credentialsSecretName` (HA). Umami builds its connection URL from the three keys, so keep them URL-safe (letters, digits, `-`, `_`). PostgreSQL reads the secret only when its data is first initialized — see [Rotating the database password](#rotating-the-database-password).

**2. App secret** (`app.appSecretName`, opaque) — signs Umami's auth tokens and sessions; anyone holding it can forge a login. Generate a random one:

```bash
printf '%s' "$(openssl rand -base64 32)" | cpln secret create-opaque --name my-umami-app-secret --encoding plain -f -
```

Keep it for the life of the install — changing it logs every user out.

**3. Admin login** (`admin.secretName`, dictionary) — the username and password (8 or more characters) of Umami's admin account:

```bash
cpln secret create-dictionary --name my-umami-admin \
  --entry username=YOUR_NAME \
  --entry password="$(openssl rand -hex 16)"
```

Read on start only while the seeded `admin` / `umami` login still works. Usernames are stored in lowercase. Change the password later in Umami (**Settings → Profile**); editing the secret afterwards changes nothing. Until the secret exists, Umami stays unavailable and its logs (`cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-umami"} |= "admin-preseed"'`) name the secret it waits for.

**If the database credentials or app secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-umami --gvc GVC_NAME -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own, but Umami can take up to about 12 minutes to serve again — poll rather than giving up — or skip the wait with `cpln workload force-redeployment`.

Optional, for two-factor authentication (`app.twoFactorKeySecretName`, opaque) — a 64-character hex key that encrypts users' TOTP secrets. Without it, two-factor setup in **Settings** reports that 2FA is not configured:

```bash
printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-umami-2fa-key --encoding plain -f -
```

Keep it for the life of the install — changing or removing it locks every enrolled user, admin included, out of their account until the same key is restored.

Optional, only if you turn on backups: a cloud account + bucket (AWS/GCP), or — for `provider: minio` — a `dictionary` secret holding the S3-compatible endpoint's keys (see **Storage setup**).

## Configuration

### Application

```yaml
image: ghcr.io/umami-software/umami:3.5.1   # versions before 3.4.1 are refused (Critical CVEs)

replicas: 1            # 1 = proven single-instance; 2+ = always-on, zero-downtime restarts

resources:            # per replica
  minCpu: 100m
  maxCpu: 500m
  minMemory: 256Mi
  maxMemory: 512Mi

app:
  # Opaque secret (encoding: plain) holding the app secret, which signs auth
  # tokens and sessions. Must EXIST BEFORE INSTALL, and its value must stay
  # stable — changing it logs everyone out.
  appSecretName: my-umami-app-secret
  disableTelemetry: true  # opt out of Umami's anonymous usage telemetry
  twoFactorKeySecretName: ""  # optional opaque secret holding the two-factor key; "" = 2FA unavailable

admin:
  secretName: my-umami-admin  # PREREQUISITE dictionary secret (username, password) — replaces the seeded admin/umami login
```

### Tracker

```yaml
tracker:
  scriptName: ""      # custom tracker script path, e.g. "s.js" (dodges ad blockers); "" = default /script.js; not "recorder.js" (Umami's session-replay script)
  collectEndpoint: "" # custom collect API path, e.g. "/api/track"; "" = default /api/send
```

### Backing Store

Exactly one of the two stores must be enabled (the chart enforces this at render).

```yaml
postgres:             # default: single-instance PostgreSQL (or use postgresHA below for failover)
  enabled: true
  image: postgres:19  # new installs; a release upgraded from 1.x keeps postgres:18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-umami-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10      # GiB
  backup:
    enabled: false           # true = scheduled backups of the analytics DB to object storage
    provider: aws            # aws | gcp | minio
    aws:
      bucket: my-backup-bucket
      region: us-east-1
      cloudAccountName: my-backup-cloudaccount
      policyName: my-backup-policy
```

```yaml
postgres:
  enabled: false
postgresHA:           # durable HA: 3-replica Patroni store with an HAProxy leader endpoint
  enabled: true
  config:
    credentialsSecretName: my-umami-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3         # new clusters PostgreSQL 18; a 1.x cluster stays on 17
  image: controlplanecorporation/patroni-postgres:0.9 # tags 0.1-0.7 are refused (CVE-2026-103484)
  volumeset:
    capacity: 10      # GiB per replica
  backup:
    enabled: false           # true = scheduled backups to object storage
    mode: logical            # logical | wal-g
    provider: aws            # aws | gcp | minio
    aws:
      bucket: my-backup-bucket
      region: us-east-1
      cloudAccountName: my-backup-cloudaccount
      policyName: my-backup-policy
```

Backups are off by default. When enabled they run as a scheduled job in the backing
Postgres store (`gcp`/`minio` providers are configured the same way). See **Storage setup** below.

### Access

```yaml
publicAccess:
  enabled: true       # HTTPS dashboard + tracking endpoint on the canonical *.cpln.app endpoint; false = internal only

internalAccess:
  type: same-gvc      # options: none, same-gvc, same-org, workload-list
  workloads: []       # only for same-gvc / workload-list
```

Tracking only works with public access on, since browsers on the sites you track must reach `/script.js` and `/api/send`. With it off, reach the dashboard with `cpln port-forward`.

## Connecting

| What | Value |
|---|---|
| Local access (public access off) | `cpln port-forward {release}-umami 3000:3000 --gvc {gvc}` then open `http://localhost:3000` |
| Public URL | `status.canonicalEndpoint` from `cpln workload get {release}-umami --gvc {gvc} -o yaml` (public access on, the default) |
| Dashboard / login | `https://{canonical-endpoint}/login` |
| Tracking script | `https://{canonical-endpoint}/script.js` (embed on your site) |
| Collect endpoint | `https://{canonical-endpoint}/api/send` (where the tracker POSTs events) |
| In-GVC (internal) | `http://{release}-umami.{gvc}.cpln.local:3000` — subject to `internalAccess.type` |
| Admin login | the `username` / `password` keys of your admin secret — `cpln secret reveal my-umami-admin -o yaml` |
| App secret | the payload of your `app.appSecretName` secret; never stored in the Helm release |
| Database | `{release}-postgres.{gvc}.cpln.local:5432` (single-instance) or `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432` (HA), with the `username` / `password` / `database` keys of your database credentials secret — `cpln secret reveal SECRET_NAME -o yaml` |

To start collecting data, add a website in the dashboard, then paste the generated `<script>` tag (which loads `/script.js` and POSTs to `/api/send`) into your site's HTML.

## Storage setup (only if you enable backups)

Backups are off by default and need no cloud account. To turn them on, set `<store>.backup.enabled: true` (where `<store>` is `postgres` or `postgresHA`) and configure a provider. The backup runs in the backing Postgres store, so this is the same setup as that template.

### AWS S3

Create the bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account), and an IAM policy scoped to the bucket (replace `my-backup-bucket`). The backup identity carries no other AWS policy. For the single-instance store the backup job only writes and reads back what it uploaded, so it needs just `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload` on `arn:aws:s3:::my-backup-bucket/umami/backups/*`, with no delete (the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3) has the JSON). The HA store's backup job needs these permissions:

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

Then set `provider: aws` and `aws.{bucket,region,cloudAccountName,policyName}`.

### Google Cloud Storage

Create the bucket and a cloud account, grant its service account the **Storage Admin** role (`roles/storage.admin`), so Control Plane can bind the workload identity to the bucket (the template binds the identity to exactly that bucket: Storage Object Creator and Viewer for the single-instance store, `roles/storage.objectAdmin` for HA), then set `provider: gcp` and `gcp.{bucket,cloudAccountName}`.

### MinIO / S3-compatible

No cloud account needed, but the keys are a prerequisite secret. Create a `dictionary` secret with the endpoint's credentials (for the single-instance store, a user that can write and read under the prefix but not list or delete), then set `provider: minio`, `minio.{endpoint,bucket}` and `minio.credentialsSecretName` to its name:

```bash
cpln secret create-dictionary --name my-umami-minio-credentials \
  --entry accessKey=MINIO_ACCESS_KEY \
  --entry secretKey=MINIO_SECRET_KEY
```

The backing template's README has the full per-provider walkthrough.

### Backup retention

The backup job only uploads; it never deletes old backups. For the single-instance store with AWS S3 or MinIO, `postgres.backup.retention` can run a separate cleanup job with its own delete-only credential that removes old verified backups (see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention) in the postgres README). Otherwise, to keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

In `wal-g` mode (`postgresHA.backup.mode: wal-g`), a restore needs the newest full base backup plus the WAL files written after it, all under the same prefix and never rewritten. Older base backups and the WAL before them are not needed, so the same rule is safe as long as the window is longer than two base-backup intervals (`postgresHA.backup.walg.intervalSeconds`). If base backups stop while WAL archiving continues, the rule eventually expires the last base backup, so check that new `basebackups_005/` entries keep appearing.

The rules below use the default prefix `umami/backups/`; change it if you changed `postgres.backup.<provider>.prefix` (or `postgresHA.backup.<provider>.prefix` in HA mode).

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"umami/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["umami/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["umami/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

**MinIO** (adds a rule alongside existing ones; the access key needs `s3:PutLifecycleConfiguration`, which the built-in `readwrite` policy grants):

```bash
mc ilm rule add --expire-days 30 --noncurrent-expire-days 1 --prefix "umami/backups/" ALIAS/BUCKET_NAME
mc ilm rule ls ALIAS/BUCKET_NAME
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Rotating the database password

PostgreSQL keeps the password it was initialized with, and a running workload keeps the values it started with, so a rotation takes three steps in order (single-instance; in HA mode follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) instead):

1. Change it in the database: `ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD';` (connected as that user, from inside the GVC).
2. Update the secret: `cpln secret edit SECRET_NAME`.
3. Right away, redeploy Umami: `cpln workload force-redeployment RELEASE_NAME-umami --gvc GVC_NAME`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.

Umami keeps serving on the database connections it already has open, so with one replica logins failed only for a few seconds while its replica was swapped. Do step 3 right away: if those connections drop before Umami restarts, it cannot open new ones.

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

Then force-redeploy `RELEASE_NAME-umami`, which keeps the old password until it restarts. The database itself drops connections for roughly 10–60 s at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes (several minutes in all), so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Upgrading from 3.2.0

3.3.0 replaces the seeded `admin` / `umami` login from an admin secret (`admin.secretName`, see [Prerequisites](#prerequisites)) and makes public access the default. On start, Umami tries `admin` / `umami`:

- **You already changed the admin password** (or removed that user): nothing is read or changed, and the upgrade needs no admin secret.
- **The admin still logs in with `umami`**: create the admin secret before you upgrade. The user `admin` is renamed to the secret's username and gets its password. Without the secret, the new version stays unavailable, and its logs say which secret it waits for; it retries every 10 seconds and starts on its own once the secret exists.

`cpln helm upgrade` applies the chart's defaults to keys your values leave out, so a release that was private becomes public. To keep it private, set `publicAccess.enabled: false` in your values; the Console upgrade keeps the setting the release runs with.

## Upgrading from 3.1.0

3.2.0 moves Umami from 3.4.1 to **3.5.1**, which carries upstream security fixes (Next.js 16.4.6, a Node 22.23.5 base, and tighter permission checks on shares, saved reports and API keys) and adds browser error tracking. No values change: upgrade with the values you already use; if your values set `image`, change it to `ghcr.io/umami-software/umami:3.5.1` or remove it. Umami migrates its database on first start (the error-tracking tables), so rolling back to 3.1.0 afterwards is not supported: take a backup first if you need a way back.

## Upgrading from 2.x

3.0.0 moves the bundled databases to `postgres-highly-available` 4.0.0 and `postgres` 4.2.0. Umami itself, its values and its data are unchanged.

**HA mode (`postgresHA.enabled: true`)** upgrades in place: same data, credentials and endpoint, and the members restart one after another, so writes pause briefly while the leader changes. The members and etcd then accept connections only from this release's own database workloads, so anything else that connected to a member (`replica-N.RELEASE_NAME-postgres-ha…:5432`) or to etcd directly stops working: point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you upgrade. Umami already connects through that endpoint. Changes through Patroni's REST API on port 8008 now need user `patroni` and the database `password`: use `patronictl`, as in [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A firewall change takes from about 30 seconds to 10 minutes to apply everywhere.

**Single-instance mode (the default)** with backups on: backups keep working with the credential you have. The backup job no longer needs delete or list, so you can tighten it: on AWS, replace the policy named in `postgres.backup.aws.policyName` with the write-and-read policy in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3); on MinIO, put a write-and-read user's keys in a NEW secret and set `postgres.backup.minio.credentialsSecretName` to it; on GCS nothing (the chart now grants Storage Object Creator and Viewer instead of Storage Object Admin). If your values set `postgres.backup.image`, use `postgres-backup:19.2.0` or later, which verifies each upload.

## Upgrading from 1.x

**Highly available database (`postgresHA.enabled: true`)** moves to the `postgres-highly-available` 3.0.0 template (4.0.0 from this version; also read [Upgrading from 2.x](#upgrading-from-2x)). New clusters run PostgreSQL 18; an existing cluster keeps PostgreSQL 17 in place, because the new image (`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so writes pause briefly while the leader changes.
- If your values set `postgresHA.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster running); tags `0.1` to `0.7` are refused at render.
- The default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and 18 clusters, and the backup job gets 512Mi of memory.
- The backup identity no longer carries `cpln-connector` or `aws::ReadOnlyAccess`. With AWS backups, **update your IAM policy to the action list in [AWS S3](#aws-s3) before upgrading.**

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new Umami release (same prerequisite secrets) in place of the second database release, and the old Umami stopped during the copy.

**Single-instance database (`postgres.enabled: true`, the default)** now installs PostgreSQL 19, while a 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran). A data directory only opens with its own major, and the chart converts it only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, Umami cannot reach its database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run:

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

**Or move to PostgreSQL 19 side by side** (Umami gets a new endpoint; events sent during the copy are lost). Umami keeps all of its state in this one database, so the dump carries every user, website, share link and event:

1. Install this version as a NEW release in the same GVC with the **same** `app.appSecretName`, `postgres.config.credentialsSecretName` and, if set, `app.twoFactorKeySecretName` (it decrypts enrolled users' two-factor secrets). Umami migrates an empty database in it; do not sign in there yet.
2. Stop the old Umami, so nothing writes to its database (the database keeps running):

   ```bash
   cpln workload stop OLD_RELEASE-umami --gvc GVC_NAME
   ```

3. Replace the new release's database with the old one, from inside the new database container. The PostgreSQL 19 `pg_dump` reads the old server, `--clean --if-exists` first drops the objects both databases have (objects only the new database has stay), and `ON_ERROR_STOP` stops the copy at the first error instead of loading duplicate rows (if it stops on `cannot drop ... because other objects depend on it`, drop those objects in the new database and run it again):

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. Run `cpln workload force-redeployment NEW_RELEASE-umami --gvc GVC_NAME`, sign in with your existing account to check your websites and their data, turn on `publicAccess.enabled` on the new release, and update the tracking `<script>` tag on your sites to the new endpoint (the website IDs are unchanged), then uninstall the old release.

## Upgrading from 1.4.0

- The image moves from Umami 3.2.0 to **3.4.1**, which fixes Critical vulnerabilities in its bundled Next.js. The chart refuses any `ghcr.io/umami-software/umami` tag below 3.4.1, so if your values pin `image`, set it to `ghcr.io/umami-software/umami:3.4.1` or remove it.
- Umami migrates its database on first start (two-factor, session linking, annotations, API keys). Rolling back to 1.4.0 afterwards is not supported — take a backup first if you need a way back.
- Two-factor authentication (new in Umami 3.3) needs the optional key secret — see [Prerequisites](#prerequisites). If you add it in the same upgrade, the new version can wait several minutes with `is not allowed to reveal the secret` in `get-deployments` while the new grant propagates; the previous version keeps serving.
- HA mode (`postgresHA`) only: the database moves to `controlplanecorporation/patroni-postgres:0.8`, which carries pgvector 0.8.7 (CVE-2026-103484). The database members restart and nothing limits that rollout, so expect a brief interruption of writes while the leader changes; Umami itself restarts as on any upgrade, and with a single Umami replica (the default) that is the longer interruption, because the old replica stops before the new one serves. Upgrade in a quiet window. Umami does not use the `vector` extension; if you created it yourself in a database, run `ALTER EXTENSION vector UPDATE;` there after the upgrade. If your values set `postgresHA.image`, set it to the `0.8` tag: tags `0.1` to `0.7` are refused at render.

## Upgrading from 1.3.x

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the database templates require on their own. Carrying the old key forward fails the render.

1.3.x created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Umami loses its database connection:

```bash
cpln secret reveal my-umami-db-credentials -o yaml   # default name: use your credentialsSecretName if you changed it
cpln secret create-dictionary --name RELEASE_NAME-postgres-credentials \
  --entry username='YOUR_CURRENT_USERNAME' --entry password='YOUR_CURRENT_PASSWORD' --entry database='YOUR_CURRENT_DATABASE'
```

Then upgrade with `postgres.config.credentialsSecretName` (single-instance mode) or `postgresHA.config.credentialsSecretName` (HA mode) set to that name, and `postgres.credentials` removed. Your current values are also in `postgres.credentials` of the 1.3.x release. Read the old secret under the name your release set in `credentialsSecretName`, if you changed the default.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so Umami loses its database for about a minute and a half; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.2.x (HA store)

`postgresHA.postgres.username/password/database` were removed in 1.3.0 (postgres-highly-available 2.5.0). Put those three values **unchanged** into the database credentials secret under [Prerequisites](#prerequisites), set `postgresHA.config.credentialsSecretName` to its name, and delete the `postgresHA.postgres` block. `postgresHA.backup.minio.accessKey`/`secretKey` moved to a prerequisite secret named by `postgresHA.backup.minio.credentialsSecretName` (see **Storage setup**).

## Upgrading from 1.1.0

`postgres.config.username/password/database` were removed. Put the values your single-instance database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys.

## Important Notes

- **In HA mode, connect only through `RELEASE_NAME-postgres-ha-proxy`** — the members and etcd refuse every workload outside the release's database, and Patroni REST changes need user `patroni` and the database password.
- **Upgrading from 2.0.0 or earlier turns on daily snapshots of the database volumes (and, in highly available mode, its etcd volumes)**, kept 7 days. Earlier versions never scheduled any. Set `postgres.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **Upgrading a 1.x release with the single-instance database needs `postgres.image: postgres:18`** in your values on that and every later upgrade, or the database refuses to start (data untouched); moving the data to PostgreSQL 19 is a dump and restore into a new release. See [Upgrading from 1.x](#upgrading-from-1x).
- **Create the three prerequisite secrets before installing.** A missing app secret or database credentials secret leaves the workload waiting with zero log lines; a missing admin secret keeps Umami unavailable with a log line naming it — see Prerequisites.
- **Upgrading a release whose admin still logs in with `admin` / `umami` needs the admin secret** — see [Upgrading from 3.2.0](#upgrading-from-320).
- **Tracking does not collect anything with `publicAccess.enabled: false`** — browsers on the sites you track must reach `/script.js` and `/api/send`.
- **Rotating the database password needs `ALTER ROLE` plus a forced redeployment of Umami** (not the database) — editing the secret alone changes nothing; see [Rotating the database password](#rotating-the-database-password).
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.
- **The first `helm upgrade` after an install can re-apply the bundled Postgres** — expect Umami to be briefly unreachable (~2 minutes) while the database restarts; later upgrades do not do this.
- **Ad blockers block the default `/script.js` and `/api/send`** — set `tracker.scriptName` / `tracker.collectEndpoint` to custom paths to reduce blocking.
- **`replicas ≥ 2` is recommended for production** — replicas are independent and share the database and `appSecret`; rolling restarts cycle one at a time with no downtime.
- **Uninstalling deletes all data** — `helm uninstall` removes the database volumesets with the release, so all analytics data is lost. Use `postgresHA` and/or enable the backup pass-through for durable production data.

## Links

- [Umami documentation](https://umami.is/docs)
- [Environment variables](https://umami.is/docs/environment-variables)
- [Tracker configuration](https://umami.is/docs/tracker-configuration)
- [Collect API](https://umami.is/docs/api/sending-stats)
