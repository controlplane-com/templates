# ToolJet

> **Upgrading from 1.x:** new installs run the bundled database on PostgreSQL 19. A 1.x release's data is
> PostgreSQL 16, so upgrade it with `postgres.image: postgres:16` in your values, or move the data to 19 — see
> [Upgrading from 1.x](#upgrading-from-1x).

ToolJet is an open-source low-code platform for building internal tools: a visual app builder with 50+ datasource connectors, workflows, and the built-in ToolJet Database. This template deploys the ToolJet server (with its in-image PostgREST and workflow worker) backed by Postgres, with optional Redis for multi-replica scaling.

## Architecture

- **ToolJet server** — a `standard` HTTP workload (`RELEASE_NAME-tooljet`, port 3000) serving the UI + API, private until you turn on `publicAccess`; scale with `tooljet.replicas`. Runs DB migrations automatically on boot. PostgREST (ToolJet Database API) and a fallback Redis run inside the container — no extra workloads.
- **PostgreSQL** (`postgres` subchart 4.3.0, PostgreSQL 19) — one instance, three databases, all auto-created on first boot: `tooljet` (apps, users, encrypted datasource creds), `tooljet_db` (the ToolJet Database, with one schema and one login role per workspace) and `sample_db` (ToolJet's sample data source). A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Redis + Sentinel** (`redis` subchart, optional) — shared job queue + multiplayer coordination; required when `tooljet.replicas >= 2`. Pinned to one data node + one sentinel.
- **Keys secret** (dictionary) — *not created by this template*; you create it before install. Holds ToolJet's root-of-trust keys.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. Postgres initializes from it and ToolJet connects with it.
- **Redis password secret** (dictionary, optional) — *not created by this template*; only when you turn Redis auth on.
- **Identity + policy** — grants the server `reveal` on exactly the secrets it reads.

## Prerequisites

**Two dictionary secrets must exist BEFORE you install.** They hold credentials and key material, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

- **Database credentials** — the bundled Postgres initializes with these and ToolJet connects with them (it creates its `tooljet_db` database alongside):

  ```bash
  cpln secret create-dictionary --name my-tooljet-db-credentials \
    --entry username=tooljet \
    --entry password="$(openssl rand -hex 24)" \
    --entry database=tooljet
  ```

  Set `postgres.config.credentialsSecretName` to that name. Keep the password URL-safe (letters, digits, `-`, `_`) — ToolJet places it in a connection URL as-is. Postgres reads the secret only when its data directory is first initialized; see Important Notes for how to change the password later.

- **Root-of-trust keys** — the server references them by name (`secrets.name`, default `my-tooljet-secrets`). It must be a **dictionary** secret containing ToolJet's root-of-trust keys (the same three keys upstream's setup scripts generate). `SECRET_KEY_BASE` and `LOCKBOX_MASTER_KEY` are **write-once — never rotate** (rotating `LOCKBOX_MASTER_KEY` corrupts every stored datasource credential):
  - `SECRET_KEY_BASE` — `openssl rand -hex 64`
  - `LOCKBOX_MASTER_KEY` — `openssl rand -hex 32`
  - `PGRST_JWT_SECRET` — `openssl rand -hex 32`

  ```bash
  cpln secret create-dictionary --name my-tooljet-secrets \
    --entry SECRET_KEY_BASE=$(openssl rand -hex 64) \
    --entry LOCKBOX_MASTER_KEY=$(openssl rand -hex 32) \
    --entry PGRST_JWT_SECRET=$(openssl rand -hex 32)
  ```

  **(Optional, only for authenticator-app 2FA, `mfa.enabled: true`)** the same secret also holds `MFA_MASTER_SECRET` (`openssl rand -hex 32`); add `--entry MFA_MASTER_SECRET=$(openssl rand -hex 32)` to the command above. To add it to an existing secret, export it with `cpln secret reveal my-tooljet-secrets -o yaml > secret.yaml`, add the key under `data:`, then `cpln apply -f secret.yaml`; leave every other key as it is. It is **write-once once anyone enrols**: ToolJet derives each user's authenticator code from it, so a new value breaks every enrolled authenticator.

- **(Optional, only for authenticated SMTP)** a dictionary secret with `SMTP_USERNAME` + `SMTP_PASSWORD`, referenced via `smtp.auth.secretName`. Leave `smtp.auth.secretName` empty for unauthenticated relays / mail catchers. **Decide before installing:** a first-boot migration seeds the SMTP settings — they only take effect when configured at initial install; enabling them via a later upgrade has no effect.

  ```bash
  cpln secret create-dictionary --name my-tooljet-smtp \
    --entry SMTP_USERNAME=apikey --entry SMTP_PASSWORD=...
  ```

- **(Optional, only with Redis auth on)** a dictionary secret with the key `password`, referenced via `redis.redis.auth.fromSecret.name` (with `redis.redis.auth.fromSecret.enabled: true`). Redis, its Sentinel and ToolJet all read it:

  ```bash
  cpln secret create-dictionary --name my-tooljet-redis \
    --entry password="$(openssl rand -hex 24)"
  ```

  Redis keeps no password on disk, so changing it later follows [Rotating the Redis password](#rotating-the-redis-password).

**If a secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-tooljet --gvc GVC_NAME -o yaml` (and `RELEASE_NAME-postgres` for the database secret, `RELEASE_NAME-redis` for the Redis secret; note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own; it can take several minutes to serve again, so poll until it does, or skip the wait with `cpln workload force-redeployment`.

## Configuration

### ToolJet server

```yaml
tooljet:
  image: tooljet/tooljet:v3.21.107-lts
  replicas: 1                 # >=2 requires redis.enabled=true
  host: ""                    # empty = http://localhost:3000 while private, the canonical *.cpln.app endpoint once public; set (with https://) for a custom domain
  allowSignups: false         # false = invited users only; true = ToolJet's own sign-up settings decide (off until an admin turns them on)
  ssrfProtection: true        # an install upgraded from 3.2.0 or earlier turns SSRF protection on (false keeps it off); new installs are always on
  resources:
    minCpu: 500m
    maxCpu: 2000m
    minMemory: 1Gi
    maxMemory: 4Gi   # do not lower — first-boot migrations OOM below this
```

**SSRF protection** blocks data source and workflow requests to private, loopback, link-local and cloud metadata addresses: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `127.0.0.0/8`, `169.254.0.0/16` (including `169.254.169.254`), `100.64.0.0/10` and other reserved ranges, a host name that resolves to one of them (`localhost` and internal `*.cpln.local` names included), and the `file`, `gopher`, `dict`, `ftp`, `jar`, `data` and `javascript` schemes. Connections to built-in database data sources (PostgreSQL, MySQL, MariaDB, SQL Server, Oracle, MongoDB, Redis and a few more) are not checked, so a database in your GVC still connects by its `*.cpln.local` name. For an HTTP-based data source inside Control Plane (a REST API or GraphQL service at `http://WORKLOAD.GVC_NAME.cpln.local:PORT`), a Super Admin adds the exact host name, IP or CIDR range under **Settings → Security → Outbound requests** (no wildcards; up to 200 entries). ToolJet keeps the on/off switch and the allowlist in its database and applies a change within 30 seconds; `tooljet.ssrfProtection` only decides the starting value for a release upgraded from 3.2.0 or earlier.

### Prerequisite secret

```yaml
secrets:
  name: my-tooljet-secrets    # dictionary secret with SECRET_KEY_BASE + LOCKBOX_MASTER_KEY + PGRST_JWT_SECRET — MUST exist before install
```

### Two-factor authentication (optional)

```yaml
mfa:
  enabled: false              # true = authenticator-app 2FA; the keys secret must also hold MFA_MASTER_SECRET (write-once once users enrol)
```

With it off, ToolJet refuses to turn on authenticator-app 2FA. Add the key to the keys secret first (see Prerequisites), then install or upgrade with `mfa.enabled: true`; a missing key holds the deployment like a missing secret.

### SMTP / email (optional)

```yaml
smtp:
  enabled: false              # true = enable email invites and password reset
  host: smtp.example.com      # SMTP server host
  port: 587
  fromEmail: no-reply@example.com
  auth:
    secretName: ""            # optional dictionary secret with SMTP_USERNAME + SMTP_PASSWORD; empty = no auth
```

### Access

```yaml
publicAccess:
  enabled: false              # true = HTTPS UI + API on the auto *.cpln.app endpoint; turn on after the first sign-in
internalAccess:
  type: same-gvc              # none | same-gvc | same-org | workload-list
  workloads: []               # used only with workload-list
```

### PostgreSQL

```yaml
postgres:
  image: postgres:19          # new installs; keep postgres:16 when upgrading a 1.x release (Upgrading from 1.x)
  config:
    credentialsSecretName: my-tooljet-db-credentials  # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 1Gi
  volumeset:
    capacity: 10              # GiB (minimum 10)
    snapshots:
      schedule: "0 3 * * *"   # snapshots of the database volume, daily at 3am UTC, kept 7 days; "" turns them off
```

### Redis (optional — required for replicas >= 2)

```yaml
redis:
  enabled: false              # false = single replica uses the Redis bundled in-image
  redis:
    replicas: 1               # keep at 1 — ToolJet is not Sentinel-aware
    auth:
      fromSecret:
        enabled: false        # true = require AUTH (Redis, Sentinel and ToolJet read the secret below)
        name: ""              # prerequisite dictionary secret (key: password); used only when enabled
  sentinel:
    replicas: 1
```

## Connecting

| Target | Address | Credentials |
|---|---|---|
| UI from your machine | `cpln port-forward RELEASE_NAME-tooljet 3000:3000 --gvc GVC_NAME`, then `http://localhost:3000` | account login (the first account becomes Super Admin, see [First sign-in](#first-sign-in)) |
| Public UI + API (`publicAccess.enabled: true`) | the canonical endpoint — read `status.canonicalEndpoint` (below) | account login |
| Internal (same GVC) | `http://RELEASE_NAME-tooljet.GVC_NAME.cpln.local:3000` | account login |
| Health | `GET /api/health` | none |
| PostgreSQL (internal) | `RELEASE_NAME-postgres.GVC_NAME.cpln.local:5432` | from your `postgres.config.credentialsSecretName` secret (`cpln secret reveal SECRET_NAME -o yaml`) |

The canonical `*.cpln.app` hostname appears under `status.canonicalEndpoint` (`cpln workload get RELEASE_NAME-tooljet --gvc GVC_NAME -o yaml`).

## First sign-in

Until an account exists, whoever opens ToolJet first creates the **Super Admin**, so the UI starts private. Create yours over a port-forward, then make it public:

1. Install with the defaults (leave `tooljet.host` empty: while ToolJet is private it then uses `http://localhost:3000`, and the UI sends a browser on any other address to `tooljet.host`) and wait until `RELEASE_NAME-tooljet` is ready (`cpln workload get-deployments RELEASE_NAME-tooljet --gvc GVC_NAME`).
2. Forward the UI to your machine and leave it running:

   ```bash
   cpln port-forward RELEASE_NAME-tooljet 3000:3000 --gvc GVC_NAME
   ```

3. Open `http://localhost:3000` in Chrome, Edge or Firefox and complete the setup, then stop the port-forward. The setup has four steps: the admin account, your company, your workspace, and a sample application. Finish all four, through the last one: if you stop earlier, every page sends you back to `/setup`, and the setup cannot be done again because the admin account already exists.
4. To reach ToolJet from the internet, add public access to the values file you install with, and keep it there for every later upgrade (`cpln helm upgrade` does not reuse the installed values, so a values file without it makes ToolJet private again):

   ```yaml
   publicAccess:
     enabled: true
   ```

   Leave `tooljet.host` empty to have ToolJet switch its links to the canonical endpoint, or set it to your custom domain (with `https://`). Then upgrade with that file:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml
   ```

   The firewall change can take several minutes to apply; retry the canonical endpoint (`status.canonicalEndpoint`) or your `tooljet.host` until it answers, then sign in there.

Once the Super Admin exists, a second setup is refused. Self sign-up is off (`tooljet.allowSignups: false`), so new users join only by invitation. Add them under Workspace settings → Users; without SMTP no email is sent, so copy each new user's invitation link from their row (Copy invitation link) and send it to them. The link carries ToolJet's own address (`http://localhost:3000` while private), so send links once ToolJet is public. With `allowSignups: true`, anyone who can reach ToolJet can create an account with a password and joins your workspace as an end user, whatever ToolJet's own sign-up settings show. Sign-in through an SSO provider you configure follows that workspace's own SSO sign-up setting, not `allowSignups`.

## Rotating the Redis password

Only with Redis auth on. Redis keeps no password on disk, but a running Sentinel holds the one it started with, so a new password is applied live in three places before ToolJet restarts. Each Redis node first accepts both passwords, which keeps replication and every connected client working throughout. `rx` and `sx` run a command on one Redis node or Sentinel (`LOCATION` is your GVC's location; nodes and Sentinels are numbered from 0 up to `redis.redis.replicas` and `redis.sentinel.replicas` minus one):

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
# 4. Restart ToolJet, which keeps the old password until it restarts
cpln workload force-redeployment RELEASE_NAME-tooljet --gvc GVC_NAME
# 5. Once get-deployments shows a higher version, alone and ready: retire the old password on EVERY Redis node
rx 0 redis-cli --no-auth-warning -a NEW_PASSWORD ACL SETUSER default "<OLD_PASSWORD"
```

ToolJet is briefly unavailable while it restarts (with `tooljet.replicas` of 2 or more it rolls one replica at a time). Redis and Sentinel need no restart: when they next start they read the new password from the secret.

## Upgrading from 3.2.0

3.3.0 moves ToolJet to `v3.21.107-lts`, which fixes a sign-in-with-SSO account takeover by a matching email address and about 20 other security advisories. Keep the same values file and secrets.

1. **Back up the database first** (see [Backing up the bundled database](#backing-up-the-bundled-database)): the first boot of the new image runs its database migrations before it serves, and there is no way back to 3.20 on migrated data.
2. Upgrade as usual. ToolJet is unavailable while the new replica migrates and starts.
3. **Self sign-up follows ToolJet's settings.** With `tooljet.allowSignups: true`, 3.2.0 let anyone sign up whatever ToolJet's sign-up settings said; 3.21 applies those settings, which are off unless an admin turned them on. With `allowSignups: false` (the default) nothing changes: invited users only.
4. **Authenticator-app 2FA is new in ToolJet 3.21** and needs a `MFA_MASTER_SECRET`. To offer it, add that key to the keys secret before the upgrade and set `mfa.enabled: true` (see [Two-factor authentication](#two-factor-authentication-optional)); otherwise leave it off.
5. **SSRF protection turns on** (`tooljet.ssrfProtection: true`). If an app queries an HTTP-based data source at an internal address (`*.cpln.local` or a private IP), add that host under **Settings → Security → Outbound requests** after the upgrade, or its queries fail with `Requests to HOST are blocked`. Database data sources are not affected. To keep the old behaviour, set `tooljet.ssrfProtection: false` for this upgrade; you can turn it on later in the same settings page.

## Upgrading from 3.0.0

3.1.0 moves the bundled PostgreSQL to template version 4.2.0 and the optional bundled Redis to 4.0.0. Keep the same values file and secrets; nothing else changes on upgrade.

- **Database backups are verified** (see [Backing up the bundled database](#backing-up-the-bundled-database)). If backups are on, you can also take the delete permission away from the backup credential, as in "Upgrading to 4.2.0" in the [`postgres` template README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md); the backups keep working with the credential you have.
- **The bundled Redis refuses public access without a password.** This template never turns it on; a values file that turns on public access for a Redis tier (`redis.redis.publicAccess` or `redis.sentinel.publicAccess`) without that tier's password is refused at render.

## Upgrading from 2.0.0

**Self sign-up is now off.** 2.0.0 let anyone who reached ToolJet create an account in your workspace, even with sign-up turned off in ToolJet's settings. 3.0.0 accepts invited users only (`tooljet.allowSignups: false`). Accounts created before the upgrade stay: review them under Workspace settings → Users and archive any you did not invite.

**Public access is now off by default.** `publicAccess.enabled` is now `false`. `cpln helm upgrade` does not reuse the installed values, so a 2.0.0 release that kept the public default and is upgraded with a values file that does not set it **becomes private**: its public endpoint stops serving ToolJet (it answers `403`), and the data is untouched. To keep it public, add this to your values file before upgrading, and keep it there for every later upgrade. That is safe on an existing release: its Super Admin already exists, so nobody can claim the instance.

```yaml
publicAccess:
  enabled: true
```

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml
```

The Console upgrade wizard keeps the installed setting for you. If a release turned private by accident, add the setting to your values file and upgrade again; the endpoint can take several minutes to answer again, so retry until it does.

## Upgrading from 1.x

New installs of this version run the bundled PostgreSQL on 19. A 1.x release's data directory was created by PostgreSQL 16, and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, ToolJet waits for its database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 16:** run the upgrade with the image pinned, and keep `postgres.image: postgres:16` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). The Console upgrade wizard keeps the installed image for you. If an upgrade already ran without the pin, run it again with the pin; the database comes back on its data.

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set postgres.image=postgres:16
```

**Rename the Redis and Sentinel limits:** since 2.0.0 the bundled Redis is template version 3.9.2, which names the limits `maxCpu`/`maxMemory`. A values file that still sets `redis.redis.resources.cpu`/`memory` or `redis.sentinel.resources.cpu`/`memory` is refused at render, before anything changes; rename them. The Console upgrade wizard renames them for you. Redis stays on `redis:7.4`.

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

**Or move to PostgreSQL 19 side by side** (ToolJet gets a new endpoint and cannot write while the copy runs). Everything ToolJet keeps is in PostgreSQL: the app database, the ToolJet Database (`tooljet_db`, with a schema and a login role per workspace whose passwords ToolJet stores encrypted with `LOCKBOX_MASTER_KEY`) and `sample_db`. `pg_dumpall` copies all three databases and every role with its password, so the workspaces' roles keep working:

1. Install this version as a **new release** in the same GVC with the **same** `secrets.name` (its `LOCKBOX_MASTER_KEY` decrypts the stored datasource credentials and workspace role passwords) and the **same** `postgres.config.credentialsSecretName`. Keep its public access off (the default) until step 5: until the copy brings in your existing Super Admin, anyone who reaches it could claim it. Wait until `NEW_RELEASE-tooljet` is ready; do not complete its setup.
2. Let running workflows finish (jobs still queued in the old release's Redis are not copied), then stop ToolJet in both releases (the databases keep running):

   ```bash
   cpln workload stop OLD_RELEASE-tooljet NEW_RELEASE-tooljet --gvc GVC_NAME
   ```

   The command returns before ToolJet's replicas close their database connections, and step 3 fails with `database "tooljet" is being accessed by other users` while any remain. Wait until both servers report none:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'q="select count(*) from pg_stat_activity where datname in ($(printf "\x27tooljet\x27,\x27tooljet_db\x27"))"; export PGPASSWORD="$POSTGRES_PASSWORD"
      until [ "$(psql -U "$POSTGRES_USER" -d postgres -tAc "$q")$(psql -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d postgres -tAc "$q")" = 00 ]; do sleep 5; done; echo no connections left'
   ```

3. Replace the new release's databases and roles with the old ones, from inside the new database container. The PostgreSQL 19 `pg_dumpall` reads the old server, and `--clean --if-exists` first drops the databases the new ToolJet created. Two errors about your own database user are expected and harmless: `current user cannot be dropped` and `role "USERNAME" already exists`.

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dumpall -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" --clean --if-exists | psql -U "$POSTGRES_USER" -d postgres -q'
   ```

4. Start the new release, then sign in with your existing account over a port-forward (`cpln port-forward NEW_RELEASE-tooljet 3000:3000 --gvc GVC_NAME`, then `http://localhost:3000`) and check your apps, data sources and ToolJet Database tables:

   ```bash
   cpln workload start NEW_RELEASE-tooljet --gvc GVC_NAME
   ```

5. Make the new release public: add `publicAccess.enabled: true` to its values file and upgrade it with that file, as in [First sign-in](#first-sign-in), step 4. Point your users at the new URL. With `tooljet.host` set to a custom domain, move the domain to the new release and keep the same `tooljet.host`; otherwise update the redirect URLs registered with any SSO or OAuth provider to the new endpoint. Then uninstall the old release.

## Upgrading from 1.2.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the `postgres` template requires on its own. Carrying the old key forward fails the render.

1.2.0 created the database secret itself (and a second copy, `RELEASE_NAME-tooljet-db`), so **this upgrade deletes both**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or ToolJet loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-postgres-credentials \
  --entry username='YOUR_CURRENT_USERNAME' --entry password='YOUR_CURRENT_PASSWORD' --entry database='YOUR_CURRENT_DATABASE'
```

Then upgrade with `postgres.config.credentialsSecretName` set to that name and `postgres.credentials` removed. Your current values are in `postgres.credentials` of the 1.2.0 release, and also in the old secret named by its `postgres.config.credentialsSecretName` (`cpln secret reveal SECRET_NAME -o yaml`) until the upgrade deletes it.

**If you ran 1.2.0 with Redis auth on**, `redis.redis.auth.password` was removed too (carrying it forward fails the render), and the chart-created `RELEASE_NAME-redis-auth-password` secret is deleted by the upgrade. Copy your current Redis password into a secret under a **new** name first:

```bash
cpln secret reveal RELEASE_NAME-redis-auth-password -o yaml
cpln secret create-dictionary --name RELEASE_NAME-tooljet-redis \
  --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Then also set `redis.redis.auth.fromSecret.enabled: true` and `redis.redis.auth.fromSecret.name` to the new name, and remove `redis.redis.auth.password`. With Redis auth off in 1.2.0 (the default), just remove `redis.redis.auth.password` from your values.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so ToolJet briefly loses its database; it reconnects by itself. The new version of a workload can also wait several minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.0.0

`postgres.config.username`, `.password` and `.database` were removed. Put the values your database was initialized with into the database credentials secret under Prerequisites (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. The keys secret is unchanged.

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

Enabling it adds one `cron` workload that runs `pg_dumpall` and uploads a gzipped dump: all three
databases and the workspaces' roles. The bundled database's identity picks up the bucket-scoped
policy automatically.

For the bucket, cloud account and IAM policy setup — including the exact policy JSON per
provider — follow the Backup Prerequisites section of the [`postgres` template docs](https://docs.controlplane.com/template-catalog/templates/postgres#backup-prerequisites).

**Only a dump with a manifest is a backup.** Each run checks the upload (size, checksum, gzip
stream, a complete dump) and only then writes `<backup>.sql.gz.manifest.json` next to it. Restore
from a dump that has one; a dump without one is a failed run (or was taken before 3.1.0).

To delete old backups, use the postgres template's retention cleanup (`postgres.backup.retention`, AWS S3 and MinIO) or a lifecycle rule on the bucket; see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention).

## Important Notes

- **Upgrading a 1.x release needs `postgres.image: postgres:16`** in your values on that and every later upgrade, or the database refuses to start (data untouched); moving the data to PostgreSQL 19 is done in place with `postgres.majorUpgrade.enabled`, or by a copy into a new release. See [Upgrading from 1.x](#upgrading-from-1x).
- Upgrading a 1.x release also turns on daily snapshots of the database volume (`postgres.volumeset.snapshots.schedule`); set it to `""` to keep them off.
- **Every prerequisite secret must exist before install** — the keys secret (`secrets.name`), the database credentials secret (`postgres.config.credentialsSecretName`) and, with Redis auth on, the Redis password secret (`redis.redis.auth.fromSecret.name`). A missing secret wedges the deployment with zero log lines; see Prerequisites for how to diagnose it.
- **`SECRET_KEY_BASE` and `LOCKBOX_MASTER_KEY` are write-once — never rotate them.** Rotating `LOCKBOX_MASTER_KEY` corrupts every stored datasource credential.
- **Without a ToolJet license the free tier allows 2 apps** — creating a third is refused with `You have reached your maximum limit for apps.`
- **Create the Super Admin before you turn on public access** — until an account exists, whoever completes the setup first becomes it. See [First sign-in](#first-sign-in).
- **Keep `publicAccess.enabled: true` in your values file once ToolJet is public** — an upgrade with a values file that leaves it out makes ToolJet private (this includes upgrading a public 2.0.0 release). See [Upgrading from 2.0.0](#upgrading-from-200).
- **Leave `tooljet.allowSignups` off on a public install** — on, ToolJet's own sign-up settings decide, and once an admin turns sign-up on there, anyone on the internet can create a password account.
- **SSRF protection blocks HTTP data sources at internal addresses** (`*.cpln.local`, private IPs) until a Super Admin allows them under Settings → Security → Outbound requests; database data sources are not checked. See [Configuration](#configuration).
- **Authenticator-app 2FA needs `mfa.enabled: true`** and the `MFA_MASTER_SECRET` key in the keys secret; never change that key once users have enrolled. See [Two-factor authentication](#two-factor-authentication-optional).
- **Scaling to `replicas >= 2` requires `redis.enabled: true`** — replicas coordinate the job queue and multiplayer editing through the shared Redis; the install fails validation otherwise.
- **Keep `redis.redis.replicas` at 1** — ToolJet's Redis client is not Sentinel-aware; more data nodes would route writes to read-only replicas.
- **First boot takes several minutes** — the entrypoint waits for Postgres, creates both databases, and runs all migrations before serving. Subsequent boots are much faster.
- **Changing the database password is a database change first.** Editing the secret alone does nothing to the database, and a running workload keeps the values it started with. Run `ALTER ROLE <username> PASSWORD '...'` in PostgreSQL, then `cpln secret edit SECRET_NAME`, then right away `cpln workload force-redeployment RELEASE_NAME-tooljet --gvc GVC_NAME`, and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime. Connections the app already has open keep working after `ALTER ROLE`; new ones fail until its redeploy finishes, so redeploy right away and rotate in a quiet window.
- **All ToolJet state lives in Postgres and survives an app restart/reinstall** — to wipe all data you must also reinstall the Postgres dependency (its volumeset).

## Links

- [ToolJet docs](https://docs.tooljet.com/docs/)
- [Environment variables](https://docs.tooljet.com/docs/setup/env-vars/)
- [Super Admin / first-run onboarding](https://docs.tooljet.com/docs/user-management/role-based-access/super-admin/)
- [Docker setup (reference deployment)](https://docs.tooljet.com/docs/setup/docker/)
- [GitHub](https://github.com/ToolJet/ToolJet)
