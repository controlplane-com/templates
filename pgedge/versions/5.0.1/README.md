# pgEdge Distributed PostgreSQL

This template deploys a pgEdge active-active distributed PostgreSQL cluster using Spock multi-master replication. Every node accepts reads and writes, and changes made on any node, including schema changes, replicate to all others. The cluster spans one or more locations with configurable replicas per location. It deploys into the GVC you install into and creates none of its own.

## Architecture

- **pgEdge**: Stateful workload running PostgreSQL 19 with the Spock 5 extension, every node a writer in a full replication mesh, each with its own volume. Applications connect as a regular user, never a superuser; the nodes replicate as an internal superuser, `pgedge_admin`.
- **HAProxy failover tier** (per location): gives each location's PgBouncer one stable target. It routes to the local node and, when local nodes are unhealthy, fails over to another local node, then to a remote location.
- **PgBouncer**: per-location connection pooler and the only endpoint applications connect to.
- **Volume set**: One `ext4` volume per node, snapshotted daily (03:00 UTC) and kept for 7 days by default, growing automatically as data grows.
- **Identities and policies**: one identity per workload, each able to read only the secrets it needs. The nodes and the backup job read the admin secret; PgBouncer and HAProxy read only the application secret. The nodes can also `view` the GVC you install into, to confirm at boot that it has every location you listed. Only the backup identity has cloud access.
- **Backup cron** (optional): a `pg_dump` of your database to S3 or GCS on a schedule. The same job restores a backup into every node with one command. It runs only in your first location.

**A node opens to your application only once it has caught up with the peers it can reach.** A node that is starting, joining, catching up after an outage or being rebuilt refuses application logins, and HAProxy routes around it. A node that is already serving and then falls behind keeps serving and logs `serving, but not in sync`. The connections replication uses are never refused.

## Prerequisites

**A GVC must already exist, and it must contain every location you list in `locations`.** It may have more; nothing runs in those. Check with `cpln gvc get GVC_NAME -o yaml` (`spec.staticPlacement.locationLinks`). A location the GVC does not have is not caught at install; the nodes refuse to start with:

```
[pgedge] aws_us_west_2_0: FATAL: locations declared in values are not in GVC 'my-gvc': aws-eu-central-1 (GVC has: ...)
```

Nodes that already hold data only log a warning and keep serving.

**Two `dictionary` secrets must exist BEFORE you install.** Secret names are organization-wide, so give each release its own.

```bash
# The application user: what every client and connection string uses
cpln secret create-dictionary --name my-pgedge-credentials \
  --entry username=myuser \
  --entry password='YOUR-STRONG-PASSWORD' \
  --entry database=mydb

# The internal superuser pgedge_admin: replication and backups. Applications never use it.
cpln secret create-dictionary --name my-pgedge-admin-credentials \
  --entry password='ANOTHER-STRONG-PASSWORD'
```

Set `postgres.credentialsSecretName` and `postgres.adminCredentialsSecretName` to the names you used. Only the pgEdge nodes and the backup job can read the admin secret.

