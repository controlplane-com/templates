# Grafana Multi Location

Grafana OSS spread across locations — a UI/API tier in every location behind one georouted HTTPS
endpoint, one stretched PostgreSQL cluster holding all app state, and a choice of two alerting shapes:
a single dedicated evaluator (default) or Redis-coordinated evaluation on every instance. Losing a
region loses that region's instances; the endpoint keeps serving from the rest. For a single-location
Grafana, use the `grafana` template instead.

## Architecture

- **No GVC** — this chart deploys into the GVC you install it into. Every location in
  `global.locations` must already exist there; both Grafana tiers check that at boot and log a
  warning naming any mismatch.
- **Grafana UI workload** (`{release}-grafana`, standard) — `replicas` instances per location, HTTP :3000, public by default. Alert execution is off here by default, and on in every instance when alerting HA is enabled.
- **Alert evaluator workload** (`{release}-grafana-alerting`, standard) — the same image, **exactly one replica**, in `alerting.location` only, never public. This is the only instance that evaluates rules. Optional: not created when `alerting.highAvailability.enabled` is true, or when `alerting.enabled` is false.
- **Identity and policies** — one identity shared by every Grafana workload, with `reveal` on exactly the secrets they mount (identical in both alerting modes), plus a second policy granting `view` on the one install GVC so the boot check can read its location list.
- **Datasource secret** (`{release}-grafana-datasources`) — the provisioning file, mounted by every Grafana workload. Optional (`datasources.definitions`).
- **App database** (`postgres-multi-location` subchart) — one Patroni cluster stretched across the same locations, with its own HAProxy tier per location and an etcd consensus store. Grafana connects only through the HAProxy tier; the PostgreSQL members admit only the database's own workloads, etcd only the members, and the Patroni REST API refuses changes without credentials.
- **Alerting coordination** (`redis-multi-location` subchart) — one Redis and one Sentinel per location, coordinating exactly-once notification delivery. Optional: **only** when `alerting.highAvailability.enabled` is true.

Grafana is stateless here: users, dashboards, datasources, alert rules, alert state and sessions all
live in the shared database. There is no volume, no session affinity and nothing to hand over.

## Prerequisites

1. **An existing GVC with at least 2 locations** (3 for automatic database failover, and 3 is the
   minimum for alerting HA). This chart does **not** create one, and every entry in
   `global.locations` must already be one of that GVC's locations. The platform does not validate
   that: a location the GVC lacks is stored verbatim and nothing runs there, with no failed
   deployment to see. Both Grafana tiers log a warning at boot naming the mismatch.

2. **Three secrets, all created BEFORE installing.** Missing any of them wedges the deployment
   waiting on a secret reference that never resolves, which looks like a broken install.

   ```bash
   # First-boot admin password (opaque, encoding plain)
   printf '%s' "$(openssl rand -hex 24)" \
     | cpln secret create-opaque --name my-grafana-admin-password --encoding plain -f -

   # Datasource encryption key (opaque, encoding plain) — PERMANENT, never rotate it
   printf '%s' "$(openssl rand -hex 32)" \
     | cpln secret create-opaque --name my-grafana-secret-key --encoding plain -f -

   # App database credentials (dictionary) — exactly these three keys
   cpln secret create-dictionary --name my-grafana-db-credentials \
     --entry username=grafana \
     --entry password="$(openssl rand -hex 24)" \
     --entry database=grafana
   ```

   Read any of them back with `cpln secret reveal SECRET_NAME -o yaml` (without `-o yaml` the output is a table containing no secret data). Use plain identifiers for `username` and
   `database` — they are used unquoted when the database is created.

