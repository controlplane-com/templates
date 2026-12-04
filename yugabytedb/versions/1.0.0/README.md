# YugabyteDB

YugabyteDB is a distributed SQL database that serves a PostgreSQL-compatible API (YSQL) and a
Cassandra-compatible API (YCQL) from one cluster, replicating every tablet with Raft. This template
deploys a YugabyteDB cluster into the locations of the GVC you install into, with password
authentication on both APIs and optional scheduled `ysql_dumpall` backups to S3 or GCS.

## Architecture

- **yb-master workload** (stateful): `replicationFactor` servers holding the cluster metadata, spread over your locations in order.
- **yb-tserver workload** (stateful): the data nodes, `tserverReplicas` per location. YSQL listens on 5433 and YCQL on 9042.
- **Two volume sets**: one `xfs` volume per master and per tserver, with daily snapshots kept for 7 days.
- **Identity and two policies**: `reveal` on the credentials secret; `view` on the install GVC, so each server can confirm at boot that it has every listed location.
- **Backup cron workload** *(optional)*: a gzipped `ysql_dumpall` streamed to S3 or GCS from exactly one location.

Every server is placed as cloud `cpln`, region and zone = its location; the first tserver sets the placement
so each location holds at least one copy of every tablet.

## Prerequisites

**1. A GVC containing every location in `locations`.** It may have more; those run nothing. A server with
no data yet refuses to start when a listed location is missing (`[yugabytedb] FATAL: locations in 'locations' are not in GVC ...` in `cpln logs`).

**2. A dictionary secret with the credentials**, created before you install:

```bash
cpln secret create-dictionary --name my-yugabytedb-credentials \
  --entry superuserPassword="$(openssl rand -hex 24)" \
  --entry username=app \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=appdb
```

`superuserPassword` replaces the default password of the YSQL `yugabyte` and YCQL `cassandra` superusers;
`username`, `password` and `database` create the application role and the YSQL database it owns. The
built-in defaults never answer another workload: a tserver turns ready only once YCQL refuses
`cassandra`/`cassandra`, and remote YSQL logins as `yugabyte` are refused until the secret's password is
set. If the secret is missing, the tservers wait with nothing in `cpln logs`;
`cpln workload get-deployments RELEASE-yugabytedb-tserver -o yaml` names it under `status.versions[].message`.

**3. For backups only**, a bucket and a Control Plane cloud account; see [Storage setup](#storage-setup).

## Configuration

### Locations

```yaml
locations:
  - name: aws-us-east-1
    tserverReplicas: 3
replicationFactor: 3
multiZone: false
```

- `replicationFactor` (1, 3, 5 or 7) is the number of copies of every tablet and of masters: at least the number of locations, at most the total tservers. 1 is for testing only.
- One location with RF 3 tolerates the loss of one server; three locations with RF 3 hold a copy of every tablet in each location, so YSQL and YCQL keep serving reads and writes when one location goes down, and it catches up when it returns.
- `multiZone: true` spreads servers across zones; see Important Notes before you turn it on.

### Credentials, APIs and resources

```yaml
credentialsSecretName: my-yugabytedb-credentials
ycql:
  enabled: true
image: yugabytedb/yugabyte:2025.2.9.1-b3
resources:
  master:
    cpu: 1
    memory: 2Gi
  tserver:
    cpu: 2
    memory: 4Gi
```

Per server. Write memory in `Mi` or `Gi` (tservers need at least `2Gi`); 85% of it becomes YugabyteDB's hard memory limit.

### Storage

```yaml
volumeset:
  master:
    capacity: 10 # GiB (minimum 10)
    snapshots: { schedule: "0 3 * * *", retentionDuration: 7d } # at most hourly; "" turns them off
  tserver:
    capacity: 20 # GiB (minimum 10)
    snapshots: { schedule: "0 3 * * *", retentionDuration: 7d }
    autoscaling:
      enabled: false
      maxCapacity: 200        # GiB
      minFreePercentage: 20   # YugabyteDB needs ~20% headroom for compactions
      scalingFactor: 1.2
```

### Internal Access

```yaml
internal_access:
  type: same-gvc # options: same-gvc, same-org, workload-list
  workloads:     # only used when type is workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
external_access: # outbound from the servers, e.g. postgres_fdw targets; [] blocks all
  tserver_outboundAllowCIDR: []
  master_outboundAllowCIDR: []
```

`internal_access` controls who reaches the tservers (every port, including the 9000 web UI). This
release's own workloads are always allowed; the masters accept this release's servers only.

### Storage setup

Backups run `ysql_dumpall` (every YSQL database and role) and upload `yugabytedb-<UTC timestamp>.sql.gz`
under `backup.<provider>.prefix`. YCQL data is **not** included.

```yaml
backup:
  enabled: true
  schedule: "0 2 * * *"
  location: aws-us-east-1   # one of `locations`, near your bucket
  provider: aws             # or gcp
```

**AWS S3**

1. Create the bucket and set `backup.aws.bucket` and `backup.aws.region`.
2. [Create an AWS cloud account](https://docs.controlplane.com/guides/create-cloud-account) and set `backup.aws.cloudAccountName`.
3. Create this IAM policy in AWS and set `backup.aws.policyName` to its name:

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket", "s3:GetBucketLocation",
               "s3:AbortMultipartUpload", "s3:ListBucketMultipartUploads", "s3:ListMultipartUploadParts"],
    "Resource": ["arn:aws:s3:::YOUR_BUCKET_NAME", "arn:aws:s3:::YOUR_BUCKET_NAME/*"]
  }]
}
```

**Google Cloud Storage**

1. Create the bucket and set `backup.gcp.bucket`.
2. [Create a GCP cloud account](https://docs.controlplane.com/guides/create-cloud-account) and set `backup.gcp.cloudAccountName`.
3. Add the `Storage Admin` role to the cloud account's service account. The chart grants the backup job `roles/storage.objectAdmin` on this bucket only.

### Restoring a backup

Restore into a **fresh release** with the same credentials secret: download the file, tunnel to a tserver, replay it:

```bash
cpln port-forward RELEASE-yugabytedb-tserver 5433:5433 --gvc GVC_NAME
gunzip -c yugabytedb-<timestamp>.sql.gz | \
  PGPASSWORD=<superuserPassword> ysqlsh -h 127.0.0.1 -p 5433 -U yugabyte -d yugabyte -f -