`username` and `database` use letters, digits and `_` only, in any order, at most 63 characters. `postgres`, `pgbouncer`, `pgedge_admin`, `template0` and `template1` are reserved, and so are the `pg_hba.conf` keywords `all`, `sameuser`, `samerole`, `samegroup` and `replication`. Generated values (hex or letters and digits) work as they are. A name that starts with a digit or has capital letters must be double-quoted when you write it in SQL yourself (`GRANT ... TO "8c2b59ccab22fa1b"`); connection strings, `psql -U` and drivers take it as it is. The two passwords must differ and contain no line breaks. A node whose secrets break these rules does not start and names the rule in its log. `username` and `database` are fixed once the cluster is created; passwords can change (see [Rotating passwords](#rotating-passwords)).

**If a secret does not exist at install time, the deployment wedges silently:** `cpln logs` returns nothing, because the container never starts. The reason appears only in `status.versions[].message` of `cpln workload get-deployments RELEASE_NAME-pgedge --gvc GVC_NAME -o yaml`. Creating the secret repairs the deployment within about 10 minutes, or force a redeployment to skip the wait.

Clients must support SCRAM-SHA-256 authentication (libpq 10+, JDBC 42.2+).

## Upgrading from 4.x

In 4.x and earlier the application user was the database superuser. 5.0.0 separates the two, and **a 4.x (or older) data directory is never upgraded in place**: a node that finds one does not start, changes nothing on the volume, and logs

```
[pgedge] ...: REFUSING TO START: this data directory was created by pgedge 4.x or earlier, where the application user is the database superuser.
```

The other nodes keep serving on the old version. Roll back with `cpln helm rollback RELEASE_NAME`, then move with a backup and a restore into a **new release**:

1. On the old release, enable backups (see that version's README) and stop application writes. Every node must show every subscription `replicating` in `SELECT subscription_name, status FROM spock.sub_show_status();`, so the node you dump holds every write.
2. Take a backup: `cpln workload cron start OLD_RELEASE-pgedge-backup --gvc GVC_NAME --location FIRST_LOCATION`
3. Create the admin secret (see [Prerequisites](#prerequisites)) and install 5.0.0 as a new release, with backups enabled against the same bucket and the same application credentials secret. A values file from 2.x or earlier needs the changes the chart names when it refuses to render it.
4. Restore the old release's backup (see [Restoring Backup](#restoring-backup)):
   ```bash
   cpln workload cron start NEW_RELEASE-pgedge-backup --gvc GVC_NAME --location FIRST_LOCATION \
     --env PGEDGE_ACTION=restore --env RESTORE_FILE=OLD_PREFIX/pgedge-OLD_RELEASE-YYYY-MM-DDTHH-MM-SSZ.dump
   ```
5. Point applications at `NEW_RELEASE-pgbouncer.GVC_NAME.cpln.local:5432`, then uninstall the old release.

The restore reads backups made by pgedge 3.0.0 or later; a 1.x or 2.x release first upgrades to 4.0.0 by that version's README.

**What does not carry over:** Spock state (node names, subscriptions and slots; replication sets are rebuilt from each table's primary key), the commit timestamps last-update-wins uses (every row carries the restore time), `spock.exception_log`, roles other than the application user, ownership and `GRANT`s, other databases, large objects, and `ALTER SYSTEM` settings.

### Moving to another PostgreSQL major

A release stays on the PostgreSQL major its data was created with. Moving to another major is the same backup and restore into a new release, never an `image` change. An upgrade that sets `image` to another major changes nothing on the volumes: the first node it replaces does not start, and logs

```
[pgedge] ...: REFUSING TO START: the data directory was created by PostgreSQL 19, but this image (...) runs PostgreSQL 20.
```

The other nodes keep serving. Set `image` back and run the upgrade again.

## Configuration

### pgEdge Settings

```yaml
# Every location listed here MUST already exist in the GVC you install into.
locations: # For replicas: use 1 for dev/testing, 3 for production
  - name: aws-us-west-2
    replicas: 3
  - name: aws-us-east-2
    replicas: 3
  - name: aws-eu-central-1
    replicas: 3

image: ghcr.io/pgedge/pgedge-postgres:19.0-spock5.0.15-standard-2

resources:
  minCpu: 500m
  minMemory: 1Gi
  maxCpu: 2
  maxMemory: 4Gi

postgres:
  credentialsSecretName: my-pgedge-credentials             # see Prerequisites
  adminCredentialsSecretName: my-pgedge-admin-credentials  # see Prerequisites
  maxSlotWalKeepSize: 4GB  # WAL kept for a node that is down; see Node outages

multiZone: false  # Set to true to spread replicas across availability zones within each location
```

The first entry of `locations` is the only location the backup cron runs in.

**`multiZone`** spreads each location's nodes, PgBouncer and HAProxy across availability zones. Turn it on at install or any later upgrade, but **never turn it off once it has been on**: each node's volume stays in the zone it was created in, and a node whose volume is in another zone stays `initializing`. Keep `multiZone: true` in your values on every upgrade. If it was turned off, upgrade again with `multiZone: true`, then run `cpln workload force-redeployment RELEASE_NAME-pgedge --gvc GVC_NAME`.

**Volume:** set the initial capacity (minimum 10 GiB). Autoscaling is on by default, because a node keeps WAL for a peer that is down (see [Node outages](#node-outages)):

```yaml
volumeset:
  capacity: 10  # Initial capacity in GiB (minimum is 10)
  snapshots:
    schedule: "0 3 * * *"    # daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d
  autoscaling:
    enabled: true            # grows the volume as data and retained WAL grow
    maxCapacity: 100
    minFreePercentage: 10
    scalingFactor: 1.2
```

**Who can connect.** `internal_access` controls access to PgBouncer, the endpoint applications use. The pgEdge nodes and HAProxy accept only this release's own workloads.

```yaml
internal_access:
  type: same-gvc  # Options: same-gvc, same-org, workload-list
  workloads:
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME   # with workload-list: your clients only
```

### HAProxy Failover Tier

**Request flow:** `app → PgBouncer (pooler) → HAProxy (failover) → pgEdge node`. PgBouncer pools connections; HAProxy picks the node. Both run one set per location.

Each location's HAProxy sends traffic to **its own** location's `replica-0` and, if that node is unhealthy or not in sync, fails over in order to the other local nodes, then to a remote location. Every location writes to its own node (active/active).

```yaml
proxy:
  image: haproxy:3.0.28  # pinned exact; Debian variant (perl needed by the startup check)
  resources:
    cpu: 100m
    memory: 128Mi
  minReplicas: 2         # per location
  maxReplicas: 2         # per location
```

### PgBouncer Settings

PgBouncer multiplexes application connections into a smaller pool of real database connections, protecting Postgres from connection exhaustion under high concurrency.

```yaml
pgbouncer:
  image: ghcr.io/cloudnative-pg/pgbouncer:1.26.0-202610011121-trixie  # pinned immutable build
  poolMode: transaction  # options: session, transaction, statement
  defaultPoolSize: 20    # real Postgres connections per PgBouncer replica; node max_connections is 300
  maxClientConn: 1000    # client connections accepted per PgBouncer replica
  resources:
    cpu: 500m            # PgBouncer is single-threaded: add replicas rather than cores
    memory: 128Mi
  minReplicas: 2         # per location
  maxReplicas: 4         # per location
```

**Connection budget:** every PgBouncer replica in a location pools onto that location's `replica-0`, and each node accepts 300 connections. The defaults use at most 20 × 4 = 80 per location, so one node can carry three locations' pools after a failover. If you raise `defaultPoolSize` or `maxReplicas`, keep `defaultPoolSize × maxReplicas × number of locations` under ~290.

**Pool modes:**
- `transaction`: connection held only for the duration of a transaction. Best for most web and API workloads. Protocol-level prepared statements work; session-level `SET`, advisory locks and `LISTEN` do not, and temporary tables work only within a single transaction (`CREATE TEMP TABLE … ON COMMIT DROP`).
- `session`: connection held for the entire client session. Compatible with all Postgres features but provides less connection reuse. A session idle for more than 1 hour is closed by the failover tier; clients reconnect.
- `statement`: connection returned after every statement. Multi-statement transactions are rejected. Rarely used.

**Session settings in the connection string** (`transaction` mode, the default). Clients may pass these through the `options` startup parameter (`PGOPTIONS='-c statement_timeout=5s'`, libpq `options=`, JDBC `options=`), and PgBouncer applies them on every server connection the client uses: `statement_timeout`, `lock_timeout`, `idle_in_transaction_session_timeout`, `idle_session_timeout`, `work_mem`, `maintenance_work_mem`, `default_transaction_isolation`, `client_min_messages`, plus `search_path`, `application_name`, `TimeZone`, `DateStyle` and `client_encoding`. Any other setting in `options` is refused at connect (`unsupported startup parameter in options`). In `session` mode `options` is reliably applied only on a brand-new server connection; run `SET` at the start of each session instead.

In `transaction` mode, a test from a single session can make `SET`, advisory locks or `LISTEN` look as if they work; they break once several clients share the pool.

## Connecting

> **Your application must retry; build it in from the start.** Restarts, upgrades and failovers each fail a few connections or statements for a few seconds even though the database stays up. Retry a failed connection with a short backoff (about 0.5–1 s) for 10–15 s, and retry a failed statement, making retried writes idempotent. Details: [Resiliency](#resiliency).

| | |
|---|---|
| Endpoint | `RELEASE_NAME-pgbouncer.GVC_NAME.cpln.local:5432` |
| Database | the `database` entry of your credentials secret, the only database the pooler serves |
| Username / password | the `username` / `password` entries of your credentials secret |

PgBouncer does not offer TLS; use `sslmode=disable` or `prefer` (traffic stays inside the GVC). Use the fully-qualified `.GVC_NAME.cpln.local` form. Nothing in this template is exposed publicly. After a first install, the endpoint accepts connections once the nodes have formed the cluster, a few minutes later.

**From your own machine** (a migration, a quick query), forward a local port to PgBouncer and connect to it as the application user:

```bash
cpln port-forward RELEASE_NAME-pgbouncer 5432:5432 --gvc GVC_NAME --location LOCATION
psql "host=127.0.0.1 port=5432 dbname=DATABASE user=USERNAME sslmode=disable"
```

**What the application user can do:** everything inside its own database: create schemas, tables, functions and trusted extensions (`btree_gin`, `btree_gist`, `citext`, `cube`, `fuzzystrmatch`, `hstore`, `intarray`, `ltree`, `pg_trgm`, `pgcrypto`, `tablefunc`, `unaccent`, `uuid-ossp` and others), and own the `public` schema. It cannot change database or server settings, read Spock's tables, run `ALTER EXTENSION`, or connect to other databases. Other extensions (`vector`, `postgis`, `pg_stat_statements`, `pgaudit`, `snowflake`) are created by the administrator; a `CREATE EXTENSION` run once replicates to every node. `pg_cron` is not loaded (its jobs would run on every node), and large objects (`lolor`) are not supported.

**Administrative access** (Spock status, database settings, extensions that need a superuser) is as `pgedge_admin`, from inside a node:

```bash
cpln workload exec RELEASE_NAME-pgedge --gvc GVC_NAME --location LOCATION --replica RELEASE_NAME-pgedge-0 \
  --container pgedge -- env PGOPTIONS='-c search_path=pg_catalog,pgedge' \
  psql -U pgedge_admin -d DATABASE -c "SELECT subscription_name, status FROM spock.sub_show_status();"
```

Keep that search path in every superuser session in your database (the application owns `public`): name the schema of your own objects (`SELECT count(*) FROM public.orders;`) and when creating an extension (`CREATE EXTENSION vector SCHEMA public;`).

## Resiliency

Your application never has to pick another node for anything inside a location: the template handles that, and the application needs only the ordinary retry described below. The one thing it cannot handle is the loss of a whole location, because a client reaches only the PgBouncer in its own location.

| Failure | Handled by | What it needs |
|---|---|---|
| A pgEdge node | The template (HAProxy moves to another local node, or to a remote location if every local node is down) | `replicas: 3` per location in production. New connections fail for up to about 10 seconds while HAProxy switches; when the node returns, connections still open on the fallback node are closed so the location writes to one node again |
| A PgBouncer or HAProxy replica | The template | 2 replicas of each per location (the default) |
| An upgrade or restart of the nodes | The template (nodes restart one at a time within a location; HAProxy carries traffic) | At least 2 nodes per location. New connections fail for a few seconds when a location's node-0 restarts, and sessions open on a restarting node are closed (`terminating connection due to administrator command`); with 1 node per location, writes stop for about a minute |
| A whole location | The template for the database; **your application** for its clients | At least 2 locations, and **your application running in at least 2 of them** behind a public endpoint that spans them. A workload's [canonical endpoint](https://docs.controlplane.com/reference/workload/general#canonical-endpoint-global) already sends each request to the nearest healthy location |

**Retry logic your application needs.** Every row above can still fail a connection or a statement for a moment:

- **Retry failed connections** with a short backoff (about 0.5–1 s) for 10–15 s. New connections fail for a few seconds while HAProxy moves off a node or back to it, and a PgBouncer replica that dies drops the connections going through it.
- **Retry a failed statement**, and make retried writes idempotent: a statement running on a process that fails returns an error, and may already have committed.

Spock replicates asynchronously, so writes a lost location had not yet replicated reach the others when it returns (see [Node outages](#node-outages)).

## Schema Changes (DDL)

**DDL replicates automatically.** `CREATE`, `ALTER` and `DROP` run on any node, including an ORM's migrations through PgBouncer, apply on every node, and new tables join replication by themselves. Run each schema change once, through the normal endpoint. Each replicated statement reports `INFO: DDL statement replicated.`.

**`CREATE INDEX CONCURRENTLY` and `DROP INDEX CONCURRENTLY` are refused** for the application user (`pgedge: CREATE INDEX CONCURRENTLY does not replicate to the other nodes`): Spock does not replicate them, so they would change only one node. Turn off the concurrent option in migrations (Rails `algorithm: :concurrently`, Django `AddIndexConcurrently`) and use plain `CREATE INDEX`, which replicates but blocks writes to the table while it builds. For a large table, run the concurrent statement as `pgedge_admin` on every node instead (see [Connecting](#connecting)). `REINDEX CONCURRENTLY` is allowed.

**Schema changes with Spock's DDL settings switched off are refused** for the application user (`pgedge: CREATE TABLE with spock.enable_ddl_replication off would change this node only`). Leave `spock.enable_ddl_replication`, `spock.include_ddl_repset` and `spock.allow_ddl_from_functions` at their defaults.

### Primary keys

**Give every table a PRIMARY KEY.** A table without one is accepted, but only its `INSERT`s replicate: an `UPDATE` or `DELETE` applies only on the node that ran it, and the copies then differ for good.

Use `uuid` or Snowflake keys rather than `serial`, `bigserial` or identity columns. Sequences do not replicate: each node has its own. A serving node keeps its sequences above the highest id it holds, so ids continue after a failover, but two nodes inserting within a few seconds of each other (two locations, or a location during a failover) can still hand out the same id: the second insert fails with a duplicate-key error, or both commit and one of the rows is lost to the conflict:

```sql
id uuid PRIMARY KEY DEFAULT gen_random_uuid()   -- good
id serial PRIMARY KEY                           -- collides under multi-node writes
```

Snowflake ids are `bigint`s that are unique across the cluster and ordered by time: every node has its own node number. The administrator creates the extension once (`CREATE EXTENSION snowflake;`); the application then creates a sequence and uses it as the default:

```sql
CREATE SEQUENCE orders_id_seq;
CREATE TABLE orders (id bigint PRIMARY KEY DEFAULT snowflake.nextval('orders_id_seq'), ...);
```

### Unique constraints and conflicts

Each node checks constraints against its own rows. Two nodes that insert the same value into a `UNIQUE` column (other than the primary key) at about the same moment both commit, and the change that arrives second is rejected on the other node: the copies then differ, and the rejection is recorded in `spock.exception_log`. Generate such values in one place, or route the writes for a given value to one location. Concurrent updates to the same row resolve by last-update-wins (commit timestamp); each change that was overwritten is recorded in `spock.resolutions` on the node that discarded it (kept 100 days, readable as `pgedge_admin`).

### Functions in constraints, indexes and generated columns

**The application cannot use its own functions in `CHECK` constraints, domains, index expressions or predicates, partition keys, generated columns, or `ENABLE ALWAYS` / `ENABLE REPLICA` triggers.** Such a statement is refused:

```
ERROR:  pgedge: constraint orders_amount_check on public.orders calls public.valid_amount(numeric), which is not allowed there
HINT:  Enforce the rule in an ordinary BEFORE INSERT OR UPDATE trigger, or use plain built-in functions only.
```

Built-in functions and functions from extensions are allowed there, except built-ins that run SQL text (such as `query_to_xml`) or that the application user cannot call. Ordinary triggers may call any function. A node refuses to join a cluster that already holds such objects, and logs which ones until they are removed.

### Tables that do not replicate

`UNLOGGED` and temporary tables never replicate: each stays on the node that created it, and a pooled connection may reach a different node next time. Large objects (`lo_*`) do not replicate either.

## Operations

### Rotating passwords

1. Write the secret with the new `password` and its other keys unchanged, and apply it (`cpln secret edit SECRET_NAME` does the same in your editor):
   ```bash
   cat > rotate.yaml <<'EOF'
   kind: secret
   name: my-pgedge-credentials
   type: dictionary
   data:
     username: myuser
     password: NEW-STRONG-PASSWORD
     database: mydb
   EOF
   cpln apply -f rotate.yaml
   ```
2. Redeploy the nodes and PgBouncer together:
   ```bash
   cpln workload force-redeployment RELEASE_NAME-pgedge --gvc GVC_NAME
   cpln workload force-redeployment RELEASE_NAME-pgbouncer --gvc GVC_NAME
   ```
3. Switch your applications to the new application password once PgBouncer has restarted in every location (`cpln workload get-deployments RELEASE_NAME-pgbouncer --gvc GVC_NAME`).

Until PgBouncer has restarted, the old application password keeps working; while its old and new replicas overlap, logins with either password can fail for a minute or two (`SASL authentication failed`), so plan the change for a quiet period and let applications retry. A new admin password pauses replication between restarted and not-yet-restarted nodes until every node has restarted. `username` and `database` cannot change: a node whose secret names a different user or database than the cluster was created with does not start, and says so in its log.

### Scaling

Raise `replicas` or add a location and upgrade. A cluster has at most 16 nodes in all locations together. Add a location at the end of `locations` and never reorder the list: a node's Snowflake node number follows its location's place in it. The upgrade first restarts every existing node, one at a time; each new node then copies the cluster from a node in sync and serves applications once it has caught up. A new node joins only while every existing node is reachable, so while a location is down, add nodes after it returns or is removed from `locations`. Lowering `replicas` or removing a location is also an upgrade that restarts every node; each remaining node forgets the removed ones about 10 minutes after its own restart, and until then `sub_show_status()` can still list them. A removed node's volume stays in the volume set, and raising `replicas` again reuses it (that node rebuilds itself).

**Change the node count only with `helm upgrade`.** `cpln workload stop` and `start` replace the per-location replica count of the pgEdge workload with platform defaults; if they were used, run `helm upgrade` with your values again.

### Node outages

A node that is down misses changes; each peer keeps the WAL it needs, up to `postgres.maxSlotWalKeepSize` (default `4GB`). A node that returns within that limit catches up by itself and serves again once it is in sync. A node that fell further behind is [rebuilt](#rebuilding-a-node) from a peer when it returns. A single transaction that writes more than this limit can do the same to a peer that is lagging, so load large data sets in batches. `"-1"` keeps WAL without limit, at the risk of filling the peers' volumes during a long outage.

Until a starting node serves applications, it refuses their logins; its log then shows `pg_hba.conf rejects connection` lines for the application user from HAProxy's health checks, which stop once it serves.

### Rebuilding a node

A node rebuilds itself, copying the cluster from a peer that is in sync, when it can no longer catch up (an outage beyond the WAL limit), when its volume was restored from an older snapshot, or when an earlier join did not finish. While it rebuilds it serves no application traffic, and its previous data is kept in `/pgvol/pgdata.before-reseed` until the rebuild succeeds. With no peer in sync to copy from, it keeps its data and waits.

**Never restore one node's volume from a snapshot to recover data:** the node sees it is behind its peers and rebuilds from them, discarding what the snapshot held. Recover data with [Restoring Backup](#restoring-backup).

If every node needs a rebuild at once (a partition that outlasted the WAL limit on every side), the first node of `locations[0]` serves again after 5 minutes and the others rebuild from it, losing the writes only they held.

To rebuild a node by hand (only a node whose subscriptions on its peers show `replicating`; writes it holds that no peer has received are discarded):

```bash
cpln workload exec RELEASE_NAME-pgedge --gvc GVC_NAME --location LOCATION --replica RELEASE_NAME-pgedge-N \
  --container pgedge -- sh -c 'echo "requested by operator" > /pgvol/pgedge-reseed'
cpln workload replica stop RELEASE_NAME-pgedge --gvc GVC_NAME --location LOCATION --replica-name RELEASE_NAME-pgedge-N
```

The stop takes effect within about 2 minutes; run it once.

## Backing Up

Set your backup schedule in the values file and configure your AWS S3 or GCS bucket. Each run dumps **your database** (the `database` entry of your credentials secret) from the first node that is in sync, moving on to the next if a dump fails, and writes it as `PREFIX/pgedge-RELEASE_NAME-YYYY-MM-DDTHH-MM-SSZ.dump`. Each backup has a `.sha256` file beside it, which a restore checks. A run that fails part-way leaves no backup behind. Roles and large objects are not included. The job runs only in your first location, so backups pause while that whole location is down.

```yaml
backup:
  enabled: false
  image: ghcr.io/controlplane-com/backup-images/postgres-backup:19.1.0
  schedule: "0 2 * * *"   # daily at 2am UTC; runs in locations[0] only; keep the quotes
  activeDeadlineSeconds: 21600  # a backup or restore still running after 6 h is stopped

  resources:
    cpu: 500m
    memory: 512Mi

  provider: aws  # Options: aws or gcp

  aws:
    bucket: my-backup-bucket
    region: us-east-1
    cloudAccountName: my-backup-cloudaccount
    policyName: my-backup-policy
    prefix: pgedge/backups  # folder where backups will be stored

  gcp:
    bucket: my-backup-bucket
    cloudAccountName: my-backup-cloudaccount
    prefix: pgedge/backups  # folder where backups will be stored
```

To take a backup now, start the job in your first location (`locations[0]`):

```bash
cpln workload cron start RELEASE_NAME-pgedge-backup --gvc GVC_NAME --location FIRST_LOCATION
```

**Anyone who can write to the backup bucket can change what a restore loads.** Give write access to the backup job only.

### AWS S3

For the cron job to have access to a S3 bucket, complete these steps in your AWS account before installing:

1. Create your bucket. Set `bucket` to its name and `region` to its region.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `cloudAccountName`.

3. Create a new AWS IAM policy with the following JSON (replace `YOUR_BUCKET_NAME`)

```JSON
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
                "s3:DeleteObjectVersion",
                "s3:GetBucketLocation",
                "s3:AbortMultipartUpload",
                "s3:ListBucketMultipartUploads",
                "s3:ListMultipartUploadParts"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

4. Set `policyName` to the policy created in step 3.

### GCS

For the cron job to have access to a GCS bucket, complete these steps in your GCP account before installing:

1. Create your bucket. Set `bucket` to its name.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `cloudAccountName`.

**Important**: Grant the cloud account's GCP service account the `Storage Admin` role. Control Plane uses it to give the backup job `roles/storage.objectAdmin` on this one bucket.

### Backup retention

The backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

The rules below use the default prefix `pgedge/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"pgedge/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["pgedge/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["pgedge/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

### Restoring Backup

The backup job also restores. It creates the schema on **every** node, loads the data **once** so Spock replicates it, sets sequences, waits until every node holds the same row counts, and refreshes materialized views. It refuses to run unless every node is reachable and your database is **empty on every node**, so it can never merge into or overwrite data. Keep applications from writing while it runs.

```bash
# Restore this release's newest backup
cpln workload cron start RELEASE_NAME-pgedge-backup --gvc GVC_NAME --location FIRST_LOCATION \
  --env PGEDGE_ACTION=restore

# Or a specific one: a file name under the prefix, or a full path inside the bucket
cpln workload cron start RELEASE_NAME-pgedge-backup --gvc GVC_NAME --location FIRST_LOCATION \
  --env PGEDGE_ACTION=restore --env RESTORE_FILE=pgedge-RELEASE_NAME-2026-10-02T23-07-23Z.dump
```

Follow it with `cpln workload cron get RELEASE_NAME-pgedge-backup --gvc GVC_NAME` (status `successful` or `failed`) and read the log for the reason:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-pgedge-backup", container="backup-pgedge"} |= "pgedge-backup"' --since 1h --limit 200
```

- **Restoring over an existing database:** drop your schemas through the normal endpoint first (`DROP SCHEMA myschema CASCADE;`, and for `public`, `DROP SCHEMA public CASCADE; CREATE SCHEMA public;`). The drops replicate to every node.
- **Retrying a restore that failed part-way:** the nodes may each hold a different part of it, so empty the database on every node separately, with replication of the drops turned off:
  ```bash
  cpln workload exec RELEASE_NAME-pgedge --gvc GVC_NAME --location LOCATION --replica RELEASE_NAME-pgedge-N --container pgedge -- \
    env PGOPTIONS='-c search_path=pg_catalog,pgedge -c spock.enable_ddl_replication=off' \
    psql -U pgedge_admin -d DATABASE -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public AUTHORIZATION USERNAME;'
  ```
  Add your other schemas to the `DROP SCHEMA` list, run it for every node in every location, then start the restore again.
- Everything except the extensions is restored as the application user, so a restore runs no code with more rights than the application has. Its triggers are switched off for the load and restored afterwards.
- Everything restored belongs to the application user; other roles, ownership and `GRANT`s are not restored.
- The archive is downloaded to the job's local disk first. For a large database, raise `backup.activeDeadlineSeconds`.

## Important Notes

- **Your application must retry failed connections and statements**: otherwise every upgrade and node restart shows up as errors. See [Resiliency](#resiliency)
- **Applications connect as a regular user, not a superuser.** Administrative work is done as `pgedge_admin` from inside a node; see [Connecting](#connecting)
- **Moving from 4.x or earlier, or to another PostgreSQL major, is a backup and a restore into a new release**; the data directory is never upgraded in place. See [Upgrading from 4.x](#upgrading-from-4x)
- **Give every table a primary key**: without one, `UPDATE` and `DELETE` do not replicate. Prefer `uuid` or Snowflake keys. See [Primary keys](#primary-keys)
- **Schema changes that would not replicate are refused**: `CREATE INDEX CONCURRENTLY` (use plain `CREATE INDEX`) and any DDL with Spock's DDL settings switched off. See [Schema Changes](#schema-changes-ddl)
- **The application's own functions are refused in constraints, index expressions, generated columns and always-on triggers**; use ordinary triggers. See [Functions in constraints, indexes and generated columns](#functions-in-constraints-indexes-and-generated-columns)
- **Conflict resolution is last-update-wins**, and unique constraints other than the primary key are checked per node. See [Unique constraints and conflicts](#unique-constraints-and-conflicts)
- **Never restore a single node's volume snapshot**; rebuild the node or restore a backup. See [Rebuilding a node](#rebuilding-a-node)
- **After a password change, redeploy the nodes and PgBouncer together**, then switch applications. See [Rotating passwords](#rotating-passwords)
- **The GVC must contain every location you list** (it may contain more)
- **Use at least 3 replicas per location** in production, and at least 2 for upgrades without a write interruption: with one node per location, writes stop for about a minute while it restarts
- **Surviving a location loss needs your application in at least 2 locations**: clients reach only their own location's PgBouncer. See [Resiliency](#resiliency)
- **Never turn `multiZone` off once it has been on.** See [pgEdge Settings](#pgedge-settings)
- **Release names must be unique per organization** (secrets are org-wide)

## Links

- [pgEdge Documentation](https://docs.pgedge.com/)
- [Spock Documentation](https://docs.pgedge.com/spock-v5/)
- [PgBouncer Configuration](https://www.pgbouncer.org/config.html)
- [PostgreSQL Documentation](https://www.postgresql.org/docs/)