3. **Optional secrets**, if you use those features: a `dictionary` secret per entry in
   `datasources.credentialSecrets`, and an opaque secret for `smtp.passwordSecretName`.
   Alerting HA needs none by default — see [Authenticating the Redis tier](#authenticating-the-redis-tier).

4. **For database backups only** — a bucket and, for AWS or GCP, a Control Plane
   [cloud account](https://docs.controlplane.com/guides/create-cloud-account). Supported providers:
   **AWS S3**, **Google Cloud Storage**, and **MinIO / any S3-compatible endpoint**. See
   [Storage setup](#storage-setup).

## Upgrading to 3.2.0 (from 3.1.2)

3.2.0 moves Grafana from 13.1.3 to 13.1.13, the latest patch of the same 13.1 line, for its security fixes: CVE-2026-142621 (critical, SQL expressions), CVE-2026-130388 (an Editor moving a dashboard into a folder they administer), CVE-2026-100105 and CVE-2026-107561 (contact-point protected fields), CVE-2026-102589 (image renderer token), CVE-2026-111024 (Git Sync folder permissions), and a Go 1.26.12 and Alpine 3.24.4 rebuild. The database subchart, your values and secrets are unchanged; `helm upgrade` in place with the same values file.

- Both Grafana tiers roll to the new image in every location; the database's spec does not change. Grafana applies any new schema migrations to the shared database when the first new instance starts, and they cannot be undone by going back to 3.1.2.
- As with every upgrade of this chart, stop alert-rule and dashboard edits before you start and keep them stopped until every location serves the new version (see Important Notes).
- The default `redisML.valkeyImage` moves from `valkey/valkey:8.1.9` to `8.1.13` (security fixes). It applies only with `alerting.highAvailability.enabled: true` and `redisML.engine: valkey`, and then restarts the Redis and Sentinel tiers.

## Upgrading to 3.1.2 (from 3.1.1)

3.1.2 moves the bundled high-availability database to `postgres-multi-location` 3.0.3, whose proxy runs HAProxy 3.0.33 (2.9 is end of life and carries the critical CVE-2026-55203) and whose optional PgBouncer runs 1.25.2 (CVE-2026-6665). Grafana, your values and your data are unchanged; `helm upgrade` in place. With `alerting.highAvailability.enabled: true`, the upgrade restarts the Patroni members, which interrupts writes in every location, and edits saved while it rolls can be lost, so stop alert-rule and dashboard edits before you start and keep them stopped until the cluster is healthy.

## Upgrading to 3.1.1 (from 3.1.0)

3.1.1 moves the high-availability database to `controlplanecorporation/patroni-postgres:0.8.1` (0.8 with the Brotli security update, CVE-2026-111497) and its backup image to `postgres-backup:17.2.0`. Grafana and your data are unchanged. With `alerting.highAvailability.enabled: true`, the upgrade restarts the Patroni members, which interrupts writes in every location, and edits saved while it rolls can be lost, so stop alert-rule and dashboard edits before you start and keep them stopped until the cluster is healthy. If your values pin `postgresML.image` to `0.8`, change it to `0.8.1` or remove it.

## Upgrading to 3.1.0 (from 3.0.0)

3.1.0 moves the alerting-HA Redis (only with `alerting.highAvailability.enabled`) to redis-multi-location
4.0.0. Keep the same values file and secrets; nothing changes on upgrade. redis-multi-location 4.0.0 refuses
public access without a password; this template never turns it on, so only a values file that sets
`redisML.redis.publicAccess` or `redisML.sentinel.publicAccess` itself without that tier's
`passwordSecretName` is refused at render.

## Upgrading to 3.0.0 (from 2.x)

3.0.0 moves the bundled app database to postgres-multi-location 3.0.0 (from 2.2.0), which locks down the
database's internals. `helm upgrade` in place with the same values file and secrets; there is nothing to
add. Grafana itself is unaffected: it reaches the database only through the proxy, as before.

- **Only the database's own workloads can reach the PostgreSQL members directly** (port 5432 and the
  Patroni REST API on 8008), and **only the members can reach etcd**. A client of yours that connected
  to a member by its `replica-{i}.{release}-postgres…` address, or to etcd, stops working: point it at
  `{release}-postgres-proxy.{gvc}.cpln.local:5432`. `postgresML.internalAccess` now governs the proxy only.
- **The Patroni REST API needs credentials for anything that changes the cluster** (switchover,
  failover, restart, reinitialize, `PATCH /config`): user `patroni`, password = the `password` key of the
  secret named by `postgresML.postgres.credentialsSecretName`. Reads stay open. The commands are in the
  `postgres-multi-location` template's "Operating the cluster" section.
- **The database password is removed from the Patroni configuration in etcd**; the members delete it
  on their first start after the upgrade.
- `postgresML.proxy.enabled: false` is refused at render: it removes the only endpoint Grafana uses.
- The upgrade restarts every database member together, like every upgrade of this chart, and edits saved
  while it rolls can be lost: stop alert-rule and dashboard edits before you start and keep them stopped
  until the cluster is healthy (see Important Notes).

## Upgrading to 2.1.0 (from 2.0.0)

2.1.0 moves the bundled app database to postgres-multi-location 2.1.0 and the alerting-HA Redis to redis-multi-location 3.1.0. Keep the same values file and secrets.

- **The database image moves to `controlplanecorporation/patroni-postgres:0.8`** (CVE-2026-103484). The upgrade restarts the Patroni members, which interrupts writes in every location and can lose the last writes acknowledged before it, so stop alert-rule and dashboard edits first. If your values pin `postgresML.image` to 0.7 or earlier, the chart refuses to render: set it to `0.8` or remove it.
- **Daily volume snapshots turn on** for the database volumes, and the Redis and Sentinel volumes when alerting HA is on: daily at 03:00 UTC, kept 7 days (`postgresML.volumeset.snapshots.*`, `redisML.redis.volumeset.snapshots.*`, `redisML.sentinel.volumeset.snapshots.*`). Set a schedule to `""` to keep them off; a schedule more frequent than hourly is refused at render.
- With `postgresML.backup` or the Redis backup on AWS, the backup identity no longer carries the `cpln-connector` policy, only your bucket-scoped one. Nothing else is needed.

## Migrating from 1.x

**1.x created its own GVC; 2.0.0 and later deploy into the GVC you install into. Never run a plain
`helm upgrade` from 1.x.** It drops `kind: gvc` from the release manifest, and Helm deletes what a chart
no longer declares — the GVC and **every workload, volume set and identity inside it**, the database
volumes included, while printing `upgraded successfully`.

The chart refuses to render if your values still carry the 1.x `global.gvc` key. That guard cannot fire
on an upgrade run with *no* values at all, so the procedure below is the safety. The error usually names
**`etcd-multi-location`** or **`postgres-multi-location`**, not this chart: every chart in the stack
carries the same guard, and the deepest subchart renders first. The remedy is identical.

Migrate to a **new release** instead:

1. Back up the 1.x database — `postgresML.backup.mode: logical`, or a manual `pg_dumpall` through the
   old release's `{release}-postgres-proxy` endpoint.
2. In your values, rename `global.gvc.locations` to `global.locations` and delete `global.gvc.name`.
   Every location you list must already exist in the GVC you are installing into.
3. Install as a **new release** into an **existing** GVC — not the GVC the 1.x release created,
   which goes away when you uninstall that release.
4. Restore the dump into the new cluster — `postgres-multi-location`'s **Restoring a backup** section
   has the exact command, run from a client workload in the same GVC. Dashboards, users, datasources,
   alert rules and alert state all live in that database. Reuse the **same**
   `admin.secretKeySecretName` secret: it decrypts the datasource credentials stored in the dump.
5. Point your users at the new release's canonical endpoint and `cpln helm uninstall` the old release,
   which takes the GVC it created with it.

| 1.x | 2.0.0 and later |
|---|---|
| `global.gvc.name` | removed — the GVC comes from where you install |
| `global.gvc.locations` | `global.locations` |

## Upgrading in place from 1.1.1

These steps keep the GVC the 1.x release created, so the release keeps its database, etcd store and Redis tier. They cover a 1.1.1 release; upgrade an older 1.x to 1.1.1 first.

```bash
cpln helm get values RELEASE_NAME -o yaml > values-old.yaml
curl -fsSLO https://raw.githubusercontent.com/controlplane-com/templates/main/scripts/keep-gvc.py
python3 keep-gvc.py RELEASE_NAME            # shows what it will change
python3 keep-gvc.py RELEASE_NAME --apply
# write values-new.yaml from values-old.yaml (see below)
cpln helm upgrade RELEASE_NAME oci://ghcr.io/controlplane-com/templates/grafana-multi-location --version 2.0.0 --gvc OLD_GVC_NAME -f values-new.yaml
```

- `OLD_GVC_NAME` is the GVC the 1.x release created (its `global.gvc.name`), not the GVC you ran the original install against.
- The upgrade output must include `Skipped deletion of /org/ORG_NAME/gvc/OLD_GVC_NAME`. If it does not, stop: the GVC was not protected.

`values-new.yaml` is `values-old.yaml` with one change:

```yaml
global:
  # gvc: delete the whole block (name and locations)
  locations:                   # the old global.gvc.locations: same entries, same order, same replicas
    - name: aws-us-east-1
      replicas: 1
```

- If `values-old.yaml` has no `global.gvc` key, the release ran on 1.1.1's defaults: `OLD_GVC_NAME` is `grafana-multi-location-gvc`, and `global.locations` is `aws-us-east-1`, `aws-eu-central-1`, `aws-us-west-2` in that order, 1 replica each.
- Leave `redisML.engine` unset (`redis`): the Redis data cannot move to `valkey` in place.

Every tier restarts, so Grafana is unavailable for a few minutes. Afterwards the GVC belongs to you, not the release: `cpln helm uninstall` leaves it in place, and you delete it with `cpln gvc delete OLD_GVC_NAME`. Details: [scripts/README.md](https://github.com/controlplane-com/templates/blob/main/scripts/README.md).

## How many locations do you need?

The database's consensus store commits a write only when a **majority** of its members agree, and it
runs one member per location. That decides what survives — the Grafana tier has no quorum of its own.

| Locations | Location losses survived | What a user sees when one location is lost |
|---|---|---|
| **2** | **0** | Dashboards still render, but logins, saves and alert-state writes fail — the survivor is read-only until you promote it by hand. |
| **3** | **1** | Automatic database failover; the UI keeps serving from the two surviving locations. |
| **5** | **2** | Survives losing two locations. |

With N locations you survive `floor((N-1)/2)` losses, so an even count buys nothing over the odd count
below it. **`alerting.highAvailability.enabled: true` requires at least 3 locations** and the chart
refuses to render below that: Sentinel elects a master by a majority of locations.

## Configuration

### Locations

```yaml
# Every location listed here MUST already exist in the GVC you install into.
# `replicas` sets the POSTGRES members in that location, and nothing else:
#   etcd     — always exactly 1 per location
#   Grafana  — the top-level `replicas` below, applied to every location
#   Redis    — redisML.redis.replicasPerLocation (alerting HA only)
global:
  locations:
    - name: aws-us-east-1
      replicas: 1
    - name: aws-eu-central-1
      replicas: 1
    - name: aws-us-west-2
      replicas: 1
```

The list lives under `global` so both subcharts get it automatically. Extra locations in the GVC are fine; nothing here runs in them.

### Grafana UI tier

```yaml
image: grafana/grafana:13.1.13

replicas: 1 # Grafana UI instances PER LOCATION

resources:
  maxCpu: 1000m
  maxMemory: 1Gi
  minCpu: 500m
  minMemory: 512Mi

database:
  maxOpenConn: 10 # per instance; see the README budget
```

The connection budget is enforced at render time against an 80-connection ceiling:
`(replicas × locations + 1) × maxOpenConn`, the `+ 1` being the dedicated evaluator (dropped with
alerting HA on or `alerting.enabled: false`). Exceed it and the chart refuses to install and prints the
arithmetic — raising `replicas` past that point means lowering `maxOpenConn`. With alerting HA on, rule
evaluation runs on this tier, so a large rule set may need `resources.maxCpu` raised.

### Alerting

```yaml
alerting:
  enabled: true            # false = rules can be created and viewed, nothing evaluates them
  highAvailability:
    enabled: false         # true = every UI instance evaluates; needs 3+ locations — read Alerting first
  location: aws-us-east-1  # dedicated-evaluator mode only; must be one of global.locations
  resources:               # dedicated-evaluator mode only; in HA mode the UI tier's resources apply
    maxCpu: 1000m
    maxMemory: 1Gi
    minCpu: 500m
    minMemory: 512Mi
```

### Admin bootstrap and encryption

```yaml
admin:
  user: admin # initial admin login name (not sensitive)
  applyPassword: true # set false after your first login to stop referencing the password secret
  passwordSecretName: my-grafana-admin-password # opaque secret holding the first-boot admin password
  secretKeySecretName: my-grafana-secret-key # opaque secret; encrypts datasource passwords AT REST
```

The password applies only when the admin account is **first created**; change it in the UI afterwards
and set `applyPassword: false`. The secret key is read by every instance on every boot to decrypt
datasource credentials stored in the shared database. Never delete it and never rotate it.

### Datasources as code

```yaml
datasources:
  definitions: []
  # - name: Prometheus
  #   type: prometheus
  #   access: proxy
  #   url: http://YOUR_WORKLOAD.YOUR_GVC.cpln.local:9095   # substitute BOTH the workload and the GVC
  #   isDefault: true
  credentialSecrets: []
  # - name: my-grafana-ds-credentials
  #   keys: [PG_PASSWORD]
```

`definitions` renders into a plaintext provisioning file, so put datasource passwords in a
pre-created `dictionary` secret and write `$KEY` in the definition. Every `$KEY` needs an entry in
`credentialSecrets`.

### SMTP for alert emails

```yaml
smtp:
  enabled: false
  host: smtp.example.com:587 # host:port
  user: "" # empty = unauthenticated SMTP
  passwordSecretName: "" # opaque secret (encoding: plain) with the SMTP password; create BEFORE install
  fromAddress: grafana@example.com
  fromName: Grafana
```

Whichever instance evaluates is what sends: the dedicated evaluator by default, or the coordinating UI
instance with alerting HA on. **Authenticated SMTP requires a relay offering STARTTLS or TLS.** Grafana
will not send credentials over an unencrypted connection (`failed to send email: unencrypted
connection`), and every notification is lost. Hosted relays (SES, SendGrid, Mailgun, M365, Gmail) are
fine; for a plain in-GVC relay leave `smtp.user` empty.

### Access

```yaml
publicAccess:
  enabled: true # UI on the canonical *.cpln.app HTTPS endpoint

internalAccess:
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads: [] # workload-list only; this release's own workloads are added automatically
  # workloads:
  #   - //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

`publicAccess` applies to the UI tier only; the dedicated alert evaluator is never public and honours
`internalAccess`. The subcharts keep their **own** firewall lists: `postgresML.internalAccess` governs
the database proxy, and `redisML.firewall.internalAllowType` the Redis tier. Switching either to
`workload-list` without listing the Grafana workloads would cut Grafana off, so the chart refuses to
render in that state and prints the exact links to add.

### App database (subchart)

```yaml
postgresML:
  etcd:
    tuning: # keep compaction on: without it etcd grows until its quota and goes READ-ONLY
      autoCompactionMode: periodic # periodic (retention is a duration) or revision (a revision count)
      autoCompactionRetention: 1h # periodic needs an explicit unit (1h, 30m, 24h)
      quotaBackendBytes: 0 # backend size limit in bytes; 0 = etcd's own default of 2 GiB

  postgres:
    credentialsSecretName: my-grafana-db-credentials

  internalAccess: # who may connect to the database proxy
    type: same-gvc # options: same-gvc, same-org, workload-list
    workloads: []

  # Preferred location for the database primary. Keep it aligned with
  # alerting.location. With alerting HA on, this location also runs the
  # schema migrations.
  primaryLocation: aws-us-east-1

  resources:
    minCpu: 500m
    minMemory: 1Gi
    maxCpu: 1
    maxMemory: 2Gi

  volumeset:
    capacity: 10 # initial capacity in GiB per member (minimum is 10)

  proxy:
    minReplicas: 2 # HAProxy leader-routing tier, per location
    maxReplicas: 2

  backup: # optional database backups — see Storage setup
    enabled: false
    mode: logical # logical or wal-g
    location: aws-us-east-1 # logical mode only: the ONE location the nightly job runs in
    resources:
      cpu: 100m
      memory: 512Mi # do not lower: below this the GCP path runs out of memory with no log output
    logical:
      image: ghcr.io/controlplane-com/backup-images/postgres-backup:17.2.0
      schedule: "0 2 * * *"
    walg:
      intervalSeconds: 21600
    provider: aws # options: aws, gcp, minio
    aws:
      bucket: my-grafana-bucket
      region: us-east-1
      cloudAccountName: my-s3-cloud-account
      policyName: my-grafana-backup-policy
      prefix: grafana/backups
    gcp:
      bucket: my-grafana-bucket
      cloudAccountName: my-gcs-cloud-account
      prefix: grafana/backups
    minio:
      endpoint: http://my-minio-workload:9000
      bucket: my-grafana-bucket
      credentialsSecretName: my-grafana-minio-credentials
      prefix: grafana/backups
```

Patroni renews its lease every ~10 s and each renewal is an etcd revision, so etcd's backend grows with
time alone; compaction keeps it under the quota. Grafana has **no read/write splitting** — every query
goes to the single primary, so put `primaryLocation` where most of your users are; everyone else pays
one cross-region round trip per query. Pooling, restores and emergency quorum recovery are documented in
the `postgres-multi-location` template.

### Alerting-HA coordination (subchart)

Rendered **only** when `alerting.highAvailability.enabled` is true.

```yaml
redisML:
  engine: redis # redis | valkey — chosen at INSTALL time; data cannot move between engines
  valkeyImage: valkey/valkey:8.1.13 # used for both tiers when engine is valkey

  firewall: # Grafana is not added automatically; workload-list must name it
    internalAllowType: same-gvc # options: same-gvc, same-org, workload-list
    workloads: []

  redis:
    passwordSecretName: "" # optional; see "Authenticating the Redis tier"
    image: redis:7.4
    replicasPerLocation: 1 # Redis members per location; 1 is plenty for alert coordination
    resources:
      cpu: 200m
      memory: 256Mi
    volumeset:
      initialCapacity: 10 # GiB per member (platform minimum); coordination data is tiny
  sentinel:
    passwordSecretName: "" # optional, independent of the Redis password
    image: redis:7.4
    resources:
      cpu: 200m
      memory: 256Mi
```

`valkey` runs both tiers on the BSD-licensed Valkey image, whose compatibility symlinks keep Grafana's
Sentinel client unchanged.

#### Authenticating the Redis tier

**Off by default:** the tier is reachable only from inside the GVC you install into, which may hold
other workloads. Write access to an authless Redis is enough to **suppress your alert notifications**
(a neighbour can claim another peer already sent them), so turn authentication on unless you control
everything in the GVC. Create either or both secrets **before installing**, then name them:

```bash
printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-grafana-redis-password --encoding plain -f -
printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-grafana-sentinel-password --encoding plain -f -
```

```yaml
redisML:
  redis:
    passwordSecretName: my-grafana-redis-password
  sentinel:
    passwordSecretName: my-grafana-sentinel-password
```

The two are independent. Grafana reads the **same secrets** as the Redis tier, so the two sides cannot
drift apart — and **a name that does not resolve stops the Grafana UI too**, while `cpln helm install`
reports success. The Redis, Sentinel and Grafana UI tiers then sit at 0 replicas with no logs; the
cause is in each workload's `status.versions[].message` (`The secret <name> no longer exists. Workload
updates are paused…`). Create the missing secret, then run `cpln workload force-redeployment` on those
workloads.

## Storage setup

Only needed with `postgresML.backup.enabled: true`.

### AWS S3

1. Create the bucket. Set `postgresML.backup.aws.bucket` and `.region`.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account)
   for the AWS account holding the bucket, and set `postgresML.backup.aws.cloudAccountName`.
3. Create an IAM policy scoped to exactly that bucket (replace `YOUR_BUCKET_NAME`) and set
   `postgresML.backup.aws.policyName` to its name. The identity gets this policy
   only — no broad managed policy.

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "s3:GetObject",
                "s3:PutObject",
                "s3:DeleteObject",
                "s3:ListBucket",
                "s3:GetObjectVersion",
                "s3:DeleteObjectVersion"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

### Google Cloud Storage

1. Create the bucket. Set `postgresML.backup.gcp.bucket`.
2. Create a [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the GCP
   project and set `postgresML.backup.gcp.cloudAccountName`.
3. Grant that cloud account's service account the **Storage Admin** (`roles/storage.admin`) role on
   the project. The chart additionally binds `roles/storage.objectAdmin` on exactly the bucket.

### MinIO / S3-compatible

No cloud account is needed.

1. Create the bucket and set `postgresML.backup.minio.bucket`.
2. Set `postgresML.backup.minio.endpoint` to the S3 API address including the port — for the `minio`
   template in the same GVC that is `http://WORKLOAD_NAME:9000`. **The endpoint must be reachable
   from EVERY location in the GVC:** in `wal-g` mode every member runs `restore_command`, and members
   that cannot reach it loop on restart silently while the leader stays healthy. Run the endpoint in
   every location, or use S3/GCS.
3. Create the credentials secret and set `postgresML.backup.minio.credentialsSecretName`:

   ```bash
   cpln secret create-dictionary --name my-grafana-minio-credentials \
     --entry accessKey=MINIO_ACCESS_KEY \
     --entry secretKey=MINIO_SECRET_KEY
   ```

### Backup retention

The backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each logical backup is a complete, standalone copy. Set the window to at least your retention plus one backup interval; an age rule keeps no minimum, so if backups stop running, the last ones expire too.

In `wal-g` mode a restore needs the newest full base backup plus the WAL written after it, under the same prefix. The same rule is safe as long as the window is longer than two base-backup intervals (`postgresML.backup.walg.intervalSeconds`); check that new `basebackups_005/` entries keep appearing.

The rules below use the default prefix `grafana/backups/`; change it if you changed `postgresML.backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"grafana/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["grafana/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["grafana/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

**MinIO** (adds a rule alongside existing ones; the access key needs `s3:PutLifecycleConfiguration`, which the built-in `readwrite` policy grants):

```bash
mc ilm rule add --expire-days 30 --noncurrent-expire-days 1 --prefix "grafana/backups/" ALIAS/BUCKET_NAME
mc ilm rule ls ALIAS/BUCKET_NAME
```

The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Alerting

Grafana's memberlist alerting HA uses UDP gossip, which is not available between workloads on this
platform. Its **Redis-backed** coordination needs no peer port, and that is what
`alerting.highAvailability.enabled` turns on. Pick a mode:

| | `highAvailability.enabled: false` (default) | `highAvailability.enabled: true` |
|---|---|---|
| Who evaluates rules | the dedicated `{release}-grafana-alerting` workload — 1 replica, 1 location | **every UI instance**, in every location |
| Exactly-once delivery | only one evaluator exists | Redis-coordinated: peers order themselves and share a notification log |
| Extra tier | none | 1 Redis + 1 Sentinel **per location** |
| Losing a location | alert evaluation **stops** until you repoint `alerting.location` and upgrade | evaluation **continues** in the surviving locations |
| Minimum locations | 2 | **3** — the chart refuses to render below that |
| **Data-source query load** | **1×** | **(locations × replicas)×** |
| Silences | not guaranteed to reach the evaluator — see below | propagate through the shared peer (upstream behaviour) |

### Read this before enabling HA

- **It multiplies your data-source query load by the number of Grafana instances.** Every instance
  evaluates every rule; Redis dedupes the **notification**, never the **query**. At 3 locations × 1
  replica that is 3× the queries, permanently. If your data source is already the bottleneck, leave it off.
- **It adds +6 containers and +6 × 10 GiB volumes** at 3 locations (minus the evaluator), constant
  cross-region heartbeat traffic to the Redis master, and moves rule evaluation onto the UI tier's
  `resources`.
- **When Redis is unhealthy, alerting DUPLICATES — it never goes silent.** "Every alert twice" points at
  the `{release}-redis` / `{release}-sentinel` workloads, not at the rules.
- **Every upgrade, including a no-op, delivers some duplicate notifications** while the Redis tier is
  patched; it re-converges on its own.
- **The sending location is not pinnable.** The sender is chosen by sorted peer name, which changes on
  every rollout. Do not build routing, filtering or egress-IP allowlists on a particular location
  sending. Peer keys carry a 5-minute TTL, so after a location is lost the survivors take over sending
  once it expires; alerting continues throughout.
- **Turning HA on or off changes which workloads exist** (it deletes or creates the evaluator and the
  Redis tier). Treat it as a planned change, not a toggle during an incident.

### Dedicated-evaluator mode (the default)

Rule execution is disabled on the UI tier and enabled on one replica in `alerting.location`; no value of
`replicas` can produce a second evaluator.

- **Losing the evaluator's replica self-heals; losing that whole location does not.** Evaluation stops
  until you run `helm upgrade --set alerting.location=<surviving-location>` (which restarts only the
  evaluator), and dashboards look healthy meanwhile.
- **Restarting the evaluator re-notifies** anything currently firing.
- **Silences may not propagate between instances.** Create them against the evaluator directly, from a
  workload in `alerting.location` (other locations get a 503 — there is no local upstream there):
  `curl -u admin:PASSWORD http://{release}-grafana-alerting.{gvc}.cpln.local:3000/api/alertmanager/grafana/api/v2/silences`
  lists them; creating one is a POST with a body. Unauthenticated requests return 401.

`alerting.enabled: false` renders no evaluator: rules can be created and viewed and are never evaluated.
Combining it with `highAvailability.enabled: true` fails at render.

## Connecting

| What | Where |
|---|---|
| Grafana UI / API (public) | `status.canonicalEndpoint` of `{release}-grafana` — `cpln workload get {release}-grafana --gvc {gvc} -o yaml` |
| Grafana UI / API (internal) | `{release}-grafana.{gvc}.cpln.local:3000` |
| Alert evaluator (internal only) | `{release}-grafana-alerting.{gvc}.cpln.local:3000` — dedicated-evaluator mode only |
| App database | `{release}-postgres-proxy.{gvc}.cpln.local:5432` — always the current primary; the members and etcd admit only the database's own workloads |
| Alerting Redis (internal only) | `replica-0.{release}-redis.{location}.{gvc}.cpln.local:6379` — alerting HA only |
| Alerting Sentinel (internal only) | `replica-0.{release}-sentinel.{location}.{gvc}.cpln.local:26379`, master name `mymaster` — alerting HA only |
| Admin login | `admin.user`, and the password in the secret named by `admin.passwordSecretName` — `cpln secret reveal SECRET_NAME -o yaml` |

**Use the canonical `*.cpln.app` endpoint, not the per-location ones.** Grafana is configured with a
single absolute `root_url`; on a per-location hostname dashboards load with empty panels and no error.
The canonical endpoint is georouted and already serves from the nearest location.

## Important Notes

- **Upgrading from 2.x closes the database members and etcd to everything outside the database.** Grafana is unaffected; a client of yours that connected to a member or to etcd directly must move to the proxy. See [Upgrading to 3.0.0](#upgrading-to-300-from-2x).
- **Upgrading from 2.1.0 or earlier turns on daily snapshots of the etcd volumes**, kept 7 days. Set `postgresML.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **Never run a plain `helm upgrade` from 1.x** — it deletes the GVC the 1.x release created and everything in it. Follow [Migrating from 1.x](#migrating-from-1x) or [Upgrading in place from 1.1.1](#upgrading-in-place-from-111).
- **Create the admin password, encryption key and database credentials secrets before installing.** Without them the deployment waits on secrets that do not exist.
- **Every location in `global.locations` must already exist in the GVC.** Both Grafana tiers log `[grafana] WARNING: locations declared in global.locations are not in GVC ...` at boot — `cpln logs '{gvc="YOUR_GVC", workload="RELEASE-grafana"}' | grep '\[grafana\]'` is the check. A missing `alerting.location` is the one mismatch with no other symptom: the evaluator holds zero replicas and no rule is ever evaluated, while dashboards look healthy.
- **Never rotate or delete the encryption key.** It encrypts datasource passwords at rest in the shared database; rotating it makes every stored credential unreadable in every location, and alert rules that use them fail silently.
- **Any `helm upgrade` is a planned outage in every location.** The database members restart together (the platform does not keep the field that would roll them one at a time), so database writes fail and both Grafana tiers return errors for several minutes, and writes acknowledged while the upgrade rolls can be lost (replication is asynchronous). Stop alert-rule and dashboard edits before you start and keep them stopped until the cluster is healthy. The FIRST `helm upgrade` after an install re-applies every tier even when nothing changed; later no-op upgrades report `Unchanged`.
- **An upgrade that adds a new secret reference can pause the rollout for up to about 10 minutes while Helm reports success.** Affected locations log `The identity … is not allowed to reveal the secret …` while access propagates. It clears by itself; do not re-run the upgrade or edit policies.
- **A first install takes several minutes**, most of it the stretched database electing a primary; Grafana waits and logs what it is waiting for. Higher `replicas` lengthen it. Instances start a few seconds apart so only one runs the schema migrations; a few `Failed to lock database` lines and single restarts during a fresh install are expected and clear on their own.
- **If the database primary does not land in `postgresML.primaryLocation`** (a preference with a 90-second bound, not a guarantee), the first install's migrations run cross-region and take much longer, with more restarts. It converges on its own; check where the Patroni leader landed before judging the install.
- **A provisioned datasource that reports `upstream connect error ... connection timeout` is almost always an unsubstituted placeholder in its URL.** Check the GVC segment of `datasources.definitions[].url` first.
- **Scaling `replicas` affects the UI tier only**, in every location; watch the connection budget.
- **Grafana Live has no HA engine here**, so a live-streamed message reaches only the browsers connected to the same instance. Interval-refreshing dashboards, queries, alerting, provisioning, login and the API are unaffected.
- **Never suspend a location.** Suspending and resuming one permanently withdraws its endpoints from the other locations' service discovery while every status surface reads healthy. To remove a location, remove it from `global.locations` and from the GVC.
- **Allow a few minutes after changing an access knob** before believing it did not work.
- **With `publicAccess.enabled: false`, links in alert notifications point at the internal GVC address** (`…cpln.local:3000`) and will not open from a browser outside the GVC.

## Links

- [Grafana high availability setup](https://grafana.com/docs/grafana/latest/setup-grafana/set-up-for-high-availability/)
- [Grafana configuration reference](https://grafana.com/docs/grafana/latest/setup-grafana/configure-grafana/)
- [Alerting high availability](https://grafana.com/docs/grafana/latest/alerting/set-up/configure-high-availability/)
- [Datasource provisioning](https://grafana.com/docs/grafana/latest/administration/provisioning/)
- [Grafana alerting](https://grafana.com/docs/grafana/latest/alerting/)
