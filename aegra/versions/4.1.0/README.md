# Aegra

This app deploys [Aegra](https://github.com/aegra/aegra), an open-source agent server compatible with the LangGraph Agent Server API: assistants, threads, background runs, streaming, the store and crons for the LangGraph agents in your image. It runs on a bundled PostgreSQL with pgvector and a bundled Redis, and works with the LangGraph SDK and frontends such as Agent Chat UI.

## Architecture

- **Aegra** (`RELEASE_NAME-aegra`): standard workload serving the API on port 2026, 1 replica by default. Replicas share PostgreSQL and Redis, so they are interchangeable; a run on a lost replica is picked up by another.
- **PostgreSQL (single instance, default)**: the `postgres` template running a pgvector image (PostgreSQL 19 with pgvector 0.8.7). Holds threads, runs, checkpoints and the store. It refuses to start on a data directory from another PostgreSQL major version and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **PostgreSQL (HA, optional)**: the `postgres-highly-available` template instead (PostgreSQL 18 for a new cluster): 3 Patroni replicas, 3 etcd replicas and an HAProxy leader endpoint that Aegra connects through. The members and etcd accept connections only from the release's own workloads.
- **Redis**: the `redis` template as one node, the job queue and run event streams. Runs are recovered from PostgreSQL if it restarts.
- **Identity + policy**: `reveal` on exactly the secrets you name (database credentials, and the optional agent, Langfuse and Redis secrets). The template creates no secrets.

## Prerequisites

**The database credentials secret must exist BEFORE you install**. The bundled PostgreSQL initializes with it and Aegra connects with it:

```bash
cpln secret create-dictionary --name my-aegra-db-credentials \
  --entry username=aegra \
  --entry password="$(openssl rand -hex 32)" \
  --entry database=aegra
```

Secret names are org-wide, so give each release its own secret.

**If a secret the release names does not exist at install time, the deployment waits silently**: `cpln logs` returns nothing. The only signal is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-aegra --gvc GVC_NAME -o yaml`. Create the secret and it recovers on its own within about 10 minutes, or right away with `cpln workload force-redeployment RELEASE_NAME-aegra --gvc GVC_NAME`.

**Backups (optional)**: a bucket and a Control Plane cloud account (on AWS also a bucket-scoped IAM policy), set up as in the [postgres](https://docs.controlplane.com/template-catalog/templates/postgres) or [postgres-highly-available](https://docs.controlplane.com/template-catalog/templates/postgres-highly-available) template; MinIO needs a dictionary secret with `accessKey` and `secretKey`.

**Optional secrets**, each a dictionary created the same way: agent secrets (any keys your agent reads, such as `OPENAI_API_KEY`), Langfuse keys (`publicKey`, `secretKey`), and a Redis password (`password`, URL-safe: letters, digits, `-`, `_`, `.`).

**Public access** needs your own image with an auth handler (see [Authentication](#authentication)). The chart refuses `publicAccess.enabled: true` until you set `auth.handlerConfigured: true`.

## Bring your own agent

The default image is a community build of Aegra 0.13.3 with Aegra's example agents: `stress_test` runs with no model key, and `agent` needs `OPENAI_API_KEY` in the agent secrets. To serve your own graphs, build an image from it with your code and an `aegra.json`:

```dockerfile
FROM upstreamyard/aegra:0.13.3
USER root
COPY requirements.txt /app/agents/requirements.txt
RUN pip install --no-cache-dir -r /app/agents/requirements.txt
COPY . /app/agents
USER 10001
ENV AEGRA_CONFIG=/app/agents/aegra.json
```

```json
{
  "dependencies": ["."],
  "graphs": { "my_agent": "./my_agent/graph.py:graph" }
}
```

Build and push it to your org's private registry, then set `aegra.image` to the printed `image` value:

```bash
cpln image build --name my-agent:1 --dockerfile Dockerfile --push   # builds linux/amd64
```

Only your graphs are served; the example agents of the default image are not registered. Each graph appears in `/assistants/search` under an id generated from its name (the `graph_id` is the name you listed in `aegra.json`); call it with `"assistant_id": "my_agent"`.

## Authentication

Aegra lets every caller in as `anonymous` unless the `aegra.json` in your image names an auth handler: a Python function that reads the request headers and returns a user or raises ([Aegra authentication](https://docs.aegra.dev/guides/authentication)). The default image has none, so keep `publicAccess` off with it and use `cpln port-forward`.

To add one, put a handler next to your graphs, name it in `aegra.json`, and build the image as in [Bring your own agent](#bring-your-own-agent). This handler accepts one shared API key in the `X-Api-Key` header, the header the hosted Agent Chat UI sends:

```python
# my_auth.py
import hmac
import os

from langgraph_sdk import Auth

auth = Auth()


@auth.authenticate
async def authenticate(headers: dict) -> dict:
    expected = os.environ.get("AEGRA_API_KEY", "")
    supplied = headers.get("x-api-key", "")
    if not expected or not hmac.compare_digest(supplied.encode(), expected.encode()):
        raise Auth.exceptions.HTTPException(status_code=401, detail="Invalid or missing API key")
    return {"identity": "api-key-user", "is_authenticated": True}
```

```json
{
  "dependencies": ["."],
  "graphs": { "my_agent": "./my_agent/graph.py:graph" },
  "auth": { "path": "./my_auth.py:auth" }
}
```

Create the key as an agent secret and pass it to the handler:

```bash
cpln secret create-dictionary --name my-aegra-agent-secrets \
  --entry AEGRA_API_KEY="$(openssl rand -hex 32)"
```

```yaml
aegra:
  image: MY_AGENT_IMAGE         # the image value cpln image build printed
agentSecrets:
  secretName: my-aegra-agent-secrets
  keys: [AEGRA_API_KEY]
auth:
  handlerConfigured: true       # the chart sets AUTH_TYPE=custom
publicAccess:
  enabled: true
```

The health endpoints (`/ready`, `/live`, `/health`), `/info` and `/docs` stay open; the API endpoints need the key. A JWT or OAuth handler works the same way: read the `authorization` header and verify the token (examples in the Aegra guide).

With `auth.handlerConfigured: true` the chart sets `AUTH_TYPE=custom`, and Aegra refuses to start (`AuthLoadError` in the logs) when `aegra.json` names no handler or the handler does not load, so a broken image never serves without auth. Build your image on Aegra 0.13.0 or later: older versions ignore `AUTH_TYPE`. A request without the key gets 401:

```bash
curl -s -o /dev/null -w '%{http_code}\n' -X POST PUBLIC_URL/assistants/search -H 'content-type: application/json' -d '{}'   # 401
```

## Configuration

### Aegra

```yaml
aegra:
  image: upstreamyard/aegra:0.13.3   # your agent image (see Bring your own agent)
  # set aegra.replicas: 2 and postgresHA.enabled: true for near-zero-downtime upgrades and failover
  replicas: 1                   # 1-10
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 1Gi
  requestTimeoutSeconds: 600    # longest /runs/wait or /runs/stream request on the public URL before it is cut (1-3600)
  extraEnv: []                  # plain settings, e.g. [{name: LOG_LEVEL, value: DEBUG}]
```

### Agent secrets

```yaml
agentSecrets:
  secretName: ""                # e.g. my-aegra-agent-secrets
  keys: []                      # each listed key becomes an env var, e.g. [OPENAI_API_KEY]
```

### Access

```yaml
auth:
  handlerConfigured: false      # true = your image has an auth handler; the chart sets AUTH_TYPE=custom
publicAccess:
  enabled: false                # true = public *.cpln.app URL; refused unless auth.handlerConfigured is true
internalAccess:
  type: same-gvc                # none | same-gvc | same-org | workload-list
  workloads: []                 # used only with workload-list
```

### Langfuse tracing

```yaml
langfuse:
  secretName: ""                # dictionary with publicKey and secretKey; "" = tracing off
  baseUrl: http://my-langfuse-langfuse-web.my-gvc.cpln.local:3000   # or https://cloud.langfuse.com
```

### Database

```yaml
postgres:                       # every knob of the postgres template
  enabled: true
  image: pgvector/pgvector:0.8.7-pg19   # a release upgraded from 1.x keeps -pg18 (Upgrading from 1.x)
  config:
    credentialsSecretName: my-aegra-db-credentials   # REQUIRED, create before install
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 1Gi
  volumeset:
    capacity: 10                # GiB (minimum 10)
  backup:                       # scheduled backups to object storage (postgres template)
    enabled: false
    image: ghcr.io/controlplane-com/backup-images/postgres-backup:19.2.0   # also backs up a server pinned to -pg18
    schedule: "0 2 * * *"       # daily at 2am UTC
    resources:
      cpu: 100m
      memory: 128Mi
    provider: aws               # aws, gcp or minio
    aws:
      bucket: my-aegra-backup-bucket
      region: us-east-1
      cloudAccountName: my-aegra-backup-cloudaccount
      policyName: my-aegra-backup-policy
      prefix: postgres/backups
    gcp:
      bucket: my-aegra-backup-bucket
      cloudAccountName: my-aegra-backup-cloudaccount
      prefix: postgres/backups
    minio:                      # any S3-compatible endpoint
      endpoint: http://my-minio-workload:9000
      bucket: my-aegra-backup-bucket
      credentialsSecretName: my-aegra-minio-credentials   # dictionary: accessKey, secretKey
      prefix: postgres/backups

postgresHA:                     # every knob of the postgres-highly-available template
  enabled: false                # enable exactly one of postgres / postgresHA
  image: controlplanecorporation/patroni-postgres:0.9   # PostgreSQL 18 for new clusters; an existing cluster keeps 17
  config:
    credentialsSecretName: my-aegra-db-credentials
  replicas: 3
  resources:                    # per Patroni replica
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 512Mi
    maxMemory: 2Gi
  volumeset:
    capacity: 10                # GiB per replica (minimum 10)
  backup:                       # provider, aws, gcp, minio: same keys and defaults as postgres.backup
    enabled: false
    mode: logical               # logical or wal-g
    resources:
      cpu: 100m
      memory: 512Mi             # 128Mi OOM-kills wal-g mid-backup
    logical:
      image: ghcr.io/controlplane-com/backup-images/postgres-backup:18.2.0   # backs up PostgreSQL 17 and 18 clusters
      schedule: "0 2 * * *"     # daily at 2am UTC
    walg:
      intervalSeconds: 21600    # every 6 hours
```

### Backup retention

On the single-instance database with S3 or MinIO, `postgres.backup.retention` can delete old verified backups on a schedule, with its own credential: see [Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention) in the postgres template. Otherwise the backup job only uploads and never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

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

### Redis

```yaml
redis:
  mode: dev                     # required: one node; Aegra cannot use Sentinel
  redis:
    image: redis:8
    resources:
      maxCpu: 200m
      maxMemory: 256Mi
      minCpu: 80m
      minMemory: 128Mi
    auth:
      fromSecret:
        enabled: false          # true = Redis requires the password in the secret below
        name: ""                # e.g. my-aegra-redis
        passwordKey: password
```

## Connecting

| What | Where |
|---|---|
| Internal API | `http://RELEASE_NAME-aegra.GVC_NAME.cpln.local:2026` |
| From your machine | `cpln port-forward RELEASE_NAME-aegra 2026:2026 --gvc GVC_NAME`, then `http://localhost:2026` |
| Public URL (`publicAccess.enabled`) | `status.canonicalEndpoint` of `cpln workload get RELEASE_NAME-aegra --gvc GVC_NAME -o yaml` |
| API docs | `/docs` on any of the above |

Point the LangGraph SDK (`langgraph_sdk.get_client(url=...)`) or Agent Chat UI at the URL and use the graph name as the assistant id.

Aegra has no UI of its own. To chat with an agent in a browser, open the hosted [Agent Chat UI](https://agentchat.vercel.app) and enter your public URL as the deployment URL, a graph name as the assistant ID, and your API key in the **LangSmith API Key** field. The UI sends the key as `X-Api-Key`, which the handler in [Authentication](#authentication) checks. The browser calls Aegra directly, so it needs the public URL.

With the SDK, pass the same key: `get_client(url=PUBLIC_URL, api_key=KEY)` sends it as `X-Api-Key`.

## Upgrading from 3.x

4.0.0 moves the bundled PostgreSQL to template version 4.1.0 → 4.2.0 (single instance) and 3.2.0 → 4.0.0 (highly available), and the bundled Redis from 3.9.2 to 4.0.0. Keep the same values file and secrets; Aegra, its data and its endpoints are unchanged.

- **Highly available database:** the members restart one after another, so writes pause briefly while the leader changes. Afterwards the members and etcd accept connections only from this release's own database workloads: Aegra and anything else on the HAProxy endpoint (`RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432`) are unaffected, but a client that connected to a member (`replica-N.RELEASE_NAME-postgres-ha…`) or to etcd directly stops working, so move it to the HAProxy endpoint first. Changes through Patroni's REST API on port 8008 now need user `patroni` and the `password` of your database credentials secret ([postgres-highly-available README](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md)). A firewall change takes from about 30 seconds to 10 minutes to apply everywhere.
- **Single-instance backups** (`postgres.backup`): each backup is now verified and recorded with a manifest by backup image 19.2.0, and old ones can be deleted with `postgres.backup.retention` ([Backup retention](#backup-retention)). Backups keep working with your current bucket permissions; to stop the backup job from deleting, follow [Upgrading to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential) in the postgres template.
- **Redis:** this chart keeps Redis off public access, which Redis 4.0.0 refuses without a password, so nothing changes.

## Upgrading from 2.x

3.0.0 moves the default image from Aegra 0.11.0 to 0.13.3 and refuses `publicAccess.enabled: true` unless `auth.handlerConfigured` is also true. A release with public access off upgrades with the same values.

- **Data:** the database schema is unchanged between 0.11.0 and 0.13.3; threads, runs, checkpoints and the store carry over.
- **Your own image:** rebuild it `FROM upstreamyard/aegra:0.13.3`. Aegra 0.12.0 fixed a [security advisory](https://github.com/aegra/aegra/security/advisories/GHSA-9m3w-47v5-v54c) in which a handler that failed to load left the server without auth. Since 0.12.0 an `AEGRA_CONFIG` that names a missing file stops Aegra from starting. Since 0.13.2 a malformed cron timezone gets 422.
- **Your image has an auth handler** (`"auth"` in its `aegra.json`): add `auth.handlerConfigured: true` to your values. The chart then sets `AUTH_TYPE=custom`, and Aegra refuses to start if the handler is missing or does not load.
- **It has none:** anyone with the URL can run your agents today. Upgrade with `publicAccess.enabled: false` and reach Aegra with `cpln port-forward`, or add a handler first ([Authentication](#authentication)).
- `AUTH_TYPE` in `aegra.extraEnv` or `agentSecrets.keys` is now refused; the chart sets it from `auth.handlerConfigured`.

Turning public access off removes the public URL within a few minutes; clients that used it, such as a hosted Agent Chat UI, stop connecting.

## Upgrading from 2.0.0

2.1.0 moves the bundled PostgreSQL to template version 4.0.2 → 4.1.0 (single instance) and 3.0.0 → 3.1.0 (highly available), and the bundled Redis from 3.9.0 to 3.9.2. Keep the same values file and secrets.

- **Daily database snapshots turn on.** Earlier versions scheduled none. The PostgreSQL volumes are now snapshotted daily at 03:00 UTC and each snapshot kept 7 days (`postgresHA.volumeset.snapshots.schedule` / `postgres.volumeset.snapshots.schedule` and `retentionDuration`). Set the schedule to `""` to keep them off; the platform takes snapshots at most hourly, and a more frequent schedule is refused at render.
- The Redis backup identity, if you turned on `redis.backup` with AWS, no longer carries the `cpln-connector` policy, only your bucket-scoped one.

The upgrade restarts the database and Redis workloads one replica at a time.

## Upgrading from 1.x

**Single-instance database (`postgres.enabled: true`, the default):** new installs run PostgreSQL 19 (`pgvector/pgvector:0.8.7-pg19`). A 1.x release's data directory was created by PostgreSQL 18, and a data directory only opens with its own major. The chart converts data only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, Aegra restarts until its database is back, and the logs repeat `[pg-guard] REFUSING TO START`.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18:** run the upgrade with the pgvector image pinned to 18, and keep it in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). Pin the pgvector image (the guard's log names it): Aegra needs the pgvector extension. The Console upgrade wizard keeps the installed image for you and warns before a change to another major.

```yaml
postgres:
  image: pgvector/pgvector:0.8.7-pg18
```

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set postgres.image=pgvector/pgvector:0.8.7-pg18
```

**Move to PostgreSQL 19 in place (recommended):** the chart converts the existing data with `pg_upgrade`
(the [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image), keeping the same release, endpoint
and credentials. The database is down while its data is converted, and the app reconnects when it is back. The upgrade installs pgvector for both majors from the PostgreSQL apt repository, so the database needs outbound HTTPS to `apt.postgresql.org` and `deb.debian.org`.

1. Take a backup first, or a snapshot of the `RELEASE_NAME-pg-vs` volume set.
2. Upgrade with the in-place upgrade on, and remove any `postgres.image: pgvector/pgvector:0.8.7-pg18` pin from your values file:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=true \
     --set postgres.image=pgvector/pgvector:0.8.7-pg19
   ```

3. Wait until the logs show the conversion finished:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "Upgrade to PostgreSQL"' --since 30m
   ```

4. Upgrade again with it off. The database restarts once more, on the `pgvector/pgvector:0.8.7-pg19` image:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=false \
     --set postgres.image=pgvector/pgvector:0.8.7-pg19
   ```

If the logs repeat `[pg-upgrade] HOLDING` instead, the conversion stopped before it finished and the original
PostgreSQL 18 files are in `PGDATA/old`: follow "If the upgrade is interrupted" under
[Upgrading from 3.x](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.3.0/README.md#upgrading-from-3x) in the postgres README, with `postgres.majorUpgrade.enabled=false` and
`postgres.image=pgvector/pgvector:0.8.7-pg18` in place of the keys shown there.

**Or move to PostgreSQL 19 side by side** (dump and restore into a new release in the same GVC; runs pause during the copy):

1. Install this version as a **new release** with the **same** database credentials secret (and the same agent, Langfuse and Redis secrets). Wait until `NEW_RELEASE-aegra` is ready: it creates an empty schema.
2. Stop Aegra on both releases (the databases keep running):

   ```bash
   cpln workload stop OLD_RELEASE-aegra NEW_RELEASE-aegra --gvc GVC_NAME
   ```

3. Stream the old database into the new one, from inside the new database container. The PostgreSQL 19 `pg_dump` reads the old server, and `--clean --if-exists` first drops what the new Aegra created:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -q'
   ```

4. Start the new Aegra, check that your threads are there (`POST /threads/search`), and point your clients at `NEW_RELEASE-aegra`:

   ```bash
   cpln workload start NEW_RELEASE-aegra --gvc GVC_NAME
   ```

5. Uninstall the old release.

**Highly available database (`postgresHA.enabled: true`):** a plain upgrade works, and the cluster stays on PostgreSQL 17, the major it was created with, on the new `patroni-postgres:0.9` image; new HA releases start on PostgreSQL 18. To move an existing cluster to 18, follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the postgres-highly-available template. The second release there is a new release of this version with `postgresHA.enabled: true`, `postgres.enabled: false` and the same secrets; this chart names its database workloads `RELEASE_NAME-postgres-ha` and `RELEASE_NAME-postgres-ha-proxy`, so the commands apply as written. Stop both releases' `-aegra` workloads while the copy runs.

## Important Notes

- **Upgrading from 2.1.0 or earlier turns on daily snapshots of the etcd volumes** of the highly available database (in highly available mode), kept 7 days; its database volumes already snapshot daily. Set `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- Aegra has no authentication unless your image names an auth handler in `aegra.json`. The chart refuses `publicAccess` without `auth.handlerConfigured: true`; set it only when your image really has a handler, and check that an unauthenticated request gets 401 ([Authentication](#authentication)).
- Langfuse in another GVC: set that Langfuse release's `internalAccess` to `same-org`, or Aegra cannot reach it.
- Rotating a secret does not restart Aegra; run `cpln workload force-redeployment RELEASE_NAME-aegra --gvc GVC_NAME` afterwards.
- A run whose database stays unreachable for more than 30 seconds ends in `error`; submit it again. Aegra itself restarts until the database is back.
- When a replica stops, Aegra returns its in-flight runs to the queue, and they are retried on a live replica (or on the same one after it restarts).
- The first `helm upgrade` after an install can restart the bundled database and Redis, which briefly interrupts the API.
- Firewall changes (`publicAccess`, `internalAccess`) take from 30 seconds to several minutes to take effect.
- **PostgreSQL 19 for new installs only.** A release upgraded from 1.x keeps PostgreSQL 18 only with `postgres.image: pgvector/pgvector:0.8.7-pg18` in its values; without it the database refuses to start (data untouched). See [Upgrading from 1.x](#upgrading-from-1x).
- Use a single-location GVC: the bundled database and Redis run in one location.
- Uninstalling deletes the database volume, and with it every thread, run and checkpoint.

## Links

- [Aegra documentation](https://docs.aegra.dev)
- [Aegra deployment guide](https://docs.aegra.dev/guides/deployment)
- [Aegra authentication](https://docs.aegra.dev/guides/authentication)
- [Aegra observability](https://docs.aegra.dev/guides/observability)
- [Aegra on GitHub](https://github.com/aegra/aegra)
- [Agent Chat UI](https://github.com/langchain-ai/agent-chat-ui)