```

Use `ysqlsh` from the server image or a `psql` 17.6, 16.10, 15.14 or later: the dump opens with
`\restrict`, which older clients reject. `already exists` errors for the release's own role and database
are expected. The dump carries the source cluster's role passwords; run
`cpln workload force-redeployment RELEASE-yugabytedb-tserver --gvc GVC_NAME` afterwards to re-apply the secret's.

## Connecting

| What | Address |
|---|---|
| YSQL (PostgreSQL drivers) | `RELEASE-yugabytedb-tserver.GVC_NAME.cpln.local:5433` |
| YCQL (Cassandra drivers) | `RELEASE-yugabytedb-tserver.GVC_NAME.cpln.local:9042` |
| Master UI | `cpln port-forward RELEASE-yugabytedb-master 7000:7000 --gvc GVC_NAME`, then `http://localhost:7000` |

```bash
psql "postgresql://app:<password>@RELEASE-yugabytedb-tserver.GVC_NAME.cpln.local:5433/appdb"
```

YCQL logs in as `cassandra` with `superuserPassword`.

## Important Notes

- **The set of locations and `replicationFactor` are fixed after install.** You can change `tserverReplicas` per location.
- **Drain tservers before lowering `tserverReplicas`.** The highest-numbered replicas in that location go, and at least `replicationFactor` tservers must remain. Blacklist each, wait for `Percent complete = 100`, then apply:

```bash
cpln workload exec RELEASE-yugabytedb-tserver --gvc GVC_NAME -- bash -c \
  '/home/yugabyte/bin/yb-admin --master_addresses "$YBTPL_MASTER_ADDRESSES" change_blacklist ADD replica-N.RELEASE-yugabytedb-tserver.LOCATION.GVC_NAME.cpln.local:9100
   /home/yugabyte/bin/yb-admin --master_addresses "$YBTPL_MASTER_ADDRESSES" get_load_move_completion'
```

  Afterwards run it again with `change_blacklist REMOVE` per host, or a tserver re-added under that name never gets tablets.

- **`multiZone`: never turn it off once on.** The volumes are spread across zones and a server whose volume is in another zone cannot be scheduled; keep it in your values on every upgrade (turning it on later is safe). If it was turned off, upgrade with it on and force a redeployment of both workloads. Confirm every location supports it first: in `aws-us-west-2` a stateful workload with block volumes and `multiZone` on has wedged with no error.
- **Rotating passwords:** change the `cassandra` password first with `ycqlsh` (`ALTER ROLE cassandra WITH PASSWORD = '...';`, logged in with the old one), then update the secret and force a redeployment of the tserver workload; the first tserver applies the YSQL passwords at start. YCQL has no trusted local login: if the secret changes first, each tserver waits 2 minutes before turning ready and logs a YCQL `WARNING`.
- **The master (7000) and tserver (9000) web UIs have no authentication.** The master UI is reachable only from this release's workloads and through `cpln port-forward`; the tserver UI is reachable by every workload `internal_access` allows, like YSQL.
- **Extensions:** `pgcrypto`, `uuid-ossp`, `hstore`, `pg_stat_statements` and `vector` (pgvector) work. PostGIS and TimescaleDB do not.
- **Backups are logical and YSQL-only.** Volume snapshots also run daily; there is no point-in-time recovery.

## Links

- [YugabyteDB documentation](https://docs.yugabyte.com/)
- [YSQL compatibility with PostgreSQL](https://docs.yugabyte.com/stable/develop/postgresql-compatibility/)
- [YCQL API reference](https://docs.yugabyte.com/stable/api/ycql/)
- [yb-admin reference](https://docs.yugabyte.com/stable/admin/yb-admin/)
- [Docker image](https://hub.docker.com/r/yugabytedb/yugabyte)
