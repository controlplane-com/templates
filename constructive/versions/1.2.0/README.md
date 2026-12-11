# Constructive

This app deploys [Constructive](https://constructive.io/): pgpm, a package manager for versioned Postgres modules (schemas, row-level security policies, functions), and a GraphQL API generated from the database. The template deploys your pgpm modules from a git tag or your own image at boot, and serves them over an internal GraphQL API whose every request runs as a non-superuser role, so Postgres row-level security (RLS) decides which rows each user sees.

## Architecture

- **GraphQL server** (`RELEASE_NAME-constructive`): standard workload, 1 replica by default (up to 4, interchangeable), serving GraphQL on port 3000 to workloads inside Control Plane only. Each boot creates the database roles and the server's login, deploys Constructive's base modules and your modules when they changed, then starts the server.
- **PostgreSQL** (`RELEASE_NAME-postgres`): the `postgres` template with Constructive's `postgres-plus` image (PostgreSQL 18 with PostGIS and pgvector), one replica on a 10 GiB volume. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see **Upgrading from 1.0.0**).
- **Database backups (optional)**: the `postgres` template's scheduled backups to object storage.
- **Identity + policy**: `reveal` on exactly your two prerequisite secrets.

## Prerequisites

**Two dictionary secrets must exist BEFORE you install.**

**1. Database credentials**: PostgreSQL initializes its superuser and database with them, and the boot deploys modules with them:

```bash
cpln secret create-dictionary --name my-constructive-db \
  --entry username=constructive \
  --entry password="$(openssl rand -hex 32)" \
  --entry database=constructive
```

**2. Server login**: the boot creates this login as `NOSUPERUSER NOBYPASSRLS`, and the GraphQL server connects as it. Its username must differ from the database username:

```bash
cpln secret create-dictionary --name my-constructive-login \
  --entry username=constructive_app \
  --entry password="$(openssl rand -hex 32)"
```

Secret names are org-wide, so give each release its own secrets.

**If either secret does not exist at install time, the deployment waits silently**: `cpln logs` returns nothing. The only signal is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-constructive --gvc GVC_NAME -o yaml`, which names the missing secret. Create the secret and the deployment recovers within about 10 minutes, or right away with `cpln workload force-redeployment RELEASE_NAME-constructive --gvc GVC_NAME`.

**Module source (optional)**: a public git repository holding a pgpm workspace, or your own image built `FROM constructiveio/constructive:08e422d` with the workspace copied in. See [Deploying modules](#deploying-modules).

**Backups (optional)**: a cloud account and bucket, as described in the [postgres](https://docs.controlplane.com/template-catalog/templates/postgres) template.

## Configuration

### Server

```yaml
image: constructiveio/constructive:08e422d # upstream release build of commit 08e422d (upstream publishes no semver tags)

# GraphQL server replicas. All state lives in PostgreSQL, so replicas are interchangeable;
# 2 keeps the API up through restarts and upgrades. Allowed: 1-4.
replicas: 1

resources: # per GraphQL server replica
  minCpu: 250m
  minMemory: 256Mi
  maxCpu: 1000m
  maxMemory: 1Gi
```

### Server login

```yaml
# ─── Server Login ─────────────────────────────────────────────────────────────
server:
  # REQUIRED PREREQUISITE SECRET — CREATE IT BEFORE YOU INSTALL. A `dictionary` secret with
  # `username` and `password`. The chart creates this NOSUPERUSER, NOBYPASSRLS Postgres login on
  # every start and the GraphQL server connects as it, so row-level security always applies.
  # The username must differ from the database superuser. If it is missing the deployment WEDGES silently.
  loginSecretName: my-constructive-login
```

### pgpm modules

```yaml
# ─── pgpm Modules ─────────────────────────────────────────────────────────────
modules:
  source: none # none | git (public repo) | image (workspace baked into your own `image`)
  git:
    url: ""  # https URL of a public repo holding a pgpm workspace, e.g. https://git.example.com/acme/db.git
    ref: ""  # tag or full commit SHA to deploy; change it and `helm upgrade` to deploy a new version
  path: "."  # workspace directory: relative to the repo root (git) or absolute inside the image (image)
  packages: [] # pgpm packages to deploy, in order, e.g. [my-app]
```

### Access

```yaml
# ─── Access ───────────────────────────────────────────────────────────────────
internalAccess: # which workloads can call the GraphQL API (there is no public access: callers assert X-Actor-Id)
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads: [] # used with workload-list
  # workloads:
  #   - //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

### Database

```yaml
# ─── Database: PostgreSQL with PostGIS and pgvector ───────────────────────────
# Deploys the postgres template with Constructive's postgres-plus image (PostgreSQL 18 +
# PostGIS + pgvector), which Constructive's modules require. Keep the image on PostgreSQL 18:
# a data directory only opens with its own major (README, "Upgrading from 1.0.0").
postgres:
  image: constructiveio/postgres-plus@sha256:65d49a6f76ede50d7716d16a0323662705c9194529fae8d5c0126715b3fd3a17 # tag 295c2ec: PostgreSQL 18.7, PostGIS 3.6.4, pgvector 0.8.7 (upstream publishes no PostgreSQL 19 build)
  config:
    # REQUIRED PREREQUISITE SECRET — CREATE IT BEFORE YOU INSTALL. A `dictionary` secret with
    # `username`, `password` and `database`. PostgreSQL initializes its superuser and database from
    # it once; Constructive deploys modules with it. If it is missing the deployment WEDGES silently.
    credentialsSecretName: my-constructive-db
  resources:
    minCpu: 250m
    minMemory: 384Mi
    maxCpu: 1000m
    maxMemory: 1Gi
  volumeset:
    capacity: 10 # initial capacity in GiB (minimum is 10)
    snapshots:
      schedule: "0 3 * * *" # snapshots of the database volume, daily at 3am UTC, kept 7 days; "" turns them off
  # How the database's major-version guard names its fix in the logs: this chart's values path, wizard field,
  # README section and the image to pin. Leave as is.
  upgradeHint:
    imageKey: postgres.image
    consoleField: "Upgrade > Database server > PostgreSQL image"
    readme: 'README, "Upgrading from 1.0.0"'
    pinImage: "constructiveio/postgres-plus@sha256:65d49a6f76ede50d7716d16a0323662705c9194529fae8d5c0126715b3fd3a17" # the PostgreSQL 18 image above

  backup: # pass-through to the postgres template's backup feature
    enabled: false
    image: ghcr.io/controlplane-com/backup-images/postgres-backup:19.2.0 # PostgreSQL 19 client; backs up this PostgreSQL 18 server
    schedule: "0 2 * * *" # daily at 2am UTC
    resources:
      cpu: 100m
      memory: 128Mi
    provider: aws # Options: aws, gcp, or minio
    aws:
      bucket: my-constructive-backup-bucket
      region: us-east-1
      cloudAccountName: my-constructive-backup-cloudaccount
      policyName: my-constructive-backup-policy
      prefix: postgres/backups
    gcp:
      bucket: my-constructive-backup-bucket
      cloudAccountName: my-constructive-backup-cloudaccount
      prefix: postgres/backups
    minio:
      endpoint: http://my-minio-workload:9000
      bucket: my-constructive-backup-bucket
      # REQUIRED prerequisite dictionary secret holding `accessKey` and `secretKey` of a user that can
      # write and read, with no list or delete; only when backup is enabled with provider: minio.
      credentialsSecretName: my-constructive-minio-credentials
      prefix: postgres/backups
```

### Backup retention

Old backups are removed either by the postgres template's **retention cleanup** (`postgres.backup.retention`, AWS S3 and MinIO; see its [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention)) or by a **lifecycle rule** on the bucket (any provider). Use one, not both. For a lifecycle rule, expire objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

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

**MinIO** (adds a rule alongside existing ones; run it as the MinIO root user, not the backup user):

```bash
mc ilm rule add --expire-days 30 --noncurrent-expire-days 1 --prefix "postgres/backups/" ALIAS/BUCKET_NAME
mc ilm rule ls ALIAS/BUCKET_NAME
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Deploying modules

- **Workspace layout**: a pgpm workspace (`pgpm.json` at `modules.path`, packages under it). `modules.packages` takes the pgpm package names (the `%project` in each `pgpm.plan`), deployed in the order listed.
- **Dependencies**: `pgpm deploy` installs nothing. Commit everything your packages require to the workspace (the `pgpm install` output) or bake it into your image. Native extensions such as `pgcrypto` and `postgis` need nothing extra.
- **Grants**: your modules grant `anonymous` and `authenticated` what they may use. A table with no grant answers `permission denied`.
- **New versions**: set a new `modules.git.ref` (or a new `image` tag) and `helm upgrade`. A restart with the same settings skips the deploy, so a branch name never picks up new commits.
- **Failed deploy**: the new replica stops with the pgpm error in its logs and never becomes ready, while the old replicas keep serving. Fix the module or revert the upgrade.
- **Image source**: build `FROM constructiveio/constructive:08e422d`, `COPY` your workspace to an absolute path, set `image` to your image, `modules.source: image` and `modules.path` to that path.

## Upgrading from 1.1.0

1.2.0 moves the bundled PostgreSQL to template version 4.2.0 (from 4.1.0). Keep the same values file and secrets. With backups on, the backup job now verifies each upload and needs only write and read: to take delete away from it, replace its credential as in the postgres template's [Upgrading to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential) (AWS: the IAM policy's JSON; MinIO: a new writer user and secret; Google Cloud Storage: nothing to do). If you set `postgres.backup.image` yourself, use 19.2.0 or later.

## Upgrading from 1.0.0

The database stays on PostgreSQL 18: upstream publishes `postgres-plus` only for PostgreSQL 17 and 18, so this version moves the default image to upstream's current PostgreSQL 18 build (PostgreSQL 18.7, PostGIS 3.6.4, pgvector 0.8.7) and a plain upgrade needs no action. The data directory stays in place, as for any PostgreSQL minor update, and the pgvector and PostGIS extensions keep working as installed. The Console upgrade wizard does the same: a release on the 1.0.0 default image moves to the new build, and an image you set yourself is kept (**Database server → PostgreSQL image**).

A data directory only opens with its own PostgreSQL major, and a guard checks that before the server starts. With a `postgres.image` of another major, the server is not started, nothing on the volume changes, `RELEASE_NAME-postgres` stays not ready, the GraphQL server's boot stops with `FATAL` while it waits for the database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

If you set your own `postgres.image`, keep it on the major its data was created with, and keep it in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values).

## Connecting

| Who | Endpoint | Notes |
|---|---|---|
| Workloads allowed by `internalAccess` | `http://RELEASE_NAME-constructive.GVC_NAME.cpln.local:3000/graphql` | POST GraphQL with the headers below. |
| You, from your machine | `cpln port-forward RELEASE_NAME-constructive 3000:3000 --gvc GVC_NAME`, then `http://localhost:3000/graphql` | POST with the headers below, or browse it in GraphiQL (next section). |
| PostgreSQL (superuser) | `RELEASE_NAME-postgres.GVC_NAME.cpln.local:5432` | The database credentials secret. |

Every request sends these headers:

| Header | Value |
|---|---|
| `X-Schemata` | the schemas to expose, comma-separated, e.g. `app_public` |
| `X-Database-Id` | `00000000-0000-4000-8000-000000000c01` (fixed for every install) |
| `X-Actor-Id` | the acting user's UUID; requests run as `authenticated` with `jwt.claims.user_id` set to it. Without it they run as `anonymous` |

```bash
curl -s http://RELEASE_NAME-constructive.GVC_NAME.cpln.local:3000/graphql \
  -H 'content-type: application/json' \
  -H 'X-Schemata: app_public' \
  -H 'X-Database-Id: 00000000-0000-4000-8000-000000000c01' \
  -H 'X-Actor-Id: 7d3b8c1e-0000-4000-8000-000000000001' \
  --data '{"query":"query { __typename }"}'
```

### Browsing the API in GraphiQL

The server ships GraphiQL at `/graphiql`, but the page itself needs `X-Database-Id` and `X-Schemata`, which a browser does not send, so a bare tab gets a 404.

1. `cpln port-forward RELEASE_NAME-constructive 3000:3000 --gvc GVC_NAME`.
2. Add `X-Database-Id: 00000000-0000-4000-8000-000000000c01` and `X-Schemata: <your schemas>` to every request to `localhost:3000`, with a browser extension that sets request headers or a local proxy that adds them.
3. Open `http://localhost:3000/graphiql` (or the proxy's address), and set `{"X-Actor-Id": "<user UUID>"}` in its Headers pane to query as that user; leave it empty to query as `anonymous`.

The Docs pane lists the types and mutations generated from your modules. If the page stops loading after a while, restart the `cpln port-forward`; browsers can stall a long-lived tunnel.

## Important Notes

- `X-Actor-Id` is trusted as sent, and `X-Schemata` can name any schema the server login can read. Allow only workloads you trust in `internalAccess`; there is no public endpoint for this reason.
- The server login is re-created on every start. To rotate its password, change `password` with `cpln secret edit LOGIN_SECRET_NAME`, then run `cpln workload force-redeployment RELEASE_NAME-constructive --gvc GVC_NAME`.
- Do not edit the database credentials secret after install: PostgreSQL keeps the original credentials, and the server's boot authenticates with the secret, so a changed value stops the server from starting.
- Keep `postgres.image` on an image with PostGIS: Constructive's base modules require it, and a backup restores only into such a server.
- **The bundled PostgreSQL is PostgreSQL 18.** Keep `postgres.image` on PostgreSQL 18 (or the major your data was created with): an image of another major refuses to start, with the data untouched. See **Upgrading from 1.0.0**.
- Jobs that modules enqueue are not processed: this template runs no job worker.
- A PostgreSQL restart interrupts the API at any replica count, and the first `helm upgrade` after an install can restart it.
- Use a single-location GVC: the bundled database runs in one location. Uninstalling deletes the database volume.
- Upgrading from 1.0.0 turns on daily snapshots of the database volume (`postgres.volumeset.snapshots.schedule`); set it to `""` to keep them off.

## Links

- [Constructive on GitHub](https://github.com/constructive-io/constructive)
- [Constructive quickstart](https://github.com/constructive-io/constructive/blob/main/QUICKSTART.md)
- [GraphQL server reference](https://github.com/constructive-io/constructive/tree/main/graphql/server)
- [pgpm modules](https://github.com/constructive-io/pgpm-modules)
