# Infisical

> **Upgrading from 2.0.0 or older:** add `INSTANCE_SETUP_TOKEN` to your keys secret **before** you upgrade —
> see [Upgrading from 2.0.0](#upgrading-from-200). From 1.x, the bundled database also needs
> `postgres.image: postgres:18` in your values — see [Upgrading from 1.x](#upgrading-from-1x). From 1.1.0, also
> create the database (and Redis) secrets first — see [Upgrading from 1.1.0](#upgrading-from-110).

Infisical is an open-source (MIT core) secrets-management platform: store, version, scope, and serve application secrets through a web UI and REST API. This template deploys a stateless Infisical server tier backed by Postgres (durable secret store) and Redis (cache + background-job queues).

## Architecture

- **Infisical server** — a `standard` HTTP workload (`RELEASE_NAME-infisical`, port 8080) serving the UI + API; scale with `infisical.replicas`. Runs DB migrations automatically on boot.
- **PostgreSQL** (`postgres` subchart, PostgreSQL 19) — durable store for all secrets, versions, projects, and users, encrypted with `ENCRYPTION_KEY`. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Redis + Sentinel** (`redis` subchart, HA) — cache and BullMQ job queues; connected Sentinel-aware (master `mymaster`). Required — Infisical will not boot without Redis.
- **Keys secret** (dictionary) — *not created by this template*; you create it before install. Holds Infisical's root-of-trust keys and the setup token that guards admin sign-up.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. Postgres initializes from it and Infisical connects with it.
- **Redis password secret** (dictionary, optional) — only when Redis auth is turned on; *not created by this template*. Redis, Sentinel and Infisical all read it.
- **Identity + policy** — grants the server `reveal` on exactly the secrets it reads.

## Prerequisites

**Two dictionary secrets must exist BEFORE you install.** They hold credentials and key material, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

**1. Database credentials** — the bundled Postgres initializes with these and Infisical connects with them:

```bash
cpln secret create-dictionary --name my-infisical-db-credentials \
  --entry username=infisical \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=infisical
```

Set `postgres.config.credentialsSecretName` to that name. Keep the password and database name URL-safe (letters, digits, `-`, `_`) — Infisical places them in a connection URL as-is. Postgres reads the secret only when its data directory is first initialized; see Important Notes for how to change the password later.

**2. Root-of-trust keys and setup token** — referenced by `secrets.name` (default `my-infisical-secrets`). `ENCRYPTION_KEY` and `AUTH_SECRET` are **write-once, never rotate** (rotating `ENCRYPTION_KEY` corrupts every stored secret; rotating `AUTH_SECRET` invalidates all sessions). `INSTANCE_SETUP_TOKEN` (6-32 characters) is what you enter on the admin sign-up page: until the first admin exists, Infisical refuses admin sign-up without it, so nobody who finds the endpoint before you can take the instance.

```bash
cpln secret create-dictionary --name my-infisical-secrets \
  --entry ENCRYPTION_KEY=$(openssl rand -hex 16) \
  --entry AUTH_SECRET=$(openssl rand -base64 32) \
  --entry INSTANCE_SETUP_TOKEN=$(openssl rand -hex 16)
```

**(Optional, only for authenticated SMTP)** a dictionary secret with `SMTP_USERNAME` + `SMTP_PASSWORD`, referenced via `smtp.auth.secretName`. Leave `smtp.auth.secretName` empty for unauthenticated relays / mail catchers.

```bash
cpln secret create-dictionary --name my-infisical-smtp \
  --entry SMTP_USERNAME=apikey --entry SMTP_PASSWORD=...
```

**(Optional, only for Redis auth)** a dictionary secret with the key `password`. Set `redis.redis.auth.fromSecret.enabled: true` and `redis.redis.auth.fromSecret.name` to its name; leave auth off for the authless default behind the same-GVC firewall.

```bash
cpln secret create-dictionary --name my-infisical-redis \
  --entry password="$(openssl rand -hex 24)"
```

**If a secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-infisical --gvc GVC_NAME -o yaml` (and `RELEASE_NAME-postgres` for the database secret, `RELEASE_NAME-redis` and `RELEASE_NAME-sentinel` for the Redis password secret; note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own, but Infisical can take up to about 12 minutes to serve again — poll rather than giving up — or skip the wait with `cpln workload force-redeployment`.

## Configuration

### Infisical server

```yaml
infisical:
  image: infisical/infisical:v0.167.21
  replicas: 1                 # proven single-replica shape; set >=2 for the HA tier
  siteUrl: ""                 # empty = derive from the canonical *.cpln.app endpoint; set (with https://) for a custom domain
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi   # 2Gi floor — boot migrations OOM at 1Gi on a cold multi-replica install
```

### Prerequisite secret

```yaml
secrets:
  name: my-infisical-secrets   # dictionary secret with ENCRYPTION_KEY, AUTH_SECRET + INSTANCE_SETUP_TOKEN — MUST exist before install
```

### SMTP / email (optional)

```yaml
smtp:
  enabled: false               # true = enable email invites, verification, password reset
  host: smtp.example.com
  port: 587
  fromAddress: no-reply@example.com
  fromName: Infisical
  requireTls: true             # STARTTLS; set false for a plaintext mail catcher
  auth:
    secretName: ""             # optional dictionary secret with SMTP_USERNAME + SMTP_PASSWORD; empty = no auth
```

### Access

```yaml
publicAccess:
  enabled: true                # HTTPS UI + API on the auto *.cpln.app endpoint; false = internal-only
internalAccess:
  type: same-gvc               # none | same-gvc | same-org | workload-list
  workloads: []                # used only with workload-list
```

### PostgreSQL

```yaml
postgres:
  image: postgres:19           # new installs; keep postgres:18 when upgrading a 1.x release (Upgrading from 1.x)
  config:
    credentialsSecretName: my-infisical-db-credentials  # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 1Gi
  volumeset:
    capacity: 10               # GiB (minimum 10)
```

The database volume is snapshotted daily at 03:00 UTC and each snapshot kept 7 days by default
(`postgres.volumeset.snapshots.schedule` and `retentionDuration`; `""` turns the schedule off).

### Redis

```yaml
redis:
  redis:
    replicas: 3
    auth:
      fromSecret:
        enabled: false         # true = require AUTH, with the password from the secret below (wired into Infisical as REDIS_PASSWORD)
        name: ""               # dictionary secret with the key `password`, e.g. my-infisical-redis — must exist BEFORE install
  sentinel:
    replicas: 3                # no `auth:` block — Sentinel auth (incl. a plaintext `auth.password`) is refused at render
```

## Connecting

| Target | Address | Credentials |
|---|---|---|
| Public UI + API | the canonical endpoint — read `status.canonicalEndpoint` (below) | admin account: see below |
| Internal (same GVC) | `http://RELEASE_NAME-infisical.GVC_NAME.cpln.local:8080` | account login / API token |
| Health | `GET /api/status` | none |
| PostgreSQL (internal) | `RELEASE_NAME-postgres.GVC_NAME.cpln.local:5432` | from your `postgres.config.credentialsSecretName` secret (`cpln secret reveal SECRET_NAME -o yaml`) |

The canonical `*.cpln.app` hostname appears under `status.canonicalEndpoint` (`cpln workload get RELEASE_NAME-infisical --gvc GVC_NAME -o yaml`).

**Create the admin account.** Open the endpoint; a new instance shows the admin sign-up page (`/admin/signup`). Read the setup token from your keys secret and enter it with your name, email and password:

```bash
cpln secret reveal my-infisical-secrets -o yaml   # data.INSTANCE_SETUP_TOKEN
```

Without the right token the page shows "The setup token is missing or incorrect." and nothing is created. Until the admin exists, ordinary email sign-up (`/signup`) is open too: anyone can request a verification code. With `smtp` off the code goes only to the Infisical log, so nobody can finish; with `smtp` on, an outsider can finish and keep a normal account with its own organization. Such an account is never a server admin, but it stays after setup, so with `smtp` on create the admin right after install and check Server Console > Resource Overview for users you don't know. Once the admin exists, Infisical ignores the token and closes open sign-up: other people join by invitation, unless the admin re-opens sign-up in the Server Console (General). Automation can create the admin with `POST /api/v1/admin/bootstrap` instead, sending the token as `setupToken` with `email`, `password` and `organization`.

## Upgrading from 3.0.0

3.1.0 moves the bundled PostgreSQL to template version 4.2.0 and the bundled Redis to 4.0.0. Keep the same values file and secrets; nothing else changes on upgrade.

- **Database backups are verified** (see [Backing up the bundled database](#backing-up-the-bundled-database)). If backups are on, you can also take the delete permission away from the backup credential, as in "Upgrading to 4.2.0" in the [`postgres` template README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md); the backups keep working with the credential you have.
- **The bundled Redis refuses public access without a password.** This template never turns it on; a values file that turns on public access for a Redis tier (`redis.redis.publicAccess` or `redis.sentinel.publicAccess`) without that tier's password is refused at render.

## Upgrading from 2.0.0

3.0.0 makes the setup token required and moves Infisical from v0.162.14 to v0.167.21.

1. **Check who is admin.** Through 2.0.0 the first visitor to a new instance became its admin. Sign in, open Server Console > Resource Overview and confirm that the only Server Admin is your own account. If anyone else is, treat the instance as compromised: do not upgrade it in place; rotate everything stored in it, and restore from a backup taken before that account appeared, or reinstall from scratch with a new keys secret.
2. **Add `INSTANCE_SETUP_TOKEN` to your keys secret before you upgrade.** Without it the new version stays unready with `CreateContainerConfigError: couldn't find key INSTANCE_SETUP_TOKEN in Secret …` (in `cpln workload get-deployments RELEASE_NAME-infisical --gvc GVC_NAME`) while the previous version keeps serving. Once you add the key, the new version takes over after a few minutes; `cpln workload force-redeployment RELEASE_NAME-infisical --gvc GVC_NAME` speeds that up. Your admin already exists, so the token is never asked for; it only has to be present (6-32 characters). In the editor, add one line under `data:` next to `ENCRYPTION_KEY` and `AUTH_SECRET` and leave those two untouched:

   ```bash
   openssl rand -hex 16                              # the value to add
   cpln secret edit my-infisical-secrets             # add the line  INSTANCE_SETUP_TOKEN: <value>
   cpln secret reveal my-infisical-secrets -o yaml   # three keys; ENCRYPTION_KEY and AUTH_SECRET unchanged
   ```

3. **Back up the database.** Infisical runs its schema migrations on the first boot of the new version and has no supported way back to v0.162.14 on the migrated database. Snapshot the database volume right before the upgrade (or run a dump as in [Backing up the bundled database](#backing-up-the-bundled-database)); going back means restoring it with 2.0.0:

   ```bash
   cpln volumeset snapshot create RELEASE_NAME-pg-vs --gvc GVC_NAME --snapshot-name before-infisical-3
   cpln volumeset snapshot get RELEASE_NAME-pg-vs --gvc GVC_NAME
   ```

   Repeat the `snapshot get` until `before-infisical-3` shows `Completed`; upgrade only then.

4. **Upgrade** with your usual values. With `infisical.replicas` of 2 or more, old and new replicas serve side by side for a moment and requests that land on an old one can fail until the rollout finishes.

What changes in Infisical between v0.162.14 and v0.167.21, from Infisical's release notes:

- **API calls that now fail:** creating a native integration (`POST /api/v1/integration`, 400: use Secret Syncs); reading audit logs through the API without a license that includes them (400; logs are still recorded); `selectedMfaMethod` on the organization API (use `allowedMfaMethods`); duplicate secret imports and a second active SSO method (409). A few narrower API moves (proxied services, LDAP config deletion, HPE iLO connections) are in the upgrade impact notes linked below.
- **SSO enforcement** moved to `PATCH /api/v1/organization/sso-settings`; the old route returns 200 without applying it. A new SAML, OIDC or LDAP config needs a verified email domain.
- **New limits:** a secret value holds at most 100 references, a comment 10,000 characters and metadata 50 entries; project access requests need a justification.
- **Access approval policies** move to a new model during the upgrade. Afterwards, look for policies it could not move and recreate them:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-infisical"} |= "policy not migrated"' --since 1h
   ```

- **Secret scanning** emails go to project admins only, not to commit authors who are plain members. TLS certificate auth rejects some certificate chains it accepted before.

The full per-release notes are in Infisical's [upgrade impact data](https://github.com/Infisical/infisical/tree/main/upgrade-impact/data/releases).

## Upgrading from 1.x

New installs run PostgreSQL 19. A 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran), and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, Infisical cannot reach its database, and the logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18:** run the upgrade with the image pinned, and keep `postgres.image: postgres:18` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). The Console upgrade wizard keeps the installed image for you.

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set postgres.image=postgres:18
```

**Rename the Redis and Sentinel limits:** 2.0.0 moves the bundled Redis to template version 3.9.2, which names the limits `maxCpu`/`maxMemory`. A values file that still sets `redis.redis.resources.cpu`/`memory` or `redis.sentinel.resources.cpu`/`memory` is refused at render, before anything changes; rename them. The Console upgrade wizard renames them for you. Redis stays on `redis:7.4`.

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

**Or move to PostgreSQL 19 side by side** (Infisical gets a new endpoint; secret reads and writes pause during the copy):

1. Install this version as a NEW release in the same GVC with the **same** `secrets.name` and the same `postgres.config.credentialsSecretName` (plus your `smtp` and Redis password settings); add `INSTANCE_SETUP_TOKEN` to the keys secret first, as in [Upgrading from 2.0.0](#upgrading-from-200). The keys secret is what matters: every stored secret is encrypted with its `ENCRYPTION_KEY`, so a new release with new keys reads none of the copied data. Infisical initializes an empty database in the new release; do not sign up there.
2. Stop both Infisical workloads, so nothing writes to either database (the databases keep running): `cpln workload stop OLD_RELEASE-infisical --gvc GVC_NAME` and `cpln workload stop NEW_RELEASE-infisical --gvc GVC_NAME`.
3. Replace the new release's database with the old one, from inside the new PostgreSQL container. The PostgreSQL 19 `pg_dump` reads the old server, `--clean --if-exists` first drops the objects both databases have (objects only the new database has stay), and `ON_ERROR_STOP` stops the copy at the first error instead of loading duplicate rows. If it stops on `cannot drop ... because other objects depend on it`, drop those objects in the new database and run it again. Everything Infisical keeps is in this one database:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. Clear the new release's Redis, which still caches the empty install's settings and permissions, on the node that is currently the master (`LOCATION` is your GVC's location; nodes are numbered from 0 up to `redis.redis.replicas` minus one). Redis holds only caches and job queues, so nothing in the old Redis needs copying; jobs still queued there when you stopped Infisical are not carried over.

   ```bash
   for i in 0 1 2; do
     cpln workload exec NEW_RELEASE-redis --gvc GVC_NAME --location LOCATION --container redis \
       --replica "NEW_RELEASE-redis-$i" -- sh -c \
       'a=${CUSTOM_REDIS_PASSWORD:+-a $CUSTOM_REDIS_PASSWORD}; if redis-cli --no-auth-warning $a ROLE | head -1 | grep -qx master; then redis-cli --no-auth-warning $a FLUSHALL; fi'
   done
   ```

5. Start the new Infisical (`cpln workload start NEW_RELEASE-infisical --gvc GVC_NAME`), sign in with your existing account and check your projects and secrets. Then point everything that calls Infisical at the new endpoint, or move your custom domain and `infisical.siteUrl` to the new release: the CLI (`INFISICAL_API_URL` / `--domain`), SDKs, agents and operators, and the redirect URLs registered with any SSO or OAuth provider. Users, machine identities and their credentials are in the copied database; users sign in again on the new endpoint.
6. Uninstall the old release (this deletes its volumes).

## Upgrading from 1.1.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the `postgres` template requires on its own. Carrying the old key forward fails the render.

1.1.0 created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Infisical loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-postgres-credentials \
  --entry username=infisical --entry password='YOUR_CURRENT_PASSWORD' --entry database=infisical
```

Then upgrade with `postgres.config.credentialsSecretName` set to that name and `postgres.credentials` removed. Your current values are in `postgres.credentials` of the 1.1.0 release, and also in the old secret (`cpln secret reveal my-infisical-db-credentials -o yaml`, or the name your release set in `credentialsSecretName`) until the upgrade deletes it.

`redis.redis.auth.password` was removed the same way. With Redis auth off (the default) just delete the block. With it on, this upgrade deletes the `RELEASE_NAME-redis-auth-password` secret 1.1.0 had the redis chart create, so first create one under a **new** name holding your **current** Redis password:

```bash
cpln secret create-dictionary --name RELEASE_NAME-infisical-redis --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Your current password is `redis.redis.auth.password.value` of the 1.1.0 release, and also in `cpln secret reveal RELEASE_NAME-redis-auth-password -o yaml` until the upgrade deletes it. Upgrade with `redis.redis.auth.fromSecret.enabled: true`, `redis.redis.auth.fromSecret.name` set to the new name, and the `redis.redis.auth.password` block removed.

The upgrade restarts the bundled PostgreSQL (and, with auth on, Redis) too, since they now read the new secrets, so Infisical loses its database for up to about two minutes; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.0.0

`postgres.config.username`, `.password` and `.database` were removed. Put the values your database was initialized with into the database credentials secret under Prerequisites (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. The keys secret is unchanged.

## Rotating the Redis password

Only with Redis auth on. Redis keeps no password on disk, but a running Sentinel holds the one it started with, so a new password is applied live in three places before Infisical restarts. Each Redis node first accepts both passwords, which keeps replication and every connected client working throughout. `rx` and `sx` run a command on one Redis node or Sentinel (`LOCATION` is your GVC's location; nodes and Sentinels are numbered from 0 up to `redis.redis.replicas` and `redis.sentinel.replicas` minus one):

```bash
rx() { cpln workload exec RELEASE_NAME-redis --gvc GVC_NAME --location LOCATION \
  --container redis --replica "RELEASE_NAME-redis-$1" -- "${@:2}"; }
sx() { cpln workload exec RELEASE_NAME-sentinel --gvc GVC_NAME --location LOCATION \
  --container sentinel --replica "RELEASE_NAME-sentinel-$1" -- "${@:2}"; }
# 1. On EVERY Redis node: accept the new password alongside the old one, and replicate with it
rx 0 redis-cli --no-auth-warning -a OLD_PASSWORD ACL SETUSER default ">NEW_PASSWORD"
rx 0 redis-cli --no-auth-warning -a OLD_PASSWORD CONFIG SET masterauth NEW_PASSWORD
# 2. On EVERY Sentinel
sx 0 redis-cli -p 26379 SENTINEL SET mymaster auth-pass NEW_PASSWORD
# 3. Put the new password in the secret and read it back
cpln secret edit SECRET_NAME
cpln secret reveal SECRET_NAME -o yaml
# 4. Restart Infisical, which keeps the old password until it restarts
cpln workload force-redeployment RELEASE_NAME-infisical --gvc GVC_NAME
# 5. Once get-deployments shows a higher version, alone and ready: retire the old password on EVERY Redis node
rx 0 redis-cli --no-auth-warning -a NEW_PASSWORD ACL SETUSER default "<OLD_PASSWORD"
```

Infisical is briefly unavailable while it restarts (with `infisical.replicas` of 2 or more it rolls one replica at a time). Redis and Sentinel need no restart: when they next start they read the new password from the secret.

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
      policyName: my-postgres-backup-policy   # IAM policy for the backup job: write + read, no delete
      prefix: postgres/backups
```

Enabling it adds one `cron` workload that runs `pg_dumpall` and uploads a gzipped dump. The
bundled database's identity picks up the bucket-scoped policy automatically.

For the bucket, cloud account and IAM policy setup — including the exact policy JSON per
provider — follow the Backup Prerequisites section of the [`postgres` template docs](https://docs.controlplane.com/template-catalog/templates/postgres#backup-prerequisites).

**Only a dump with a manifest is a backup.** Each run checks the upload (size, checksum, gzip
stream, a complete dump) and only then writes `<backup>.sql.gz.manifest.json` next to it. Restore
from a dump that has one; a dump without one is a failed run (or was taken before 3.1.0).

To delete old backups, use the postgres template's retention cleanup (`postgres.backup.retention`, AWS S3 and MinIO) or a lifecycle rule on the bucket; see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention).

## Important Notes

- **Both prerequisite secrets must exist before install** — the keys secret (`secrets.name`, with all three keys) and the database credentials secret (`postgres.config.credentialsSecretName`) — and so must the Redis password secret when Redis auth is on. A missing secret wedges the deployment with zero log lines; see Prerequisites for how to diagnose it.
- **`ENCRYPTION_KEY` and `AUTH_SECRET` are write-once — never rotate them.** `ENCRYPTION_KEY` encrypts every stored secret; `AUTH_SECRET` signs all sessions. A database copied into another release is readable only with the same keys secret. Leave the key rotation under Server Console > Encryption alone too: this template keeps one `ENCRYPTION_KEY` in the keys secret, and older versions cannot read a rotated key.
- **Upgrading a 1.x release needs `postgres.image: postgres:18`** in your values on that and every later upgrade, or the database refuses to start (data untouched); moving the data to PostgreSQL 19 is done in place with `postgres.majorUpgrade.enabled`, or by a copy into a new release with the same keys secret. See [Upgrading from 1.x](#upgrading-from-1x).
- **Changing the database password is a database change first.** Editing the secret alone does nothing to the database, and a running workload keeps the values it started with. Run `ALTER ROLE <username> PASSWORD '...'` in PostgreSQL, then `cpln secret edit SECRET_NAME`, then right away `cpln workload force-redeployment RELEASE_NAME-infisical --gvc GVC_NAME`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.
- **Admin sign-up needs the setup token** (`INSTANCE_SETUP_TOKEN` in the keys secret) until the first admin exists; after that Infisical closes open sign-up by itself. Re-opening it in the Server Console (General) lets anyone who reaches the endpoint create an account.
- **Redis is required, not optional** — Infisical will not boot without it; the template hard-wires the Sentinel dependency (authless behind the same-GVC firewall by default).
- **Stored secrets live in Postgres and survive an app restart/reinstall** — to wipe all data you must also reinstall the Postgres dependency (its volumeset).
- **Set `smtp.requireTls: false` for a plaintext mail catcher** (e.g. Mailpit); real providers on port 587 need it left `true`.
- **First boot takes ~2–5 minutes** — the app waits for Postgres to finish initializing and runs its migrations, logging transient `ECONNRESET` / "Boot up migration failed" retries in the meantime. This is normal; it becomes `ready` once migrations complete.
- **Upgrading from 1.x turns on daily snapshots of the database volume.** Those versions never scheduled any. Set `postgres.volumeset.snapshots.schedule: ""` to keep them off.

## Links

- [Infisical docs](https://infisical.com/docs/documentation/getting-started/introduction)
- [Self-hosting configuration (env vars)](https://infisical.com/docs/self-hosting/configuration/envars)
- [Standalone deployment](https://infisical.com/docs/self-hosting/deployment-options/standalone-infisical)
- [SMTP configuration](https://infisical.com/docs/self-hosting/configuration/envars#email-service)
- [GitHub](https://github.com/Infisical/infisical)
