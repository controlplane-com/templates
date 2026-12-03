# YugabyteDB

YugabyteDB is a distributed SQL database that serves a PostgreSQL-compatible API (YSQL) and a
Cassandra-compatible API (YCQL) from one cluster, replicating every tablet with Raft. This template
deploys a YugabyteDB cluster into the locations of the GVC you install into, with password
authentication on both APIs and optional scheduled `ysql_dumpall` backups to S3 or GCS.

## Architecture

- **yb-master workload** (stateful): `replicationFactor` servers holding the cluster metadata, spread over your locations in order.
- **yb-tserver workload** (stateful): the data nodes, `tserverReplicas` per location. YSQL listens on 5433 and YCQL on 9042.
- **Two volume sets**: one `xfs` volume per master and per tserver, with daily snapshots kept for 7 days.
- **Identity and two policies**: `reveal` on the credentials secret, and `view` on the one GVC you install into, so each server can confirm at boot that the GVC has every location you listed.
- **Backup cron workload** *(optional)*: a gzipped `ysql_dumpall` streamed to S3 or GCS from exactly one location.

Every server is placed as cloud `cpln`, region and zone = its location, and the first tserver sets the
cluster's placement so each location holds at least one copy of every tablet. GVC locations you do not
list run nothing.

## Prerequisites

**1. A GVC containing every location in `locations`.** It may have more; those run nothing. A server with
no data yet refuses to start when a listed location is missing, with a named error in `cpln logs`:

```
[yugabytedb] FATAL: locations in 'locations' are not in GVC 'my-gvc': aws-us-west-2 (the GVC has: aws-us-east-1).
```

**2. A dictionary secret with the credentials**, created before you install. If it is missing, the
tservers wait and `cpln logs` shows nothing.

```bash
cpln secret create-dictionary --name my-yugabytedb-credentials \
  --entry superuserPassword="$(openssl rand -hex 24)" \
  --entry username=app \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=appdb
```

`superuserPassword` replaces the default password of the YSQL `yugabyte` and YCQL `cassandra` superusers;
`username`, `password` and `database` create the application role and the YSQL database it owns.

**3. For backups only**, a bucket and a Control Plane cloud account. See [Storage setup](#storage-setup).

## Configuration

```yaml
locations:
  - name: aws-us-east-1
    tserverReplicas: 3

replicationFactor: 3

credentialsSecretName: my-yugabytedb-credentials

ycql:
  enabled: true
```

- **One location, RF 3** (the default) survives the loss of a server. **Three locations, RF 3, at least one tserver each** survives the loss of a whole location.
- `replicationFactor` is 1, 3, 5 or 7, at least the number of locations, and at most the total tservers. It is also the number of masters.
- `resources.master` / `resources.tserver` are per server; write memory in `Mi` or `Gi` (tservers need at least `2Gi`). 85% of it becomes YugabyteDB's hard memory limit.
- `internal_access.type` (`same-gvc`, `same-org` or `workload-list` with `internal_access.workloads`) controls who reaches the tservers. This release's own workloads are always allowed; the masters accept this release only.
- `volumeset.tserver.autoscaling.enabled: true` grows tserver volumes automatically.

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
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "s3:GetObject",
                "s3:PutObject",
                "s3:DeleteObject",
                "s3:ListBucket",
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

**Google Cloud Storage**

1. Create the bucket and set `backup.gcp.bucket`.
2. [Create a GCP cloud account](https://docs.controlplane.com/guides/create-cloud-account) and set `backup.gcp.cloudAccountName`.
3. Add the `Storage Admin` role to the cloud account's service account. The chart grants the backup job `roles/storage.objectAdmin` on this bucket only.

### Restoring a backup

Restore into a **fresh release** that uses the same credentials secret. Download the file, open a tunnel
to a tserver, and replay it as the superuser:

```bash
cpln port-forward RELEASE-yugabytedb-tserver 5433:5433 --gvc GVC_NAME
gunzip -c yugabytedb-<timestamp>.sql.gz | \
  PGPASSWORD=<superuserPassword> ysqlsh -h 127.0.0.1 -p 5433 -U yugabyte -d yugabyte -f -
```

Use `ysqlsh` from the same YugabyteDB release (it is in the server image) or a `psql` from August 2025
or later (17.6, 16.10, 15.14 and up): the dump opens with `\restrict`, which older clients reject. Errors that a role or database
`already exists` are expected (the release created them). The dump carries the source cluster's role
passwords; restart the tservers afterwards (`cpln workload force-redeployment RELEASE-yugabytedb-tserver --gvc GVC_NAME`)
to re-apply the secret's.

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
- **Drain tservers before lowering `tserverReplicas`.** The highest-numbered replicas in that location are removed, and the tservers left must still number at least `replicationFactor`. Blacklist each one, wait for `Percent complete = 100`, then apply:

```bash
cpln workload exec RELEASE-yugabytedb-tserver --gvc GVC_NAME -- bash -c \
  '/home/yugabyte/bin/yb-admin --master_addresses "$YBTPL_MASTER_ADDRESSES" change_blacklist ADD replica-N.RELEASE-yugabytedb-tserver.LOCATION.GVC_NAME.cpln.local:9100
   /home/yugabyte/bin/yb-admin --master_addresses "$YBTPL_MASTER_ADDRESSES" get_load_move_completion'
```

- **`multiZone`: never turn it off once on.** The volumes are spread across zones, and a server whose volume is in another zone cannot be scheduled.
- **Rotating passwords:** update the secret, then force a redeployment of the tserver workload; the first tserver applies the YSQL passwords at start. YCQL has no trusted local login, so change the `cassandra` password first with `ycqlsh` (`ALTER ROLE cassandra WITH PASSWORD '...'` using the old one), or the tserver logs `bootstrap WARNING: ycql-password`.
- **The master (7000) and tserver (9000) web UIs have no authentication.** They are reachable only from this release's workloads and through `cpln port-forward`.
- **Extensions:** `pgcrypto`, `uuid-ossp`, `hstore`, `pg_stat_statements` and `vector` (pgvector) work. PostGIS and TimescaleDB do not.
- **Backups are logical and YSQL-only.** Volume snapshots also run daily; there is no point-in-time recovery.

## Links

- [YugabyteDB documentation](https://docs.yugabyte.com/)
- [YSQL compatibility with PostgreSQL](https://docs.yugabyte.com/stable/develop/postgresql-compatibility/)
- [YCQL API reference](https://docs.yugabyte.com/stable/api/ycql/)
- [yb-admin reference](https://docs.yugabyte.com/stable/admin/yb-admin/)
- [Docker image](https://hub.docker.com/r/yugabytedb/yugabyte)
