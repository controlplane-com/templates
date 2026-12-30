# GlitchTip

> **Upgrading from 3.x:** GlitchTip 7 runs as one process: the worker workload is removed and every replica
> also runs the task worker, and the database is migrated on first start (no rollback) — see
> [Upgrading from 3.x](#upgrading-from-3x).
>
> **Upgrading from 2.x:** the highly available database's members and etcd stop accepting connections from outside
> the release, and Patroni's REST API needs a password for changes — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** the default HA database upgrades in place and keeps PostgreSQL 17; a single-instance
> database needs `postgres.image: postgres:18` in your values — see [Upgrading from 1.x](#upgrading-from-1x).
> From 1.3.x, also create the database and Redis secrets first — see [Upgrading from 1.3.1](#upgrading-from-131).

This app deploys [GlitchTip](https://glitchtip.com/) — Sentry-API-compatible error tracking, fully MIT-licensed with nothing feature-gated. Apps report crashes with standard Sentry SDKs pointed at a GlitchTip DSN; one stateless workload serves the UI and event ingest and processes events and alerts in the same process, and all state lives in PostgreSQL and Redis.

## Architecture

- **GlitchTip**: Standard workload (default 1 replica, `replicas` knob for more). Each replica serves the UI, API, and SDK event ingest on port 8000 and runs the task worker and scheduler in the same process; at start it applies database migrations (one replica at a time, under a database lock) and creates the superuser.
- **PostgreSQL (HA, default)** (subchart): the `postgres-highly-available` template (PostgreSQL 18 for new clusters) — 3× Patroni Postgres, 3× etcd, and an HAProxy leader endpoint GlitchTip connects through; the members and etcd accept connections only from the release's own database workloads. Holds all issue/event data.
- **PostgreSQL (dev/lightweight, optional)** (subchart): the single-instance `postgres` template (PostgreSQL 19) instead. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched.
- **Redis + Sentinel (default, optional)** (subchart): the `redis` template — task queue, cache, and sessions; disable to run those on PostgreSQL instead.
- **Auth secret** (dictionary): *not created by this template*; you create it before install and reference it by name. Holds the Django signing key and the initial superuser login.
- **Database credentials secret** (dictionary): *not created by this template*; you create it before install. The database initializes from it and GlitchTip connects with it, in either database mode.
- **Redis password secret** (dictionary, when Redis is enabled): *not created by this template*; you create it before install. Redis, Sentinel and GlitchTip all read it.
- **Secrets, identity, and policy**: a start script, and a least-privilege policy granting the identity `reveal` on exactly the secrets used — nothing broader.

## Prerequisites

**Three dictionary secrets must exist BEFORE you install** (the third only with Redis enabled, the default). They hold credentials, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

**1. Database credentials** — the bundled PostgreSQL initializes with these and GlitchTip connects with them:

```bash
cpln secret create-dictionary --name my-glitchtip-db-credentials \
  --entry username=glitchtip \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=glitchtip
```

Set its name in the key of the database mode you use: `postgresHA.config.credentialsSecretName` (HA, the default) or `postgres.config.credentialsSecretName` (single-instance). PostgreSQL reads the secret only when its data is first initialized — see Important Notes for how to change the password later.

**2. Auth** — the Django signing key and the superuser login; the admin login form is on a public endpoint. Create it with exactly these three keys:

```bash
cpln secret create-dictionary --name my-glitchtip-auth \
  --entry secretKey="$(openssl rand -hex 32)" \
  --entry adminEmail=admin@example.com \
  --entry adminPassword="$(openssl rand -hex 24)"
```

Then set `auth.secretName` to that name. Read it back later with `cpln secret reveal my-glitchtip-auth -o yaml` (the `-o yaml` is required — the default output does not show the values).

| Key | What it is |
|---|---|
| `secretKey` | Django's `SECRET_KEY` — signs sessions and tokens. Keep it for the life of the install: changing it logs every user out. |
| `adminEmail` / `adminPassword` | The initial superuser, seeded on first boot only. Afterwards manage accounts in the UI; editing the secret does not change the existing login. |

**3. Redis password** — Redis requires it, and Sentinel and GlitchTip connect with it. No spaces, backslashes or double quotes: Redis writes it into its config file and will not start on them (the hex value below is safe):

```bash
cpln secret create-dictionary --name my-glitchtip-redis \
  --entry password="$(openssl rand -hex 24)"
```

Set `redis.redis.auth.fromSecret.name` to that name. To change the password later, see [Rotating the Redis password](#rotating-the-redis-password).

**If any of these secrets does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments <release>-glitchtip --gvc <gvc> -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret, then run `cpln workload force-redeployment <release>-glitchtip --gvc <gvc>`. A missing Redis secret also wedges `<release>-redis` and `<release>-sentinel`.

Also:

- **Optional — outbound email (invites, alerts, password resets)**: an **opaque** secret in your org whose payload is a full email URL, e.g. `smtp://user:password@smtp.example.com:587`. Set its name in `email.secretName`. Create it BEFORE installing; leave empty to run without email.
- For optional database backups: a bucket and access setup for one of the supported providers (see [Backup storage setup](#backup-storage-setup)). With `provider: minio` (either database mode), the endpoint's keys are a prerequisite `dictionary` secret — see that section.

## Configuration

### GlitchTip

```yaml
image: glitchtip/glitchtip:7.0.1

replicas: 1 # stateless; set 2+ for high availability (state lives in PostgreSQL/Redis)

resources: # per replica: each one serves HTTP and runs the task worker and scheduler
  minCpu: 250m
  minMemory: 512Mi
  maxCpu: 1000m
  maxMemory: 1Gi

concurrency: 20 # async tasks each replica processes in parallel (VTASKS_CONCURRENCY)

auth:
  secretName: my-glitchtip-auth # PREREQUISITE dictionary secret — must exist BEFORE install

registration:
  enabled: false # open self-signup on the endpoint; admin-created users and invites work regardless

email:
  secretName: "" # name of a pre-created opaque secret whose payload is an EMAIL_URL, e.g. smtp://user:pass@smtp.example.com:587 (create BEFORE install; empty = outbound email off)
  fromAddress: glitchtip@example.com # DEFAULT_FROM_EMAIL — used only when secretName is set
```

### Access

```yaml
domain: "" # full URL used in DSNs and email links (e.g. https://errors.example.com); empty = canonical *.cpln.app endpoint
publicAccess:
  enabled: true # UI + SDK event ingest (DSN) on the canonical *.cpln.app HTTPS endpoint

internalAccess: # internal firewall scope (in-GVC SDK callers)
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads: [] # used with workload-list
```

Public access is **on** by default: SDK event ingest is the point of the service, and browser SDKs and apps outside the GVC must reach the endpoint to report anything. The admin login is a credential you created, not a published default, and self-signup is closed. Set `publicAccess.enabled: false` to restrict GlitchTip to in-GVC reporters; reach the UI with `cpln port-forward {release}-glitchtip 8000:8000 --gvc {gvc}`. A firewall change takes 30 s to a few minutes to propagate, so re-test rather than trusting the first response.

### Redis

```yaml
redis:
  enabled: true # false = PostgreSQL carries the task queue, cache, and sessions (lighter dev shape)
  redis:
    replicas: 2
    auth:
      fromSecret:
        enabled: true # required when redis is enabled (the chart enforces this)
        name: my-glitchtip-redis # PREREQUISITE dictionary secret (key: password) — must exist BEFORE install
    persistence:
      enabled: true
  sentinel:
    replicas: 3 # sentinel auth must stay disabled — GlitchTip cannot send a sentinel password
    persistence:
      enabled: true
```

### PostgreSQL

Exactly one of the two databases must be enabled (the chart enforces this at render).

```yaml
postgresHA: # default: highly available PostgreSQL
  enabled: true
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters (bundles 14-18); tags 0.1-0.7 are refused
  config:
    credentialsSecretName: my-glitchtip-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3
  volumeset:
    capacity: 10 # initial capacity in GiB per replica (minimum is 10)
  backup:
    enabled: false # optional — see Backup storage setup
```

```yaml
postgresHA:
  enabled: false
postgres: # dev/lightweight: single-instance PostgreSQL
  enabled: true
  image: postgres:19 # a release from an earlier version of this chart keeps postgres:18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-glitchtip-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10 # initial capacity in GiB (minimum is 10)
  backup:
    enabled: false # optional — see Backup storage setup
```

## Connecting

| What | Value |
|---|---|
| UI (public) | the canonical endpoint — read `status.canonicalEndpoint` from `cpln workload get {release}-glitchtip --gvc {gvc} -o yaml` |
| Local access (public access off) | `cpln port-forward {release}-glitchtip 8000:8000 --gvc {gvc}` then open `http://localhost:8000` |
| SDK DSN | Copy from the UI: project → Settings → DSN (embeds the public endpoint) |
| Internal (same GVC) | `http://{release}-glitchtip.{gvc}.cpln.local:8000` |
| Login | the `adminEmail` / `adminPassword` keys of your `auth.secretName` secret |
| Django admin (user management) | `/admin/` on the canonical endpoint |
| Postgres (internal, HA mode) | `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432`, credentials from your `postgresHA.config.credentialsSecretName` secret (`cpln secret reveal SECRET_NAME -o yaml`) |
| Postgres (internal, single mode) | `{release}-postgres.{gvc}.cpln.local:5432`, credentials from your `postgres.config.credentialsSecretName` secret |

## Upgrading from 4.0.0

4.0.1 moves the bundled high-availability database to `postgres-highly-available` 4.0.2, whose proxy runs HAProxy 3.0.33 (2.9 is end of life and carries the critical CVE-2026-55203) and whose optional PgBouncer runs 1.25.2 (CVE-2026-6665). GlitchTip, your values and your data are unchanged; `helm upgrade` in place. With `postgresHA.enabled: true` (the default) the database members restart one at a time, so writes pause briefly while the leader changes.

## Upgrading from 3.x

4.0.0 moves GlitchTip from 6.2.2 to **7.0.1**. Keep the same values file and secrets.

- **One workload instead of two.** GlitchTip 7 runs as a single process that serves HTTP and processes the task queue, so the upgrade removes `RELEASE_NAME-glitchtip-worker` and every `RELEASE_NAME-glitchtip` replica runs the worker and scheduler too. `worker.resources` is no longer read: size `resources` for both (its defaults are unchanged). `worker.concurrency` is now `concurrency`; rename it if you set it.
- **The database is migrated on first start**, and GlitchTip 6 cannot run on the migrated database, so this upgrade cannot be rolled back. Take a database backup first.
- GlitchTip 7 changes behaviour you may notice: organization slugs that are all digits get a `-N` suffix (old links do not redirect), deleting an organization needs the owner role, project alerts, settings and client keys need admin, and a request without the needed role gets 403 instead of 404. See the [GlitchTip changelog](https://gitlab.com/glitchtip/glitchtip-backend/-/blob/master/CHANGELOG).

## Upgrading from 2.x

3.0.0 moves the highly available database to `postgres-highly-available` 4.0.0 and the single-instance one to `postgres` 4.2.0, and the bundled Redis to `redis` 4.0.0, in place: same data, credentials and endpoints. No new secret or value is needed.

- **HA mode: the members and etcd accept connections only from this release's own database workloads** (the members, HAProxy and, when on, the logical backup). GlitchTip already connects through `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` and is unaffected. Anything else that connected to a member directly (`replica-N.RELEASE_NAME-postgres-ha…:5432`, for example to read from a replica) or to etcd stops working: point it at the HAProxy endpoint before you upgrade. `postgresHA.internal_access` now governs only HAProxy; a value under `postgresHA.etcd.internal_access` is ignored. The firewall change takes from about 30 seconds to 10 minutes to apply everywhere.
- **HA mode: Patroni's REST API on port 8008 needs basic auth for every change** (user `patroni`, the `password` key of your database credentials secret): switchover, restart, reinitialize and configuration changes. Reads such as `/cluster` stay open. Inside a member, `patronictl -c /tmp/patroni_config.yml` uses those credentials for you, as in [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode).
- **HA mode: the members restart one after another**, so writes pause briefly while the leader changes; GlitchTip reconnects by itself.
- **Single-instance mode: backups are verified** (each upload is read back and checked against a manifest), and the backup job needs less: GCS backups get create and read only, and on AWS or MinIO its credential can be narrowed to write and read. Your current credential keeps working; to tighten it, see "Upgrading to 4.2.0" in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential).
- **Redis 4.0.0 refuses public access without a password.** GlitchTip's Redis already requires the password from your secret and is not public by default, so nothing changes. If you turned on `redis.redis.publicAccess`, it keeps working with that secret; `redis.sentinel.publicAccess` is now refused at render, because it needs a Sentinel password and GlitchTip cannot send one: remove it from your values before upgrading.

## Upgrading from 2.0.0

2.1.0 moves the bundled PostgreSQL to template version 4.0.2 → 4.1.0 (single instance) and 3.0.0 → 3.1.0 (highly available), and the bundled Redis from 3.4.3 to 3.9.2. Keep the same values file and secrets.

- **Daily database snapshots turn on.** Earlier versions scheduled none. The PostgreSQL volumes are now snapshotted daily at 03:00 UTC and each snapshot kept 7 days (`postgresHA.volumeset.snapshots.schedule` / `postgres.volumeset.snapshots.schedule` and `retentionDuration`). Set the schedule to `""` to keep them off; the platform takes snapshots at most hourly, and a more frequent schedule is refused at render.
- **Redis moves from `redis:7.4` to `redis:8`.** Redis 8 reads the 7.4 data directly, but the move is one-way: once a node writes under Redis 8, a 7.4 image cannot load its data. Snapshot the Redis volume set first if you want a rollback path, or pin `redis.redis.image` and `redis.sentinel.image` to `redis:7.4`.
- **Rename Redis resource limits you set:** `cpu`/`memory` under `redis.redis.resources` or `redis.sentinel.resources` are now `maxCpu`/`maxMemory`; the upgrade is refused at render until you rename them.
- The Redis backup identity, if you turned on `redis.backup` with AWS, no longer carries the `cpln-connector` policy, only your bucket-scoped one.

The upgrade restarts the database and Redis workloads one replica at a time.

## Upgrading from 1.x

**HA mode (the default)** moves to the `postgres-highly-available` 3.0.0 template (4.0.0 from GlitchTip 3.0.0; also read [Upgrading from 2.x](#upgrading-from-2x)). New clusters run PostgreSQL 18; an existing cluster keeps PostgreSQL 17 in place, because the new image (`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so writes pause briefly while the leader changes. GlitchTip reconnects by itself.
- If your values set `postgresHA.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster running); tags `0.1` to `0.7` are refused at render.
- The default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and 18 clusters, and the backup job gets 512Mi of memory.
- The backup identity no longer carries `aws::ReadOnlyAccess`. With AWS backups, **update your IAM policy to the action list in [AWS S3](#aws-s3) before upgrading.**

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new GlitchTip release (same prerequisite secrets) in place of the second database release, and the old release's `-glitchtip` and `-glitchtip-worker` workloads stopped during the copy (the new release has only `-glitchtip`).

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

**Or move to PostgreSQL 19 side by side** (GlitchTip gets a new endpoint, so the DSNs change; error ingest is down during the copy):

1. Stop the old GlitchTip, so nothing writes to its database: `cpln workload stop OLD_RELEASE-glitchtip --gvc GVC_NAME` and `cpln workload stop OLD_RELEASE-glitchtip-worker --gvc GVC_NAME`.
2. Install this version as a NEW release in single-instance mode with the **same prerequisite secrets**. The same auth secret keeps sessions and tokens valid, and the copied database role keeps the old password.
3. Once `NEW_RELEASE-glitchtip` is ready, stop it (`cpln workload stop NEW_RELEASE-glitchtip --gvc GVC_NAME`), then replace its empty database with a copy of the old one, from inside the new PostgreSQL container:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'export PGPASSWORD="$POSTGRES_PASSWORD"
      psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DROP DATABASE \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\"" &&
      pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" |
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. Start the new GlitchTip (`cpln workload start NEW_RELEASE-glitchtip --gvc GVC_NAME`), which migrates the copied database to GlitchTip 7 at start, log in, and check your projects and issues.
5. Point your apps at the new DSNs (project → Settings → DSN), or set `domain` to the URL they already use. Then uninstall the old release (this deletes its volumes).

## Upgrading from 1.4.0 or earlier

1.4.1 moves the HA database (`postgresHA`) to `controlplanecorporation/patroni-postgres:0.8`, which carries
pgvector 0.8.7 (CVE-2026-103484). The fix is in the server library and takes effect when the upgrade restarts
the Patroni members; existing data needs nothing. Nothing limits that rollout, so expect a
brief interruption of writes while the leader changes. GlitchTip itself restarts without a gap: the new replica serves before the old one stops. Upgrade in a quiet window. If you pinned
`postgresHA.image` in your values, set it to the `0.9` tag: tags `0.1` to `0.7` are refused at render. GlitchTip itself does not need pgvector. If you created the `vector` extension in a database yourself, `\dx` keeps reporting the old version there until you run `ALTER EXTENSION vector UPDATE;`, which only updates that record.
1.4.1 left single-instance mode (`postgres`) unchanged; for 2.0.0 see [Upgrading from 1.x](#upgrading-from-1x).

## Upgrading from 1.3.1

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the database templates require on their own. Carrying the old key forward fails the render. This applies to 1.3.0 as well.

1.3.x created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or GlitchTip loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-glitchtip-db \
  --entry username=glitchtip --entry password='YOUR_CURRENT_PASSWORD' --entry database=glitchtip
```

Then upgrade with `postgresHA.config.credentialsSecretName` (HA mode) or `postgres.config.credentialsSecretName` (single-instance mode) set to that name, and `postgres.credentials` removed. Your current values are in `postgres.credentials` of the 1.3.x release, and also in the old secret (`cpln secret reveal SECRET_NAME -o yaml`, the name in `credentialsSecretName`, `my-glitchtip-db-credentials` by default) until the upgrade deletes it.

`redis.redis.auth.password` was removed the same way (Redis enabled only): the Redis password is now a prerequisite secret too, and this upgrade deletes the `RELEASE_NAME-redis-auth-password` secret 1.3.x had the redis chart create. Create one under a **new** name holding your **current** Redis password — a new one would leave the Sentinels, which keep the password they started with on their volume, unable to reach Redis:

```bash
cpln secret create-dictionary --name RELEASE_NAME-glitchtip-redis --entry password='YOUR_CURRENT_REDIS_PASSWORD'
```

Your current password is `redis.redis.auth.password.value` of the 1.3.x release, and also in `cpln secret reveal RELEASE_NAME-redis-auth-password -o yaml` until the upgrade deletes it. Upgrade with `redis.redis.auth.fromSecret.name` set to the new name and the whole `redis.redis.auth.password` block removed.

The upgrade restarts the bundled PostgreSQL and Redis too (they now read the new secrets), so GlitchTip can briefly lose its database and task queue; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.2.x (HA mode)

1.3.0 moved the HA database to `postgres-highly-available` 2.5.0, which no longer takes credentials as values. Put the values of `postgresHA.postgres.username/password/database` **unchanged** into the database credentials secret under Prerequisites, set `postgresHA.config.credentialsSecretName` to its name, and delete the `postgresHA.postgres` block. Carrying the old block fails the render with `the postgres block was REMOVED in 2.5.0`.

With `postgresHA.backup.provider: minio`, `postgresHA.backup.minio.accessKey`/`secretKey` are refused by the same subchart — put them in a `dictionary` secret and set `postgresHA.backup.minio.credentialsSecretName` to its name (see [Backup storage setup](#backup-storage-setup)). For single-instance mode, follow [Upgrading from 1.3.1](#upgrading-from-131).

## Upgrading from 1.1.0

`postgres.config.username/password/database` were removed (postgres 3.4.0). Put the values your single-instance database was initialized with into the database credentials secret under Prerequisites (keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its name, and remove the three keys. Carrying them fails the render with `config.username was REMOVED in postgres 3.4.0`. `postgres.backup.minio.accessKey`/`secretKey` were removed the same way (see [Backup storage setup](#backup-storage-setup)). For HA mode, follow the 1.2.x section above.

## Upgrading from 1.0.x

Two changes, both clean breaks with no compatibility fallbacks — carrying an old key forward fails the render with a message naming its replacement.

| Removed key | Replacement |
|---|---|
| `django.secretKey` | `secretKey` in the prerequisite auth secret |
| `admin.email` / `admin.password` | `adminEmail` / `adminPassword` in the same secret |
| `resources.cpu` / `resources.memory` | `resources.maxCpu` / `resources.maxMemory` |
| `worker.resources.cpu` / `.memory` | none: 4.0.0 removed the worker; see [Upgrading from 3.x](#upgrading-from-3x) |

**Put your EXISTING `secretKey` into the secret — do not generate a new one.** It signs live sessions and tokens; a new value logs every user out and invalidates password-reset links in flight.

If your install is still carrying the published 1.0.x default (`change-me-glitchtip-secret-key`), its sessions and tokens are signed with a value printed in a public repository. Rotating it is the fix, and the cost is that everyone has to log in again — so plan the upgrade for a quiet window rather than skipping it. Change the admin password in the UI at the same time.

## Backup storage setup

Only needed when backups are enabled (`postgresHA.backup.enabled` or `postgres.backup.enabled`). Complete the steps for your provider before installing.

### AWS S3

1. Create your S3 bucket. Set `backup.aws.bucket` and `backup.aws.region`.
2. If you do not have one, create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your AWS account. Set `backup.aws.cloudAccountName`.
3. Create an AWS IAM policy with the JSON below (replace `YOUR_BUCKET`), then set `backup.aws.policyName` to the policy's name. The highly available database's backup needs every action listed; in single-instance mode the backup job uses only `s3:PutObject`, `s3:GetObject` and `s3:AbortMultipartUpload` on the prefix, and the policy can be narrowed to those, as in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#aws-s3):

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
3. Create a `dictionary` secret holding the bucket credentials, and set `credentialsSecretName` to its name on whichever store you use — `postgresHA.backup.minio.credentialsSecretName` or `postgres.backup.minio.credentialsSecretName`. Both take the same secret:

```bash
cpln secret create-dictionary --name my-glitchtip-minio-credentials \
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

Then force-redeploy `RELEASE_NAME-glitchtip`, which keeps the old password until it restarts. The database itself drops connections for roughly 10–60 s at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes (several minutes in all), so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Rotating the Redis password

Redis keeps no password on disk, but the Sentinels do, so a new password is applied live in three places before anything restarts. Each Redis node first accepts both passwords, which keeps replication and every connected client working throughout. `rx` and `sx` run a command on one Redis node or Sentinel (`LOCATION` is your GVC's location; nodes and Sentinels are numbered from 0 up to `redis.redis.replicas` and `redis.sentinel.replicas` minus one):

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
# 4. Restart GlitchTip, which keeps the old password until it restarts
cpln workload force-redeployment RELEASE_NAME-glitchtip --gvc GVC_NAME
# 5. Once get-deployments shows a higher version, alone and ready: retire the old password on EVERY Redis node
rx 0 redis-cli --no-auth-warning -a NEW_PASSWORD ACL SETUSER default "<OLD_PASSWORD"
```

GlitchTip is briefly unavailable while it restarts. Redis and Sentinel need no restart: when they next start they read the new password from the secret.

## Important Notes

- **Upgrading from 2.x cuts off direct connections to the HA database's members and to etcd.** Move such clients to the HAProxy endpoint first (see [Upgrading from 2.x](#upgrading-from-2x)).
- **Patroni REST API changes need the database credentials secret's password** (user `patroni`). Inside a member, `patronictl -c /tmp/patroni_config.yml` reads it from the configuration; with `curl`, pass it on stdin (`curl -K -`), never on the command line.
- **Upgrading from 2.1.0 or earlier turns on daily snapshots of the etcd volumes** of the highly available database (in highly available mode), kept 7 days; its database volumes already snapshot daily. Set `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **2.0.0 moves new databases to PostgreSQL 18 (HA, the default) and 19 (single-instance).** An existing HA cluster keeps PostgreSQL 17 with no action. A single-instance release from 1.x keeps PostgreSQL 18 only with `postgres.image: postgres:18` in its values; without it the database refuses to start and leaves the data untouched. See [Upgrading from 1.x](#upgrading-from-1x).
- **The default HA stack takes several minutes to converge on first install**, and GlitchTip restarts with `Connection reset by peer` until Patroni elects a database leader. This is expected and self-correcting: wait for `cpln workload get-deployments RELEASE_NAME-glitchtip --gvc GVC_NAME` to report ready before treating it as a failed install, and read its logs if it does not.
- **Create the prerequisite secrets before installing** (auth, database credentials and, with Redis enabled, the Redis password). A missing prerequisite secret leaves the workloads waiting on something that does not exist, with zero log lines — see Prerequisites for how to diagnose it.
- **Never rotate `secretKey` on a live install unless you intend to** — it logs every user out and invalidates password-reset links in flight. Nothing is corrupted, but everyone has to sign in again.
- **Changing the Redis password takes more than a secret edit** — the Sentinels keep the old one; follow [Rotating the Redis password](#rotating-the-redis-password).
- **Changing the database password is a database change first.** Editing the secret alone does nothing to the database, and a running workload keeps the values it started with. Run `ALTER ROLE <username> PASSWORD '...'` in PostgreSQL, then `cpln secret edit SECRET_NAME`, then right away force-redeploy `RELEASE_NAME-glitchtip` (in HA mode follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) instead). Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.
- **With registration closed (default), invites only work for accounts that already exist** — create teammate accounts first at `/admin/` (Django admin, superuser login), then invite them to the organization. Invite and alert emails require `email.secretName`.
- **A replica is not ready until it has applied the database migrations** (several minutes on a first install in HA mode, and on an upgrade with a large database) — check its logs first if it seems stuck.
- **The first `helm upgrade` after an install re-applies the bundled database and Redis**, so expect GlitchTip to be briefly unreachable while they restart; later upgrades do not do this.
- **DSNs embed the endpoint URL** — if you add a custom domain later, set `domain`, upgrade, and update the DSNs in your apps.
- **Source-map/artifact uploads are ephemeral** (local disk) — lost on restart and not shared across replicas; error ingest itself is unaffected.
- **Uninstall deletes the database volumesets** — all issues, events, and users. Enable backups if the data matters.
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.

## Links

- [GlitchTip documentation](https://glitchtip.com/documentation)
- [Installation and configuration reference](https://glitchtip.com/documentation/install)
- [Sentry SDKs (client setup)](https://docs.sentry.io/platforms/)
- [GlitchTip 6 release notes](https://glitchtip.com/blog/2026-02-03-glitchtip-6-released/)
- [GlitchTip backend source](https://gitlab.com/glitchtip/glitchtip-backend)
