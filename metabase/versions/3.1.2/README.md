# Metabase

> **Upgrading from 2.x:** the HA database's members and etcd stop accepting connections from outside its own
> workloads, and Patroni's REST API needs a password for changes — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** single-instance mode now installs PostgreSQL 19 and refuses a 1.x database
> unless you pin `postgres.image: postgres:18` — see [Upgrading from 1.x](#upgrading-from-1x).
>
> **Upgrading from 1.4.0:** the database credentials are now a secret you create before upgrading,
> under a **new** name — see [Upgrading from 1.4.0](#upgrading-from-140).

This app deploys [Metabase](https://www.metabase.com/) open-source BI — dashboards, a SQL editor, and scheduled report subscriptions. The bundled PostgreSQL is Metabase's own **app database** (users, dashboards, saved connections); the databases you analyze are **data sources** you connect in the app after install — they are never installed or touched by this template. The admin account is created automatically on first boot inside the container, and the workload only starts receiving traffic once setup is complete, so there is never a publicly reachable setup page.

## Architecture

- **Metabase**: Standard (stateless) workload, single replica, serving the UI and API on port 3000; all application state lives in the Postgres app database.
- **PostgreSQL (HA, default)** (subchart): the `postgres-highly-available` template (PostgreSQL 18 for new clusters) — 3× Patroni Postgres, 3× etcd, and an HAProxy leader endpoint Metabase connects through. The members and etcd accept connections only from the database's own workloads; everything else, Metabase included, connects through HAProxy.
- **PostgreSQL (dev/lightweight, optional)** (subchart): the single-instance `postgres` template (PostgreSQL 19) instead, for lighter deployments.
- **Admin secret** (dictionary) — *not created by this template*; you create it before install and reference it by name. Holds the admin login.
- **Encryption-key secret** (opaque) — likewise user-created; encrypts saved database-connection details.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. The app database initializes from it and Metabase connects with it, in either database mode.
- **Start script** (opaque secret) and **identity + policy**: a least-privilege policy granting the Metabase identity `reveal` on exactly the secrets it uses.
- **Optional database backups** (subchart): logical dumps or WAL-G archiving to S3, GCS, or an S3-compatible endpoint; in single-instance mode, verified dumps with an optional retention cleanup.

## Prerequisites

**Three secrets must exist BEFORE you install.** All hold credentials or long-lived key material, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install, and the admin login is on a public endpoint.

**1. Database credentials** (dictionary) — the bundled PostgreSQL initializes with these and Metabase connects with them:

```bash
cpln secret create-dictionary --name my-metabase-db-credentials \
  --entry username=metabase \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=metabase
```

Set its name in the key of the database mode you use: `postgresHA.config.credentialsSecretName` (HA, the default) or `postgres.config.credentialsSecretName` (single-instance). Secret names are org-wide, so give each Metabase release its own secret. PostgreSQL reads the secret only when its data is first initialized — see Important Notes for changing the password later.

**2. Admin login** (dictionary):

```bash
cpln secret create-dictionary --name my-metabase-admin \
  --entry email=admin@example.com \
  --entry password="$(openssl rand -hex 24)"
```

Then set `admin.secretName` to that name. Read the password back with `cpln secret reveal my-metabase-admin -o yaml` (the `-o yaml` is required — the default output does not show the values).

| Key | What it is |
|---|---|
| `email` | The admin account's login email. |
| `password` | Its password. Must pass Metabase's own check — letters **and** digits, 8+ characters (the `openssl rand -hex` value above satisfies this). |

**Neither value may contain a double quote (`"`) or a backslash (`\`)** — both are embedded in the first-boot setup API call. The start script checks this at boot and refuses to run setup if violated, which leaves the workload permanently unready with a `cpln-bootstrap: ERROR` log line.

**3. Encryption key** (opaque, `encoding: plain`): a random string of at least 16 characters.

```bash
printf '%s' "$(openssl rand -hex 24)" | cpln secret create-opaque --name my-metabase-encryption-key --encoding plain -f -
```

Set its name in `encryptionKey.secretName`. Metabase uses it to encrypt saved database-connection details — **back it up; losing or changing it means re-entering every saved connection**.

**If any of these secrets does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments {release}-metabase --gvc {gvc} -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own within roughly 6–12 minutes — a missing database secret also holds the database, and Metabase recovers after it, so poll rather than giving up — or clear it sooner with `cpln workload force-redeployment` on the database workload, then on `{release}-metabase`.

For optional database backups: a bucket and access setup for one of the supported providers (see [Backup storage setup](#backup-storage-setup)).

## Configuration

### Metabase

```yaml
image: metabase/metabase:v0.63.22.5

resources:
  maxCpu: 1000m
  maxMemory: 2Gi
  minCpu: 500m
  minMemory: 1Gi

encryptionKey:
  secretName: my-metabase-encryption-key # your pre-created opaque secret (see Prerequisites)

admin:                        # admin account, created automatically on first boot
  secretName: my-metabase-admin # your pre-created dictionary secret (see Prerequisites)
  firstName: Metabase
  lastName: Admin

siteName: Metabase            # instance name shown in the UI and emails
```

### Access

```yaml
publicAccess:
  enabled: true               # UI + API on the canonical *.cpln.app HTTPS endpoint

internalAccess:               # internal firewall scope (in-GVC API/embedding callers)
  type: same-gvc              # none, same-gvc, same-org, workload-list
  workloads: []               # used with workload-list, e.g. //gvc/GVC/workload/NAME
```

Public access is **on** by default — Metabase is a browser tool, and the login it exposes is now a credential you created rather than a published default. A firewall change takes 30 s to a few minutes to propagate, so re-test rather than trusting the first response.

### PostgreSQL

Exactly one of the two databases must be enabled (the chart enforces this at render).

```yaml
postgresHA:                   # default: highly available PostgreSQL
  enabled: true
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters (bundles 14-18); tags 0.1-0.7 are refused
  config:
    credentialsSecretName: my-metabase-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3
  volumeset:
    capacity: 10              # GiB per replica
  backup:
    enabled: false            # optional — see Backup storage setup
```

```yaml
postgresHA:
  enabled: false
postgres:                     # dev/lightweight: single-instance PostgreSQL
  enabled: true
  image: postgres:19          # a release from an earlier version of this chart keeps postgres:18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-metabase-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB
  backup:
    enabled: false            # optional — see Backup storage setup
```

## Connecting

| What | Value |
|---|---|
| UI / API (public) | the canonical endpoint — read `status.canonicalEndpoint` from `cpln workload get {release}-metabase --gvc {gvc} -o yaml` |
| Internal (same GVC) | `http://{release}-metabase.{gvc}.cpln.local:3000` |
| Login | `email` / `password` from your `admin.secretName` secret — `cpln secret reveal my-metabase-admin -o yaml` |
| Postgres (internal, HA mode) | `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432`, credentials from your `postgresHA.config.credentialsSecretName` secret (`cpln secret reveal SECRET_NAME -o yaml`) |
| Postgres (internal, single mode) | `{release}-postgres.{gvc}.cpln.local:5432`, credentials from your `postgres.config.credentialsSecretName` secret |

To analyze a database running on Control Plane, add it in Metabase (Admin → Databases) using its internal endpoint, e.g. `{workload}.{gvc}.cpln.local:5432` — any database Metabase can reach, inside or outside Control Plane, works as a data source.

## Upgrading from 3.1.1

3.1.2 moves the bundled high-availability database to `postgres-highly-available` 4.0.2, whose proxy runs HAProxy 3.0.33 (2.9 is end of life and carries the critical CVE-2026-55203) and whose optional PgBouncer runs 1.25.2 (CVE-2026-6665). Metabase, your values and your data are unchanged; `helm upgrade` in place. With `postgresHA.enabled: true` (the default) the database members restart one at a time, so writes pause briefly while the leader changes.

## Upgrading from 2.x

3.0.0 moves the HA database to `postgres-highly-available` 4.0.0 and the single-instance database to `postgres`
4.2.0. No new secret or value is needed, and the data, credentials and connection endpoints are unchanged.

**HA mode (the default):**

- **The members and etcd accept connections only from the database's own workloads** (the members, HAProxy
  and, when on, the logical backup). Metabase already connects through HAProxy and is unaffected. Anything else that connected to a member directly
  (`replica-N.RELEASE_NAME-postgres-ha…:5432`, for example to read from a replica) or to etcd stops working:
  point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you upgrade. A firewall change
  takes from about 30 seconds to 10 minutes to apply everywhere.
- **Patroni's REST API on port 8008 needs basic auth for every change** (user `patroni`, the `password` key of
  the database credentials secret): switchover, restart, reinitialize and configuration changes. Reads such as
  `/cluster` stay open. Use `patronictl`, as in [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode).
- **The members restart one after another**, so writes pause briefly while the leader changes.

**Single-instance mode:** each backup now uploads a manifest and is checked after upload (the default backup
image moves to `postgres-backup:19.2.0`; keep 19.2.0 or later if you set `postgres.backup.image`). An
optional cleanup job, `postgres.backup.retention` (S3 and MinIO), deletes old verified backups with its own
credential. The backup job no longer needs permission to delete: to narrow its credential, follow [Upgrading
to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential)
in the `postgres` README. Backups keep working with the credential you have.

## Upgrading from 1.x

**HA mode (the default)** moves to the `postgres-highly-available` 4.0.0 template; also read [Upgrading from 2.x](#upgrading-from-2x). New clusters run PostgreSQL 18; an existing cluster keeps PostgreSQL 17 in place, because the new image (`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so writes pause briefly while the leader changes.
- If your values set `postgresHA.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster running); tags `0.1` to `0.7` are refused at render.
- The default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and 18 clusters, and the backup job gets 512Mi of memory.
- The backup identity no longer carries `cpln-connector` or `aws::ReadOnlyAccess`. With AWS backups, **update your IAM policy to the action list in [AWS S3](#aws-s3) before upgrading.**

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new Metabase release (same three prerequisite secrets) in place of the second database release, and both Metabase workloads stopped during the copy.

**Single-instance mode** (`postgres.enabled: true`) now installs PostgreSQL 19, while a 1.x release's database is PostgreSQL 18. A data directory only opens with its own major, and the chart converts it only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two, and on a mismatch it does not start the server and changes nothing on the volume. `cpln workload get-deployments RELEASE_NAME-postgres --gvc GVC_NAME` then stays not ready, and the logs repeat `[pg-guard] REFUSING TO START` every 30 seconds:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18:** upgrade with the image pinned, and keep `postgres.image: postgres:18` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). The Console upgrade wizard keeps the installed image for you.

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

**Or move to PostgreSQL 19 side by side** (Metabase gets a new endpoint and is down during the copy):

1. Stop the old Metabase, so nothing writes to its database: `cpln workload stop OLD_RELEASE-metabase --gvc GVC_NAME`.
2. Install this version as a NEW release in single-instance mode with the **same three prerequisite secrets**. The encryption key must be the same, or the copied database connections cannot be decrypted, and the copied database role keeps the old password.
3. Once `NEW_RELEASE-metabase` is ready, stop it (`cpln workload stop NEW_RELEASE-metabase --gvc GVC_NAME`), then replace its empty database with a copy of the old one, from inside the new PostgreSQL container:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'export PGPASSWORD="$POSTGRES_PASSWORD"
      psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DROP DATABASE \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\"" &&
      pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" |
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. Start the new Metabase (`cpln workload start NEW_RELEASE-metabase --gvc GVC_NAME`) and sign in with the old admin login; your questions, dashboards and saved connections are there. The first-boot setup is skipped, because the copied database already has its admin.
5. Point users and embeds at the new endpoint, then uninstall the old release (this deletes its database volume).

## Upgrading from 1.5.0 or earlier

1.5.1 moves the HA database (`postgresHA`) to `controlplanecorporation/patroni-postgres:0.8`, which carries
pgvector 0.8.7 (CVE-2026-103484). The fix is in the server library and takes effect when the upgrade restarts
the Patroni members; existing data needs nothing. Nothing limits that rollout, so expect a
brief interruption of writes while the leader changes. Metabase itself restarts without a gap: the new replica serves before the old one stops. Upgrade in a quiet window. If you pinned
`postgresHA.image` in your values, set it to the `0.9` tag (2.0.0's default): tags `0.1` to `0.7` are refused at render. Metabase itself does not need pgvector. If you created the `vector` extension in a database yourself, `\dx` keeps reporting the old version there until you run `ALTER EXTENSION vector UPDATE;`, which only updates that record.
Single-instance mode (`postgres`) is unchanged.

## Upgrading from 1.4.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the database templates require on their own. Carrying the old key forward fails the render.

1.4.0 created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Metabase loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-metabase-db \
  --entry username=metabase --entry password='YOUR_CURRENT_PASSWORD' --entry database=metabase
```

Then upgrade with `postgresHA.config.credentialsSecretName` (HA mode) or `postgres.config.credentialsSecretName` (single-instance mode) set to that name, and `postgres.credentials` removed. Your current values are in `postgres.credentials` of the 1.4.0 release, and also in the old secret (`cpln secret reveal my-metabase-db-credentials -o yaml`, or the name your release set in `credentialsSecretName`) until the upgrade deletes it.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so Metabase can briefly lose its database; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.3.x

Resource blocks that expose both a floor and a ceiling name the ceiling `maxCpu`/`maxMemory` instead of `cpu`/`memory`. Rename those two keys in your values; an upgrade that still carries the old names is refused at render. Then follow [Upgrading from 1.4.0](#upgrading-from-140).

## Upgrading from 1.2.0 or 1.3.0 (HA path)

The bundled HA Postgres moved to `postgres-highly-available` 2.5.0, which no longer takes
credentials as values:

| Removed key | Replacement |
|---|---|
| `postgresHA.postgres.username` / `.password` / `.database` (removed in 1.3.0) | the database credentials secret under Prerequisites — put your existing values in it **unchanged** and set `postgresHA.config.credentialsSecretName` to its name |
| `postgresHA.backup.minio.accessKey` / `.secretKey` (removed in 1.3.1) | `postgresHA.backup.minio.credentialsSecretName` (a dictionary secret you create; MinIO backups only) |

Carrying the old `postgresHA.postgres` block fails the render with `the postgres block was
REMOVED in 2.5.0`, telling you to create the credentials secret — that is correct here too.

## Upgrading from 1.1.0

The bundled single-instance Postgres moved to the `postgres` 3.4.1 template, which no longer
takes database credentials as values. Put the values of `postgres.config.username` / `password` /
`database` **unchanged** into the database credentials secret under Prerequisites (keys
`username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and
remove the three keys. With `postgres.backup.provider: minio`, `postgres.backup.minio.accessKey` /
`secretKey` likewise moved to a dictionary secret named by `postgres.backup.minio.credentialsSecretName`.

Carrying an old key fails the render with the **Postgres template's** message, which tells you
to create a dictionary secret — that is correct here too. (The `postgresHA` path changed later,
in 1.3.0 — see above.)

## Upgrading from 1.0.x

The admin login moved out of `values.yaml` into the prerequisite dictionary secret above. Carrying either old key forward fails the render with a message naming its replacement; there are no compatibility fallbacks. `admin.firstName`, `admin.lastName` and `encryptionKey.secretName` are unchanged.

| Removed key | Now a key in the admin secret |
|---|---|
| `admin.email` | `email` |
| `admin.password` | `password` |

**An existing install's admin password does not change on upgrade.** The account already lives in the app database and first-boot setup never runs again, so the values you put in the secret are only used by a fresh install. Change the password in the Metabase UI (account settings). If the install is still carrying the published 1.0.x default (`change-me-metabase-1`), treat that password as compromised and change it now.

## Backup storage setup

Only needed when backups are enabled (`postgresHA.backup.enabled` or `postgres.backup.enabled`). Complete the steps for your provider before installing.

### AWS S3

The steps and policy below are for the HA database (`postgresHA`, the `postgres-highly-available` template). In single-instance mode, follow [Storage setup](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#storage-setup) in the `postgres` README instead: its backup policy grants only write and read on `BUCKET/PREFIX/*`, and the optional retention cleanup uses a separate policy of its own (`postgres.backup.retention.aws.policyName`).

1. Create your S3 bucket. Set `backup.aws.bucket` and `backup.aws.region`.
2. If you do not have one, create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your AWS account. Set `backup.aws.cloudAccountName`.
3. Create an AWS IAM policy with the JSON below (replace `YOUR_BUCKET`), then set `backup.aws.policyName` to the policy's name:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:GetObjectVersion",
               "s3:PutObject", "s3:DeleteObject", "s3:DeleteObjectVersion", "s3:AbortMultipartUpload",
               "s3:ListBucketMultipartUploads", "s3:ListMultipartUploadParts"],
    "Resource": ["arn:aws:s3:::YOUR_BUCKET", "arn:aws:s3:::YOUR_BUCKET/*"]
  }]
}
```

### Google Cloud Storage

1. Create your GCS bucket. Set `backup.gcp.bucket`.
2. If you do not have one, create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your GCP project. Set `backup.gcp.cloudAccountName` — access is keyless (no stored credentials).
3. Grant the **Storage Admin** role (`roles/storage.objectAdmin` scoped to the bucket also works) to the GCP service account created for the cloud account.

### S3-compatible (MinIO, R2, Wasabi, …)

1. Create your bucket on the server. Set `backup.minio.bucket`.
2. Set `backup.minio.endpoint` to the S3 API address including port. For the `minio` marketplace template in the same GVC, this is `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`.
3. Provide the credentials with access to the bucket — on both paths a `dictionary` secret you create, named by `postgresHA.backup.minio.credentialsSecretName` (HA) or `postgres.backup.minio.credentialsSecretName` (single-instance):
   `cpln secret create-dictionary --name my-metabase-minio-credentials --entry accessKey=KEY --entry secretKey=SECRET`

### Backup retention

The backup job only uploads; it never deletes old backups. In single-instance mode the optional retention cleanup (`postgres.backup.retention`, S3 and MinIO) can delete old verified backups instead; see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention) in the `postgres` README. Otherwise, to keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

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

Then force-redeploy `RELEASE_NAME-metabase`, which keeps the old password until it restarts. The database itself drops connections for roughly 10–60 s at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes (several minutes in all), so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Important Notes

- **Upgrading from 2.x cuts off direct connections to the HA database's members and to etcd.** Move such clients to the HAProxy endpoint first; Patroni REST API changes need the database password (user `patroni`) — see [Upgrading from 2.x](#upgrading-from-2x).
- **Upgrading from 2.0.0 or earlier turns on daily snapshots of the database volumes (and, in highly available mode, its etcd volumes)**, kept 7 days. Earlier versions never scheduled any. Set `postgres.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **2.0.0 moves new databases to PostgreSQL 18 (HA, the default) and 19 (single-instance).** An existing HA cluster keeps PostgreSQL 17 with no action. A single-instance release from 1.x keeps PostgreSQL 18 only with `postgres.image: postgres:18` in its values; without it the database refuses to start and leaves the data untouched. See [Upgrading from 1.x](#upgrading-from-1x).
- **Create all three prerequisite secrets before installing.** A missing one leaves the workload waiting on something that does not exist, with zero log lines — see Prerequisites for how to diagnose it.
- **Back up the encryption-key secret** — losing or changing it means re-entering every saved database connection; rotation is only possible offline via Metabase's `rotate-encryption-key` command.
- **Changing the database password takes three steps, in order:** `ALTER ROLE <username> PASSWORD '…'` in the database first, then `cpln secret edit` the credentials secret, then right away force-redeploy `{release}-metabase` (single-instance; in HA mode follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) instead). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime. Editing the secret alone changes nothing — a running workload keeps the values it started with, and PostgreSQL keeps the password it was initialized with.
- **A too-weak admin password keeps the workload unready by design** — Metabase's server-side check requires letters and digits, 8+ characters, and a failed bootstrap is fail-closed rather than exposing an open setup page.
- **Metabase is single-replica in this template** — the default HA Postgres backend removes the database as a failure point; an upgrade starts the new replica before the old one stops, so the UI stays up; the brief interruption is the database leader change (see Upgrading).
- **Uninstall deletes the database volumesets** — all questions, dashboards, and users. Enable backups if the data matters.
- **This template ships the open-source image only** — Pro/Enterprise features (SSO, sandboxing, config-file init) are not available.
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.

## Links

- [Metabase documentation](https://www.metabase.com/docs/latest/)
- [Environment variables reference](https://www.metabase.com/docs/latest/configuring-metabase/environment-variables)
- [Encrypting database details at rest](https://www.metabase.com/docs/latest/databases/encrypting-details-at-rest)
- [Metabase in production](https://www.metabase.com/learn/metabase-basics/administration/administration-and-operation/metabase-in-production)
