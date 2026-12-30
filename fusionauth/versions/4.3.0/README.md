# FusionAuth

> **Upgrading from 4.2.0:** 4.3.0 runs the official FusionAuth image, 1.72.0, which fixes critical
> account-takeover vulnerabilities and migrates the database on first start — see
> [Upgrading from 4.2.0](#upgrading-from-420).
>
> **Upgrading from 3.0.0:** 4.0.0 needs a second prerequisite secret, the admin secret. Create it before you
> upgrade — see [Upgrading from 3.0.0](#upgrading-from-300).
>
> **Upgrading from 2.x:** the bundled database now installs PostgreSQL 19 and refuses a 2.x database
> unless you pin `postgres.image: postgres:18` — see [Upgrading from 2.x](#upgrading-from-2x).

FusionAuth is a modern, self-hosted identity and access management platform that provides user authentication, authorization, and secure single sign-on. It supports protocols such as OAuth2, OpenID Connect, and SAML. This template deploys FusionAuth with a bundled PostgreSQL database, and creates the first administrator from a secret you provide, so the setup wizard is never offered on the public endpoint.

## Architecture

- **FusionAuth workload** — the identity provider, publicly reachable by default so applications can redirect users to it.
- **Bundled PostgreSQL** — deployed from the `postgres` template as a dependency, PostgreSQL 19, holding all FusionAuth state. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 2.x](#upgrading-from-2x)).
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. Postgres initializes from it and FusionAuth connects with it.
- **Admin secret** (dictionary) — *not created by this template*; you create it before install. On first boot, [FusionAuth Kickstart](https://fusionauth.io/docs/get-started/download-and-install/development/kickstart) creates the administrator and an API key from it.
- **Kickstart file secret** (opaque) — the Kickstart instructions; it holds no credentials and reads the admin secret's values from environment variables.
- **Startup script secret** (opaque) — waits for PostgreSQL, then starts FusionAuth.
- **Identity and policy** — `reveal` on exactly those four secrets.
- **Backup cron** (optional) — deployed by the `postgres` template when `postgres.backup.enabled: true`.

There is no volume set on the application tier — all state lives in PostgreSQL.

## Prerequisites

**Two dictionary secrets must exist BEFORE you install** — the admin secret and the database credentials.

**The admin secret** holds the first administrator's login and the first API key. FusionAuth reads it on first boot only, while the database is empty, and creates both before the endpoint serves anything:

```bash
cpln secret create-dictionary --name my-fusionauth-admin \
  --entry email=admin@example.com \
  --entry password='CHOOSE-A-STRONG-PASSWORD' \
  --entry apiKey="$(openssl rand -hex 32)"
```

Set `admin.secretName` to that name. The password needs 8 to 256 characters and the API key 12 to 191; keep `"` and `\` out of both (the container checks this before FusionAuth starts). The API key has **global authority** over the whole FusionAuth API — see [The Kickstart API key](#the-kickstart-api-key).

**The database credentials secret** — the bundled Postgres initializes with them and FusionAuth connects with them. They are a prerequisite secret rather than values so the password never sits in plaintext in the Helm release:

```bash
cpln secret create-dictionary --name my-fusionauth-db-credentials \
  --entry username=fusionauth \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=fusionauth
```

Set `postgres.config.credentialsSecretName` to that name. Secret names are org-wide, so give each fusionauth release its own secrets.

- **`database` must be URL-safe** (letters, digits, `_`): FusionAuth's JDBC URL is assembled from it at container start. The snippet's hex password is URL-safe too.
- **Postgres reads the secret only when its data directory is first initialized.** To change the password later, run `ALTER ROLE` first, then edit the secret (`cpln secret edit my-fusionauth-db-credentials`), then right away force a redeployment of FusionAuth (`cpln workload force-redeployment RELEASE_NAME-fusionauth --gvc GVC_NAME`). A running workload keeps the values it started with. Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime. Connections the app already has open keep working after `ALTER ROLE`; new ones fail until its redeploy finishes, so redeploy right away and rotate in a quiet window.
- **The admin secret is checked before FusionAuth starts.** A password outside 8-256 characters, an API key outside 12-191, an `email` that is not one address, or a `"` or `\` in the password or key stops the container before FusionAuth runs, so nothing is created. The logs name the key and the rule, never the value: `cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-fusionauth"} |= "kickstart-check"' --since 30m`. Fix the secret with `cpln secret edit my-fusionauth-admin`, then run `cpln workload force-redeployment RELEASE_NAME-fusionauth --gvc GVC_NAME`. The check also runs on upgrades, so an upgrading release's admin secret needs valid values too.
- **If a secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the containers never start. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-fusionauth --gvc GVC_NAME -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret, then run `cpln workload force-redeployment RELEASE_NAME-fusionauth --gvc GVC_NAME`.
- **(Only for database backups)** an AWS S3 or Google Cloud Storage bucket and a Control Plane cloud account — see [Backing Up Postgres](#backing-up-postgres).

## Configuration

```yaml
image: fusionauth/fusionauth-app:1.72.0 # the official FusionAuth image
admin:
  secretName: my-fusionauth-admin # PREREQUISITE dictionary secret (email, password, apiKey) — must exist BEFORE install
resources:
  cpu: 512m
  memory: 1024Mi
firewall:
  external:
    inboundAllowCIDR:
        - 0.0.0.0/0
    outboundAllowCIDR: [] # Set to 0.0.0.0/0 if communicating with an external IdP
  internal:
    type: same-gvc # options: same-gvc, same-org, workload-list
```

The `postgres` block configures the bundled database — the credentials secret it reads, resources, volume size and backups:

```yaml
postgres:
  image: postgres:19 # new installs; keep postgres:18 when upgrading a 2.x release (Upgrading from 2.x)
  config:
    credentialsSecretName: my-fusionauth-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10 # initial capacity in GiB (minimum is 10)
  backup:
    enabled: false
    schedule: "0 2 * * *"   # daily at 2am UTC
    provider: aws # Options: aws, gcp, or minio (minio keys go in a prerequisite secret — see the postgres template README)
```

The database volume is snapshotted daily at 03:00 UTC and each snapshot kept 7 days by default
(`postgres.volumeset.snapshots.schedule` and `retentionDuration`; `""` turns the schedule off).

## Getting Started

1. **Automatic Database Setup**: A PostgreSQL database is automatically created and connected to FusionAuth.

    - The database credentials come from the secret you created under [Prerequisites](#prerequisites), named by `postgres.config.credentialsSecretName`.

2. **Firewall Configuration**: By default, inbound traffic is open to all (`0.0.0.0/0`). If FusionAuth needs to communicate with external Identity Providers (e.g. Google OAuth), set `firewall.external.outboundAllowCIDR` to `0.0.0.0/0` or the specific CIDRs required by your IdP.

    - Use the FusionAuth admin panel to configure your IdP after deployment.

3. **Sign in**: open `https://CANONICAL_ENDPOINT/admin` and sign in with the `email` and `password` of your admin secret. The workload reports ready only once that administrator exists, so the setup wizard is never served. Change the password under your account in the admin UI if you like; editing the secret afterwards changes nothing.

4. **Setup and Integration**: create your application in the admin UI.

    - Configure your application with the corresponding `origin`, `redirect`, and `logout` URLs to your code
    - Be sure to configure your app's tenant to use the proper issuer for issuing tokens (e.g. `my-fusionauth-app.io`)

### The Kickstart API key

Kickstart creates one API key from the secret's `apiKey`, with authority over every endpoint and every tenant (FusionAuth requires the first key to be global). Treat it as a root credential:

1. Once you are signed in, create the keys your applications need under **Settings → API Keys**, each limited to the endpoints it calls (and to a tenant, if you use several).
2. Delete the Kickstart key there: it is the one described as *Created by Kickstart at install*. To rotate it instead, add a new global key and delete the old one.
3. Keep the admin secret in place: the workload reads it on every start. Its values are used only on an empty database, so after the key is deleted they open nothing.

## Backing Up Postgres

Set your desired backup schedule in the values file and configure your AWS S3 or GCS bucket. You can also set a prefix where your backups will be stored in the bucket.

### AWS S3

For the cron job to have access to a S3 bucket, ensure the following prerequisites are completed in your AWS account before installing:

1. Create your bucket. Update the value `bucket` to include its name and `region` to include its region.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Update the value `cloudAccountName`.

3. Create the backup IAM policy with the following JSON (replace `BUCKET_NAME`, and `PREFIX` with your `postgres.backup.aws.prefix`, e.g. `postgres/backups`). The job can write and read back its uploads to verify them, and cannot delete:

```JSON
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

4. Update `cloudAccountName` in your values file with the name of your Cloud Account.

5. Set `policyName` to match the policy created in step 3.

### GCS

For the cron job to have access to a GCS bucket, ensure the following prerequisites are completed in your GCP account before installing:

1. Create your bucket. Update the value `bucket` to include its name.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Update the value `cloudAccountName`.

**Important**: You must add the `Storage Admin` role to the created GCP service account. The chart then gives the backup job only Storage Object Creator and Storage Object Viewer on the bucket, so it cannot delete backups.

### Backup retention

Old backups are removed either by the postgres template's **retention cleanup** (`postgres.backup.retention`, AWS S3 and MinIO, with its own credential; see its [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention)) or by a **lifecycle rule** on the bucket (any provider). Use one, not both. For a lifecycle rule, expire objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

The rules below use the default prefix `postgres/backups/`; change it if you changed `postgres.backup.<provider>.prefix`.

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

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

### Restoring Backup

Run the following command from a client with access to the bucket and to the database (the internal hostname resolves only inside the GVC). Pick a backup with a `.manifest.json` next to it: the job writes one only after checking the upload. `USERNAME` and `PASSWORD` are the `username` and `password` keys of your database credentials secret (`cpln secret reveal my-fusionauth-db-credentials -o yaml`).
S3
```SH
export PGPASSWORD="PASSWORD"

aws s3 cp "s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" - \
  | gunzip \
  | psql \
      --host=RELEASE_NAME-postgres.GVC_NAME.cpln.local \
      --port=5432 \
      --username=USERNAME \
      --dbname=postgres

unset PGPASSWORD
```

GCS
```SH
export PGPASSWORD="PASSWORD"

gsutil cp "gs://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz" - \
  | gunzip \
  | psql \
      --host=RELEASE_NAME-postgres.GVC_NAME.cpln.local \
      --port=5432 \
      --username=USERNAME \
      --dbname=postgres

unset PGPASSWORD
```

**A replay adds what is missing; it does not roll data back.** It recreates roles, databases and tables
that no longer exist. Into a table that still exists it loads nothing (its `COPY` stops at the first row
that is already there) or, in a table without a primary key, adds every row a second time, and it resets
sequences to their backed-up values. `psql` still exits 0. A backup holds every database on the server,
so restore it onto a server without them: stop the applications, download the backup, drop each database
it holds, then replay it and read its errors:

```bash
export PGPASSWORD="PASSWORD"
H=RELEASE_NAME-postgres.GVC_NAME.cpln.local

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

The last command prints nothing when the restore is complete: `already exists` errors are for the role
the server keeps. Any other error line (`duplicate key value`, `permission denied`) is a part of the dump
that was not restored. Every database in the backup returns to its state at the time of the backup.

## Upgrading from 4.2.0

4.3.0 moves from the Control Plane-built image (`controlplanecorporation/fusionauth:0.2`, FusionAuth 1.60.2) to the official `fusionauth/fusionauth-app:1.72.0`, which fixes critical account-takeover vulnerabilities (FusionAuth 1.69.2 and 1.69.4). No values change: upgrade with the values you already use. If your values set `image`, change it to `fusionauth/fusionauth-app:1.72.0` or remove it; the chart refuses every `controlplanecorporation/fusionauth` tag and official tags older than 1.69.4.

- The first start of 1.72.0 applies FusionAuth's database migrations; your administrator, applications, users and API keys stay. An older FusionAuth cannot run on the migrated database, so take a backup first ([Backing Up Postgres](#backing-up-postgres)).
- FusionAuth 1.61 to 1.72 change behaviour your integrations may rely on: tenant-scoped API keys lose installation-wide and webhook endpoints (1.65, 1.66), JWT populate lambdas can no longer set `act` (1.70), authorized redirect URLs may not contain a fragment and the Device Authorization Grant applies the application's client authentication policy (1.71), and refresh tokens with neither a tenant nor an application are deleted (1.72). Check the [release notes](https://fusionauth.io/docs/release-notes) before you upgrade.
- FusionAuth 1.70 raised its default database pool from 20 to 40 connections per replica. The chart keeps 20 (`DATABASE_MAXIMUM_POOL_SIZE`), so three replicas stay within the bundled PostgreSQL's 100 connections.

## Upgrading from 4.0.0

4.1.0 moves the bundled PostgreSQL to template version 4.2.0 (from 4.1.0). Keep the same values file and secrets. With backups on, the backup job now verifies each upload and needs only write and read: to take delete away from it, replace the IAM policy's JSON with the one in [AWS S3](#aws-s3) step 3 (for MinIO, a new writer user and secret as in the postgres template's [Upgrading to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential); Google Cloud Storage: nothing to do). If you set `postgres.backup.image` yourself, use 19.2.0 or later.

## Upgrading from 3.0.0

4.0.0 requires the admin secret. Create it (all three keys, see [Prerequisites](#prerequisites)) and set `admin.secretName` before you upgrade; without it the new version waits for the secret and the previous one keeps serving.

- **A release whose setup wizard was finished** keeps its administrator, users and API keys. Kickstart sees them and does nothing, so the secret's values are not used; put your administrator's email in it and a fresh password and key anyway.
- **A 3.0.0 release that was ever public:** before upgrading, check **Users** for accounts with the admin role and **Settings → API Keys** for keys you did not create. If you find any, someone else claimed or used the install: reinstall rather than upgrade.
- **A release whose setup wizard was never finished** is open to whoever reaches it first. Before you finish the wizard, restrict `firewall.external.inboundAllowCIDR` to your own address (a `cpln helm upgrade` of the same 3.0.0 chart), or uninstall it and install 4.0.0 as a new release (this deletes its database volume, which holds nothing yet). Upgraded in place while unclaimed, the new version waits for the old one to run Kickstart, which it never does, and never becomes ready.
- The upgrade adds two secrets to the workload's access policy. The new version can wait about 10 minutes with `is not allowed to reveal the secret` in `cpln workload get-deployments RELEASE_NAME-fusionauth --gvc GVC_NAME -o yaml` while access propagates; it clears by itself, or run `cpln workload force-redeployment RELEASE_NAME-fusionauth --gvc GVC_NAME` after about 5 minutes. The previous version keeps serving meanwhile.
- FusionAuth now has a readiness check: a replica takes traffic only once its database answers and the admin UI leads to the sign-in page.

## Upgrading from 2.x

A 2.x release upgraded to 4.0.0 needs the admin secret too, and everything in [Upgrading from 3.0.0](#upgrading-from-3-0-0) applies to it. The rest of this section covers the database.

New installs run PostgreSQL 19. A 2.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran), and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, FusionAuth's startup script keeps waiting for its database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run:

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

**Or move to PostgreSQL 19 side by side** (FusionAuth gets a new endpoint and is down during the copy). FusionAuth keeps everything in its one database: users, applications, tenants and their issuer, signing keys, refresh tokens, themes and settings. There is no volume on the application tier, so the copy carries all of it:

1. Install this version as a NEW release in the same GVC with the **same** `postgres.config.credentialsSecretName` (the copied database role keeps the old password) and, if you set it, the same `image` as the old release. It needs its own admin secret (it can be the same one): Kickstart creates an administrator and API key in the new database, and the copy in step 3 replaces them with the old release's.
2. Once `NEW_RELEASE-fusionauth` is ready, stop both FusionAuth workloads, so nothing writes to either database (the databases keep running):

   ```bash
   cpln workload stop OLD_RELEASE-fusionauth --gvc GVC_NAME
   cpln workload stop NEW_RELEASE-fusionauth --gvc GVC_NAME
   ```

3. Replace the new release's database with the old one, from inside the new database container. The PostgreSQL 19 `pg_dump` reads the old server, `--clean --if-exists` first drops the objects both databases have (objects only the new database has stay), and `ON_ERROR_STOP` stops the copy at the first error instead of loading duplicate rows (if it stops on `cannot drop ... because other objects depend on it`, drop those objects in the new database and run it again):

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. Start the new FusionAuth (`cpln workload start NEW_RELEASE-fusionauth --gvc GVC_NAME`) and sign in to the admin UI with your existing administrator; your users, applications and API keys are there.
5. Point your applications at the new endpoint (or move your custom domain to it): OAuth2/OIDC clients, SAML service providers that use FusionAuth's metadata URL, and anything calling the API. The issuer is a tenant setting in the copied database, so tokens keep the same issuer. Users sign in again, because browser sessions are tied to the old host. Then uninstall the old release (this deletes its database volume).

## Upgrading from 2.4.1 or 2.4.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the `postgres` template requires on its own. Carrying the old key forward fails the render.

2.4.x created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or FusionAuth loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-fusionauth-db \
  --entry username=username --entry password='YOUR_CURRENT_PASSWORD' --entry database=test
```

(`username` and `test` were the 2.4.x defaults; use your own values if you overrode them.) Your current values are in `postgres.credentials` of the installed release, and also in the old secret (`cpln secret reveal my-fusionauth-db-credentials -o yaml`, or the name your release set in `credentialsSecretName`) until the upgrade deletes it. **If you installed 2.4.0 and never overrode the password, it is literally `password`** — put that in the new secret, and rotate it afterwards as described under [Prerequisites](#prerequisites).

Then upgrade with `postgres.config.credentialsSecretName` set to the new name and `postgres.credentials` removed.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so FusionAuth can briefly lose its database; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 2.3.x

`postgres.config.username`, `.password` and `.database` were removed. Put the values your database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys.

## Connecting

| What | Value |
|---|---|
| Admin UI and API | the canonical endpoint, since inbound defaults to `0.0.0.0/0` — read `status.canonicalEndpoint` from `cpln workload get RELEASE_NAME-fusionauth --gvc GVC_NAME -o yaml` |
| Internal (same GVC) | `RELEASE_NAME-fusionauth.GVC_NAME.cpln.local:9011` |
| Admin login | `email` / `password` from your `admin.secretName` secret, at `/admin` on the canonical endpoint |
| API key | `apiKey` from the same secret (global authority — replace and delete it, see [The Kickstart API key](#the-kickstart-api-key)) |
| Database credentials | `username` / `password` / `database` from your `postgres.config.credentialsSecretName` secret |

## Important Notes

- **Upgrading a 2.x release needs `postgres.image: postgres:18`** in your values on that and every later upgrade, or the database refuses to start (data untouched); moving the data to PostgreSQL 19 is a dump and restore into a new release. See [Upgrading from 2.x](#upgrading-from-2x).
- **Replace and delete the Kickstart API key after setup.** It has global authority over the FusionAuth API — see [The Kickstart API key](#the-kickstart-api-key).
- **Upgrading from 3.0.0 needs the admin secret first**, and a 3.0.0 release whose setup wizard was never finished must be claimed or reinstalled first — see [Upgrading from 3.0.0](#upgrading-from-300).
- **Create both prerequisite secrets before installing.** A missing prerequisite secret leaves the workloads waiting with zero log lines — see Prerequisites for how to diagnose it.
- **Rotating the database secret needs `ALTER ROLE` plus a forced redeployment** — Postgres keeps the password it was initialized with, and a running workload keeps the values it started with.
- **First boot waits on PostgreSQL by design.** The startup script polls for up to five minutes; a FusionAuth container that looks stuck early in an install is usually just waiting for the database.
- **Upgrading from 2.x turns on daily snapshots of the database volume.** Those versions never scheduled any. Set `postgres.volumeset.snapshots.schedule: ""` to keep them off.

## Links

- [FusionAuth Documentation](https://fusionauth.io/docs/)
- [FusionAuth Kickstart](https://fusionauth.io/docs/get-started/download-and-install/development/kickstart)
- [FusionAuth API keys](https://fusionauth.io/docs/apis/authentication#managing-api-keys)
- [FusionAuth configuration reference](https://fusionauth.io/docs/reference/configuration)
- [`postgres` template README (backups, restore)](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md)
