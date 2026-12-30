# n8n

> **Upgrading from 3.x:** this version runs n8n 3, which migrates the database on its first start, and n8n 2.x
> cannot read it afterwards. Back up the database and run n8n's Migration Report first — see
> [Upgrading from 3.x](#upgrading-from-3x).

This app deploys [n8n](https://n8n.io/) — a workflow automation platform (fair-code, [Sustainable Use License](https://docs.n8n.io/choose-n8n/faircode-license/)) — backed by a highly available PostgreSQL cluster by default. The editor, REST API, and webhook endpoints are served on one public HTTPS endpoint, and the instance owner account is pre-provisioned at install so there is never an unauthenticated setup page.

## Architecture

- **n8n**: Stateful workload (single replica) serving the editor, API, and webhooks on port 5678; public URLs are derived from the canonical endpoint at start.
- **Volumeset**: 10 GiB persistent storage for instance config and binary execution data (`/home/node/.n8n`).
- **PostgreSQL (HA, default)** (subchart): the `postgres-highly-available` template (PostgreSQL 18 for new clusters) — 3× Patroni Postgres, 3× etcd, and a 2-replica HAProxy leader endpoint n8n connects through. The members and etcd accept connections only from the database's own workloads; everything else, n8n included, connects through HAProxy.
- **PostgreSQL (dev/lightweight, optional)** (subchart): the single-instance `postgres` template (PostgreSQL 19) instead, for lighter deployments.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. Postgres initializes from it and n8n connects with it, in either database mode.
- **Secrets, identity, and policy**: a start-script secret, and a least-privilege policy granting the n8n identity `reveal` on exactly the secrets it uses — including the three prerequisite secrets you create.
- **Optional database backups** (subchart): logical dumps or WAL-G archiving to S3, GCS, or an S3-compatible endpoint.

## Prerequisites

**Three secrets must exist BEFORE you install.** They hold credentials and long-lived key material, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install, and the n8n login form is on a public endpoint.

### 1. Encryption key — an **opaque** secret

```bash
printf '%s' "$(openssl rand -hex 24)" | cpln secret create-opaque --name my-n8n-encryption-key --encoding plain -f -
```

Set `encryptionKey.secretName` to that name. n8n encrypts every credential it stores with this key. **Back it up — losing it makes all stored credentials permanently undecryptable**, and it must never change after first boot (n8n refuses to start on a key mismatch).

### 2. Instance owner — a **dictionary** secret

n8n accepts only a **bcrypt hash** for the owner password, never plaintext, so hash it first:

```bash
OWNER_HASH=$(htpasswd -bnBC 10 "" 'your-owner-password' | tr -d ':\n')

cpln secret create-dictionary --name my-n8n-owner \
  --entry email=admin@example.com \
  --entry passwordHash="$OWNER_HASH"
```

Set `owner.secretName` to that name. Read it back later with `cpln secret reveal my-n8n-owner -o yaml` (the `-o yaml` is required — the default output does not show the values).

| Key | What it is |
|---|---|
| `email` | The instance owner's login email. |
| `passwordHash` | A bcrypt hash of the owner password. `htpasswd -B` emits the `$2y$` form, which n8n accepts. |

**The owner is re-applied from this secret on every start** (`N8N_INSTANCE_OWNER_MANAGED_BY_ENV`), so editing the secret and restarting the workload is how you rotate the password — and the account cannot be edited from inside n8n.

### 3. Database credentials — a **dictionary** secret

The bundled Postgres initializes with these and n8n connects with them:

```bash
cpln secret create-dictionary --name my-n8n-db-credentials \
  --entry username=n8n \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=n8n
```

Set the `credentialsSecretName` of the database mode you use to that name — `postgresHA.config.credentialsSecretName` (default, HA) or `postgres.config.credentialsSecretName` (single-instance). Postgres applies it only when its data directory is first initialized, so editing the secret later does not change the database password — and n8n then fails to connect. Secret names are org-wide, so give each n8n release its own.

**If any of the three secrets does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments <release>-n8n --gvc <gvc> -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own in roughly 6–10 minutes — poll rather than time-boxing — or clear it immediately with `cpln workload force-redeployment <release>-n8n --gvc <gvc>` (~90 s).

- For optional database backups: a bucket and access setup for one of the supported providers (see [Backup storage setup](#backup-storage-setup)). With `provider: minio` (either database mode), the endpoint's keys are a prerequisite `dictionary` secret — see that section.

## Configuration

### n8n

```yaml
image: n8nio/n8n:3.6.6        # tags before 3.6.1 are refused at render

resources:
  minCpu: 250m
  minMemory: 512Mi
  maxCpu: 1000m
  maxMemory: 1Gi

encryptionKey:
  secretName: my-n8n-encryption-key # your pre-created opaque secret (see Prerequisites)

owner:                        # instance owner, re-applied from the secret on every start
  secretName: my-n8n-owner    # your pre-created dictionary secret (see Prerequisites)
  firstName: Instance
  lastName: Owner

timezone: UTC                 # IANA timezone for Schedule triggers and $now

extraEnv: []                  # plain n8n env vars, e.g. [{name: N8N_RUNNERS_TASK_TIMEOUT, value: "300"}]

volumeset:
  capacity: 10                # GiB — instance config and binary execution data
  snapshots:
    schedule: "0 3 * * *"    # snapshots of the n8n volume, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Access

```yaml
publicAccess:
  enabled: true               # editor + webhooks on the canonical *.cpln.app HTTPS endpoint

internalAccess:               # internal firewall scope (in-GVC webhook callers)
  type: same-gvc              # none, same-gvc, same-org, workload-list
  workloads: []               # used with workload-list, e.g. //gvc/GVC/workload/NAME
```

### PostgreSQL

Exactly one of the two databases must be enabled (the chart enforces this at render).

```yaml
postgresHA:                   # default: highly available PostgreSQL
  enabled: true
  config:
    credentialsSecretName: my-n8n-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  replicas: 3
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters (bundles 14-18); tags 0.1-0.7 are refused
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
    credentialsSecretName: my-n8n-db-credentials # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  volumeset:
    capacity: 10              # GiB
  backup:
    enabled: false            # optional — see Backup storage setup
```

## Connecting

| What | Value |
|---|---|
| Editor / API (public) | the canonical endpoint — read `status.canonicalEndpoint` from `cpln workload get {release}-n8n --gvc {gvc} -o yaml` |
| Production webhooks | `{canonical endpoint}/webhook/<path>` |
| Test webhooks | `{canonical endpoint}/webhook-test/<path>` |
| Internal (same GVC) | `http://{release}-n8n.{gvc}.cpln.local:5678` |
| Login | the `email` and the password behind `passwordHash` in your `owner.secretName` secret |
| Postgres (internal, HA mode) | `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432`, credentials from your `postgresHA.config.credentialsSecretName` secret |
| Postgres (internal, single mode) | `{release}-postgres.{gvc}.cpln.local:5432`, credentials from your `postgres.config.credentialsSecretName` secret |

## Upgrading from 4.0.0

4.0.1 moves the bundled high-availability database to `postgres-highly-available` 4.0.2, whose proxy runs HAProxy 3.0.33 (2.9 is end of life and carries the critical CVE-2026-55203) and whose optional PgBouncer runs 1.25.2 (CVE-2026-6665). n8n, your values and your data are unchanged; `helm upgrade` in place. With `postgresHA.enabled: true` (the default) the database members restart one at a time, so writes pause briefly while the leader changes.

## Upgrading from 3.x

4.0.0 moves n8n from 2.45.4 to 3.6.6, which closes high-severity advisories in 2.45.4 (code execution on the
host, owner-account takeover). Your secrets, values, database and endpoint stay the same, but on its first
start n8n 3 migrates the database, and n8n 2.x cannot run on it afterwards. **The only way back is a backup
taken before the upgrade.**

1. **Run the Migration Report** in the n8n editor of your current release (**Settings > Migration Report**) and
   fix what it lists as *Upgrade blocked* or *Executions will fail*. Workflows that use nodes n8n 3 removed
   (Function, Function Item, Cron, Interval, Item Lists, the legacy OpenAI nodes, …) stop running after the
   upgrade, and a Slack Trigger needs the Slack app's signing secret on its credential.
2. **Back up the database** to a file on your machine (plain SQL text). HA mode:

   ```bash
   cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --container patroni-postgres -- \
     pg_dump -h RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local -d DATABASE > n8n-before-4.0.0.sql
   ```

   Single-instance mode:

   ```bash
   cpln workload exec RELEASE_NAME-postgres --gvc GVC_NAME --container postgresql -- \
     bash -c 'pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > n8n-before-4.0.0.sql
   ```

   `DATABASE` is the `database` key of your database credentials secret. Check that the file contains
   `-- PostgreSQL database dump complete` near its end.
3. **Upgrade** as usual. The editor and webhooks are down for a few minutes while n8n restarts and migrates the
   database. A `binaryData` folder left on the n8n volume by an older n8n is renamed to `storage`.

**Defaults n8n 3 changes**, each restorable with `extraEnv`:

| n8n 3 behaviour | To keep the 2.x behaviour |
|---|---|
| Code node tasks time out after 60 s (was 300 s) | `{name: N8N_RUNNERS_TASK_TIMEOUT, value: "300"}` |
| Community nodes installed from npm that n8n has not verified stop loading | `{name: N8N_UNVERIFIED_PACKAGES_ENABLED, value: "true"}` |
| Chat Hub is off | `{name: N8N_ENABLED_MODULES, value: "chat-hub"}` |
| The Compression node refuses archives over 256 MiB or 1,000 entries | `N8N_COMPRESSION_NODE_MAX_DECOMPRESSED_SIZE_BYTES` / `N8N_COMPRESSION_NODE_MAX_ZIP_ENTRIES` |

The editor also enforces a Content Security Policy now. The full list of changes is in n8n's
[v3.0 breaking changes](https://docs.n8n.io/changelog/v30-breaking-changes).

**To go back to 3.1.0** (n8n 2.45.4) in HA mode, restore the backup into an emptied schema, then downgrade the chart:

```bash
cpln workload stop RELEASE_NAME-n8n --gvc GVC_NAME
cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --container patroni-postgres -- \
  psql -h RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local -d DATABASE -v ON_ERROR_STOP=1 -q \
  -c 'DROP SCHEMA public CASCADE' -c 'CREATE SCHEMA public'
cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --container patroni-postgres --stdin -- \
  psql -h RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local -d DATABASE -v ON_ERROR_STOP=1 -q < n8n-before-4.0.0.sql
cpln helm upgrade RELEASE_NAME CHART --version 3.1.0 --gvc GVC_NAME -f my-values.yaml
```

The upgrade starts n8n 2.45.4 again on the restored database. Anything created after the backup is lost.

## Upgrading from 2.x

3.0.0 moves the HA database to `postgres-highly-available` 4.0.0 and the single-instance database to `postgres`
4.2.0. No new secret or value is needed, and the data, credentials and connection endpoints are unchanged.

**HA mode (the default):**

- **The members and etcd accept connections only from the database's own workloads** (the members, HAProxy
  and, when on, the logical backup). n8n already connects through HAProxy and is unaffected. Anything else that connected to a member directly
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

To move an existing HA cluster to PostgreSQL 18, copy it into a new release: follow [Upgrading an existing cluster to PostgreSQL 18](https://github.com/controlplane-com/templates/blob/main/postgres-highly-available/versions/4.0.0/README.md#upgrading-an-existing-cluster-to-postgresql-18) in the `postgres-highly-available` README, with a new n8n release (same three prerequisite secrets) in place of the second database release, and both n8n workloads stopped during the copy.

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

**Or move to PostgreSQL 19 side by side** (n8n gets a new endpoint; the editor and webhooks are down during the copy):

1. Stop the old n8n, so nothing writes to its database: `cpln workload stop OLD_RELEASE-n8n --gvc GVC_NAME`.
2. Install this version as a NEW release in single-instance mode with the **same three prerequisite secrets**. The encryption key must be the same, or the copied credentials cannot be decrypted, and the copied database role keeps the old password.
3. Once `NEW_RELEASE-n8n` is ready, stop it (`cpln workload stop NEW_RELEASE-n8n --gvc GVC_NAME`), then replace its empty database with a copy of the old one, from inside the new PostgreSQL container:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'export PGPASSWORD="$POSTGRES_PASSWORD"
      psql -U "$POSTGRES_USER" -d postgres -v ON_ERROR_STOP=1 -q \
        -c "DROP DATABASE \"$POSTGRES_DB\" WITH (FORCE)" -c "CREATE DATABASE \"$POSTGRES_DB\" OWNER \"$POSTGRES_USER\"" &&
      pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" |
        psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

4. Start the new n8n (`cpln workload start NEW_RELEASE-n8n --gvc GVC_NAME`), log in, and check your workflows and credentials. Binary data of past executions stays on the old release's volume.
5. Point webhook callers at the new endpoint, then uninstall the old release (this deletes its volumes).

## Upgrading from 1.3.1

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the bundled Postgres template requires on its own. Carrying the old key forward fails the render.

1.3.1 created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or n8n loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-n8n-db \
  --entry username=n8n --entry password='YOUR_CURRENT_PASSWORD' --entry database=n8n
```

Then upgrade with the `credentialsSecretName` of your database mode (`postgresHA.config.` or `postgres.config.`) set to that name and `postgres.credentials` removed. Your current values are in `postgres.credentials` of the 1.3.1 release, and also in the old secret (`cpln secret reveal my-n8n-db-credentials -o yaml`, or whatever name you gave it) until the upgrade deletes it.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so n8n can briefly lose its database; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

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
    "Action": ["s3:ListBucket", "s3:GetBucketLocation", "s3:GetObject", "s3:PutObject",
               "s3:DeleteObject", "s3:GetObjectVersion", "s3:DeleteObjectVersion",
               "s3:AbortMultipartUpload", "s3:ListBucketMultipartUploads", "s3:ListMultipartUploadParts"],
    "Resource": ["arn:aws:s3:::YOUR_BUCKET", "arn:aws:s3:::YOUR_BUCKET/*"]
  }]
}
```

### Google Cloud Storage

1. Create your GCS bucket. Set `backup.gcp.bucket`.
2. If you do not have one, create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your GCP project. Set `backup.gcp.cloudAccountName` — the backup identity is granted access to the bucket keylessly (no stored credentials).

### S3-compatible (MinIO, R2, Wasabi, …)

1. Create your bucket on the server. Set `backup.minio.bucket`.
2. Set `backup.minio.endpoint` to the S3 API address including port. For the `minio` marketplace template in the same GVC, this is `http://WORKLOAD_NAME.GVC_NAME.cpln.local:9000`.
3. Create a `dictionary` secret holding the bucket credentials, and set `credentialsSecretName` to its name on whichever store you use — `postgresHA.backup.minio.credentialsSecretName` or `postgres.backup.minio.credentialsSecretName`. Both take the same secret:

```bash
cpln secret create-dictionary --name my-n8n-minio-credentials \
  --entry accessKey=YOUR_ACCESS_KEY \
  --entry secretKey=YOUR_SECRET_KEY
```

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

Then force-redeploy `RELEASE_NAME-n8n`, which keeps the old password until it restarts. The database itself drops connections for roughly 10–60 s at each switchover, but the app cannot open new connections from the `ALTER ROLE` until its own redeploy finishes (several minutes in all), so rotate in a quiet window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pctl N reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Important Notes

- **Upgrading from 3.x moves n8n to 3.6.6 and cannot be undone without a backup.** Back up the database and run n8n's Migration Report first — see [Upgrading from 3.x](#upgrading-from-3x).
- **Upgrading from 2.x cuts off direct connections to the HA database's members and to etcd.** Move such clients to the HAProxy endpoint first; Patroni REST API changes need the database password (user `patroni`) — see [Upgrading from 2.x](#upgrading-from-2x).
- **Upgrading from 2.1.0 or earlier turns on daily snapshots of the database volumes (and, in highly available mode, its etcd volumes)**, kept 7 days. Earlier versions never scheduled any. Set `postgres.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgresHA.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **2.0.0 moves new databases to PostgreSQL 18 (HA, the default) and 19 (single-instance).** An existing HA cluster keeps PostgreSQL 17 with no action. A single-instance release from 1.x keeps PostgreSQL 18 only with `postgres.image: postgres:18` in its values; without it the database refuses to start and leaves the data untouched. See [Upgrading from 1.x](#upgrading-from-1x).
- **Back up the encryption-key secret** — losing it permanently bricks every credential n8n has stored; never change it after first boot (n8n fails to start on a key mismatch).
- **Create all three secrets before installing.** A missing prerequisite secret leaves the workload waiting on something that does not exist, with zero log lines — see Prerequisites for how to diagnose it.
- **Rotating any prerequisite secret needs a forced redeployment** (`cpln workload force-redeployment`) — a running workload keeps the values it started with.
- **The n8n main instance is single-replica by upstream design** — the default HA Postgres backend removes the database as a failure point.
- **Upgrades restart the single replica** — expect about two minutes of editor/webhook downtime per `helm upgrade` while the replica is recreated and its volume reattaches; the first upgrade after an install also re-applies the bundled database, which can add a couple of minutes.
- **Upgrading from 2.0.0 or earlier turns on daily volume snapshots.** Earlier versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` to keep them off.
- **Upgrading from 1.4.0**: n8n moves from 2.29.8 to 2.45.4 and migrates its database on the first start. Rolling back to 1.4.0 is not supported, so back up the database first. Schedule Triggers set to "every N seconds/minutes" now run N apart from when the workflow was activated, instead of on clock boundaries.
- **Upgrading from 1.4.0 (HA mode)**: the database moves to `controlplanecorporation/patroni-postgres:0.8`, which carries pgvector 0.8.7 (CVE-2026-103484). The database members restart and nothing limits that rollout, so expect a brief interruption of writes while the leader changes; n8n itself restarts as on any upgrade, which is the longer interruption, because its single replica stops before the new one serves. Upgrade in a quiet window. n8n's own tables do not use the `vector` extension, but a PGVector Vector Store node pointed at this database creates it: if it exists, run `ALTER EXTENSION vector UPDATE;` in that database after the upgrade. If your values set `postgresHA.image`, set it to the `0.9` tag: tags `0.1` to `0.7` are refused at render.
- **Upgrading from 1.2.0 (HA mode)**: `postgresHA.postgres.username/password/database` were removed. Put those values, **unchanged**, into the database credentials secret (Prerequisites) and name it in `postgresHA.config.credentialsSecretName`. `postgresHA.backup.minio.accessKey`/`secretKey` were replaced by `postgresHA.backup.minio.credentialsSecretName` (see Backup storage setup).
- **Upgrading from 1.1.0**: `postgres.config.username/password/database` were removed. Put those values, **unchanged**, into the database credentials secret (Prerequisites) and name it in `postgres.config.credentialsSecretName`. `postgres.backup.minio.accessKey`/`secretKey` were removed the same way (see Backup storage setup).
- **Upgrading from 1.0.x**: `owner.email` and `owner.password` were removed, and the render fails naming the replacement if either is still set. Put the email and a bcrypt hash of **the password you use today** into the prerequisite dictionary secret — the owner is re-applied from it at the next start, so a different password there silently becomes the new login.
- **Access changes take up to a few minutes to propagate** — after toggling `publicAccess` or `internalAccess`, re-test over 30 s to 5 minutes before concluding the knob is broken.
- **Synchronous webhook responses must finish within 30 seconds** (the platform edge times out longer ones) — for long-running workflows, set the Webhook node to respond immediately or use a Respond to Webhook node early; the workflow itself keeps running either way.
- **Uninstall deletes the database and n8n volumesets** — all workflows, credentials, and execution data. Enable backups if the data matters.
- **n8n is fair-code under the Sustainable Use License** — free to self-host, but not OSI open source.
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.

## Links

- [n8n documentation](https://docs.n8n.io/)
- [Environment variables reference](https://docs.n8n.io/deploy/host-n8n/configure-n8n/basic-configuration/use-environment-variables/deployment.md)
- [User management](https://docs.n8n.io/deploy/host-n8n/configure-n8n/user-management.md)
- [Webhook endpoints](https://docs.n8n.io/deploy/host-n8n/configure-n8n/basic-configuration/use-environment-variables/endpoints.md)
- [Sustainable Use License](https://docs.n8n.io/choose-n8n/faircode-license/)
