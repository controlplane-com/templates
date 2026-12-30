# LiteLLM

> **Upgrading from 1.x:** the bundled database now installs PostgreSQL 19 and refuses a 1.x database
> unless you pin `postgres.image: postgres:18` — see [Upgrading from 1.x](#upgrading-from-1x).

LiteLLM is an OpenAI-compatible LLM gateway/proxy: one endpoint in front of 100+ providers, with virtual API keys, per-key/-team spend tracking and budgets, rate limiting, and routing/fallbacks. This template deploys a stateless LiteLLM proxy tier backed by Postgres (keys/spend) and Redis (shared rate-limit counters + cache).

## Architecture

- **LiteLLM proxy** — a `standard` HTTP workload (`{release}-litellm`, port 4000) fronting your providers; scale with `litellm.replicas`.
- **PostgreSQL** (`postgres` subchart, PostgreSQL 19) — durable store for virtual keys, spend, teams, budgets, and the models and provider credentials added in the Admin UI. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Redis + Sentinel** (`redis` subchart, optional via `redis.enabled`) — shared rate-limit/budget counters and response cache across proxy replicas.
- **Config secret** — the model/provider list mounted as `config.yaml`.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. Postgres initializes from it and the proxy builds its `DATABASE_URL` from it.
- **Redis password secret** (dictionary, optional) — *not created by this template*; only when you turn Redis auth on.
- **Identity + policy** — grants the proxy `reveal` on its config secret and your prerequisite secrets.

## Prerequisites

**Two dictionary secrets must exist BEFORE you install** (three with Redis auth on). If one is missing the deployment wedges silently: `cpln logs` returns zero lines because the containers never start, and the only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-litellm --gvc GVC_NAME -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own, but LiteLLM can take up to about 12 minutes to serve again — poll rather than giving up — or skip the wait with `cpln workload force-redeployment`.

- **The proxy's keys secret.** The proxy references it by name (`secrets.name`, default `my-litellm-secrets`). It must be a **dictionary** secret containing:
  - `LITELLM_MASTER_KEY` — admin key (format `sk-...`); gates the Admin API/UI and mints virtual keys.
  - `LITELLM_SALT_KEY` — encrypts provider keys stored in Postgres. **Write-once — never rotate it** (rotating corrupts every stored provider key).
  - one key per name in `litellm.providerEnv` (default: `OPENAI_API_KEY`) — the actual provider API key.

  Create it with the CLI (add one entry per provider key you use):

  ```bash
  cpln secret create-dictionary --name my-litellm-secrets \
    --entry LITELLM_MASTER_KEY=sk-$(openssl rand -hex 24) \
    --entry LITELLM_SALT_KEY=sk-$(openssl rand -hex 24) \
    --entry OPENAI_API_KEY=sk-...your-openai-key...
  ```

- **The database credentials secret.** The bundled Postgres initializes with it and the proxy connects with it. Set `postgres.config.credentialsSecretName` to its name (default `my-litellm-db-credentials`); secret names are org-wide, so give each litellm release its own:

  ```bash
  cpln secret create-dictionary --name my-litellm-db-credentials \
    --entry username=litellm \
    --entry password="$(openssl rand -hex 24)" \
    --entry database=litellm
  ```

  - **All three values must be URL-safe** (letters, digits, `_`): the proxy's `DATABASE_URL` is assembled from them at container start. The snippet's hex password is URL-safe.
  - **Postgres reads the secret only when its data directory is first initialized.** To change the password later, run `ALTER ROLE` first, then edit the secret (`cpln secret edit my-litellm-db-credentials`), then right away redeploy the proxy (`cpln workload force-redeployment RELEASE_NAME-litellm --gvc GVC_NAME`) and wait until `get-deployments` shows a higher version number, alone and ready (right after the command the status may not show the restart yet, and `ready: true` alone can still describe the old replica). A running workload keeps the values it started with. Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime. Connections the app already has open keep working after `ALTER ROLE`; new ones fail until its redeploy finishes, so redeploy right away and rotate in a quiet window.

- **The Redis password secret — only if you turn Redis auth on** (`redis.redis.auth.fromSecret.enabled: true`). Redis, Sentinel and the proxy all read it; set `redis.redis.auth.fromSecret.name` to its name:

  ```bash
  cpln secret create-dictionary --name my-litellm-redis \
    --entry password="$(openssl rand -hex 24)"
  ```

  Redis keeps no password on disk, so changing it later follows [Rotating the Redis password](#rotating-the-redis-password).

## Configuration

### LiteLLM proxy

```yaml
litellm:
  image: ghcr.io/berriai/litellm-database:v1.108.35  # DB-bundled image (runs Prisma migrations on boot)
  replicas: 1                 # proven single-replica shape; set >=2 for the scaled/HA tier
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 1Gi
    maxMemory: 2Gi
  storeModelInDb: true        # also manage models via the Admin UI (persisted in Postgres)
  modelList:                  # seeded into config.yaml; api_key values reference env names, never literals
    - model_name: gpt-4o-mini
      litellm_params:
        model: openai/gpt-4o-mini
        api_key: os.environ/OPENAI_API_KEY
  providerEnv:                # env-var NAMES pulled from the prerequisite secret (each must be a key in it)
    - OPENAI_API_KEY
```

### Prerequisite secret

```yaml
secrets:
  name: my-litellm-secrets    # dictionary secret with LITELLM_MASTER_KEY, LITELLM_SALT_KEY + provider keys
```

### Access

```yaml
publicAccess:
  enabled: true               # key-gated *.cpln.app endpoint (UI + API); false = internal-only
internalAccess:
  type: same-gvc              # none | same-gvc | same-org | workload-list
  workloads: []               # used only with workload-list
```

### PostgreSQL

```yaml
postgres:
  image: postgres:19          # new installs; keep postgres:18 when upgrading a 1.x release (Upgrading from 1.x)
  config:
    credentialsSecretName: my-litellm-db-credentials  # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB (minimum 10)
    snapshots:
      schedule: "0 3 * * *"   # snapshots of the database volume, daily at 3am UTC, kept 7 days; "" turns them off
```

### Redis

```yaml
redis:
  enabled: true               # false = in-memory per-replica rate limiting (not shared)
  redis:
    replicas: 3
    auth:
      fromSecret:
        enabled: false        # true = require AUTH (Redis, Sentinel and the proxy read the secret below)
        name: ""              # prerequisite dictionary secret (key: password); used only when enabled
  sentinel:
    replicas: 3               # no `auth:` block — Sentinel auth (incl. a plaintext `auth.password`) is refused at render
```

## Connecting

| Target | Address | Credentials |
|---|---|---|
| Public API + Admin UI | the canonical endpoint (UI at `/ui`) — read `status.canonicalEndpoint` (below) | `LITELLM_MASTER_KEY` (Bearer token / UI login) |
| Internal (same GVC) | `http://{release}-litellm.{gvc}.cpln.local:4000` | `LITELLM_MASTER_KEY` |
| OpenAI-compatible calls | `POST /chat/completions` with `Authorization: Bearer <key>` | master key or a minted virtual key |

The canonical `*.cpln.app` hostname appears under `status.canonicalEndpoint` (`cpln workload get {release}-litellm --gvc {gvc} -o yaml`).

## Rotating the Redis password

Only with Redis auth on. Redis keeps no password on disk, but a running Sentinel holds the one it started with, so a new password is applied live in three places before the proxy restarts. Each Redis node first accepts both passwords, which keeps replication and every connected client working throughout. `rx` and `sx` run a command on one Redis node or Sentinel (`LOCATION` is your GVC's location; nodes and Sentinels are numbered from 0 up to `redis.redis.replicas` and `redis.sentinel.replicas` minus one):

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
# 4. Restart the proxy, which keeps the old password until it restarts
cpln workload force-redeployment RELEASE_NAME-litellm --gvc GVC_NAME
# 5. Once get-deployments shows a higher version, alone and ready: retire the old password on EVERY Redis node
rx 0 redis-cli --no-auth-warning -a NEW_PASSWORD ACL SETUSER default "<OLD_PASSWORD"
```

The proxy is briefly unavailable while it restarts (with `litellm.replicas` of 2 or more it rolls one replica at a time). Redis and Sentinel need no restart: when they next start they read the new password from the secret.

## Upgrading from 2.2.0

2.3.0 moves LiteLLM from v1.93.0 to v1.108.35, a long-term-support release, which fixes the security advisories LiteLLM published since v1.93.0 (four of them critical). Keep the same values file and secrets. On first start the proxy runs its database migrations, and a failed migration now stops it from starting: back up first (see [Backing up the bundled database](#backing-up-the-bundled-database)).

- **The master key must be a real secret.** The proxy refuses to start when `LITELLM_MASTER_KEY` is empty or `sk-1234`, the example key in LiteLLM's documentation. If yours is either, put a new value in the `secrets.name` secret before you upgrade; the proxy picks it up when it restarts with the upgrade. Clients and the admin UI then need the new key; virtual keys keep working.
- **Admin UI passwords need at least 12 characters,** and UI users sign in again after the upgrade.
- **A request with more than 4 messages is no longer answered from the Redis response cache** (LiteLLM's `cache_params.max_messages`); rate limits and routing still use Redis.
- **Some admin features moved to LiteLLM Enterprise** (organization management, LiteAdmin, unlimited auto-routers); the proxy, virtual keys, budgets and the admin UI stay free.

## Upgrading from 2.0.0

2.1.0 moves the bundled PostgreSQL to template version 4.2.0 and the bundled Redis to 4.0.0. Keep the same values file and secrets; nothing else changes on upgrade.

- **Database backups are verified** (see [Backing up the bundled database](#backing-up-the-bundled-database)). If backups are on, you can also take the delete permission away from the backup credential, as in "Upgrading to 4.2.0" in the [`postgres` template README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md); the backups keep working with the credential you have.
- **The bundled Redis refuses public access without a password.** This template never turns it on; a values file that turns on public access for a Redis tier (`redis.redis.publicAccess` or `redis.sentinel.publicAccess`) without that tier's password is refused at render.

## Upgrading from 1.x

New installs run PostgreSQL 19. A 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran), and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, the proxy stays not ready without its database, and the logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run.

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

**Or move to PostgreSQL 19 side by side** (the proxy gets a new endpoint and stops serving during the copy). LiteLLM keeps its virtual keys, teams, users, budgets, spend, and the models and provider credentials added in the Admin UI in its one database; Redis holds only caches and rate-limit counters, so nothing else needs copying:

1. Install this version as a NEW release in the same GVC with the **same** `secrets.name` and `postgres.config.credentialsSecretName`, and the same `litellm.modelList` and `litellm.providerEnv`. The keys secret must be the same one: `LITELLM_SALT_KEY` encrypts the provider credentials stored in the database, and a different salt key cannot decrypt them; the same `LITELLM_MASTER_KEY` keeps your admin logins and scripts working. With Redis auth on, the new release can reuse the Redis password secret too.
2. Stop sending traffic to the old proxy, then stop it so nothing writes to its database (`cpln workload stop OLD_RELEASE-litellm --gvc GVC_NAME`; the database keeps running). Once `NEW_RELEASE-litellm` is ready, stop it too (`cpln workload stop NEW_RELEASE-litellm --gvc GVC_NAME`).
3. Replace the new release's database with the old one, from inside the new database container. The PostgreSQL 19 `pg_dump` reads the old server, `--clean --if-exists` first drops the objects both databases have (objects only the new database has stay), and `ON_ERROR_STOP` stops the copy at the first error instead of loading duplicate rows. If it stops on `cannot drop ... because other objects depend on it`, drop those objects in the new database and run it again:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. With Redis on, empty the new release's Redis so nothing the new proxy cached before the copy survives. `FLUSHALL` succeeds on the master and answers `READONLY` on the replicas, which follow the master (`LOCATION` is your GVC's location; `0 1 2` covers the default `redis.redis.replicas: 3`; add `--no-auth-warning -a REDIS_PASSWORD` after `redis-cli` with Redis auth on):

   ```bash
   for i in 0 1 2; do cpln workload exec NEW_RELEASE-redis --gvc GVC_NAME --location LOCATION \
     --container redis --replica "NEW_RELEASE-redis-$i" -- redis-cli FLUSHALL; done
   ```

5. Start the new proxy (`cpln workload start NEW_RELEASE-litellm --gvc GVC_NAME`), sign in to the Admin UI with the master key and check your keys, models and spend, then point clients at the new endpoint (the in-GVC address is now `http://NEW_RELEASE-litellm.GVC_NAME.cpln.local:4000`; virtual keys keep working). Then uninstall the old release, which deletes its database volume.

## Upgrading from 1.1.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the `postgres` template requires on its own. Carrying the old key forward fails the render.

1.1.0 created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or the proxy loses its database connection. Read your current values from the old secret (named by `postgres.config.credentialsSecretName` in the installed release, `my-litellm-db-credentials` by default) before the upgrade deletes it:

```bash
cpln secret reveal my-litellm-db-credentials -o yaml
cpln secret create-dictionary --name RELEASE_NAME-postgres-credentials \
  --entry username=litellm --entry password='YOUR_CURRENT_PASSWORD' --entry database=litellm
```

(`litellm` / `litellm` were the 1.1.0 defaults; use your own values if you overrode them.) **If you never overrode the password, it is literally `change-me-litellm-pg`** — put that in the new secret, and rotate it afterwards as described under [Prerequisites](#prerequisites).

Then upgrade with `postgres.config.credentialsSecretName` set to the new name and `postgres.credentials` removed. The old `{release}-litellm-db` secret is deleted too; nothing replaces it.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so LiteLLM loses its database for about a minute and a half; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

**If you ran 1.1.0 with Redis auth on**, `redis.redis.auth.password` was removed too (carrying it forward fails the render), and the chart-created `RELEASE_NAME-redis-auth-password` secret is deleted by the upgrade. Before upgrading, copy your current Redis password into a secret under a **new** name, keeping the same value so the replicas keep replicating while they restart:

```bash
cpln secret reveal RELEASE_NAME-redis-auth-password -o yaml
cpln secret create-dictionary --name RELEASE_NAME-litellm-redis \
  --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Then upgrade with `redis.redis.auth.fromSecret.enabled: true`, `redis.redis.auth.fromSecret.name` set to the new name, and `redis.redis.auth.password` removed. With Redis auth off in 1.1.0 (the default), just remove `redis.redis.auth.password` from your values.

## Upgrading from 1.0.0

`postgres.config.username`, `.password` and `.database` were removed (the install fails with `config.username was REMOVED in postgres 3.4.0`). Put the values your database was initialized with into the database credentials secret under [Prerequisites](#prerequisites) (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. That message's note about bundled templates creating the secret for you does not apply to litellm 1.2.0 — you create it.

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
from a dump that has one; a dump without one is a failed run (or was taken before 2.1.0).

To delete old backups, use the postgres template's retention cleanup (`postgres.backup.retention`, AWS S3 and MinIO) or a lifecycle rule on the bucket; see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention).

## Important Notes

- **Every prerequisite secret must exist before install** — `secrets.name` (master key, salt key, every `providerEnv` key), `postgres.config.credentialsSecretName` (database `username`, `password`, `database`) and, with Redis auth on, `redis.redis.auth.fromSecret.name` (`password`). A missing secret wedges the deployment with zero log lines — see Prerequisites for how to diagnose it.
- **Rotating the database password needs `ALTER ROLE` plus a forced redeployment of the proxy** (not the database) — Postgres keeps the password it was initialized with, and a running workload keeps the values it started with (see Prerequisites).
- **The proxy refuses to start with an empty or `sk-1234` master key** — set a real value in the `secrets.name` secret; see [Upgrading from 2.2.0](#upgrading-from-220).
- **`LITELLM_SALT_KEY` is write-once — never rotate it.** It encrypts stored provider keys; changing it corrupts them. The master key may be rotated.
- **The endpoint is key-gated, not open.** Public access still requires a valid master or virtual key — hand out virtual keys (with budgets/limits) rather than the master key.
- **Keep Redis on for `replicas >= 2`.** Without it, each replica rate-limits in-memory, so the effective limit is N× the configured value.
- **Redis ships authless by default** (same-GVC firewall is the boundary). To require AUTH, create the Redis password secret and set `redis.redis.auth.fromSecret.enabled: true` with its name; changing it later follows [Rotating the Redis password](#rotating-the-redis-password).
- **Postgres data survives reinstall of the proxy** — to reset virtual keys/spend you must also reinstall the database (its volumeset).
- **Upgrading a 1.x release needs `postgres.image: postgres:18`** in your values on that and every later upgrade, or the database refuses to start (data untouched); moving the data to PostgreSQL 19 is done in place with `postgres.majorUpgrade.enabled`, or by a copy into a new release that keeps the same keys secret. See [Upgrading from 1.x](#upgrading-from-1x).
- Upgrading a 1.x release also turns on daily snapshots of the database volume (`postgres.volumeset.snapshots.schedule`); set it to `""` to keep them off.
- **First install self-heals a brief DB-timing gap.** On a cold install the proxy can start before Postgres accepts connections and log a `P1001` error with one restart; it recovers automatically once the database is ready (about 1.5–2 minutes to healthy). No action needed.

## Links

- [LiteLLM docs](https://docs.litellm.ai/)
- [Proxy deployment](https://docs.litellm.ai/docs/proxy/deploy)
- [Config reference](https://docs.litellm.ai/docs/proxy/config_settings)
- [Virtual keys](https://docs.litellm.ai/docs/proxy/virtual_keys)
- [GitHub](https://github.com/BerriAI/litellm)
