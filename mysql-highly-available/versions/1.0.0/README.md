# MySQL (highly available)

MySQL Community 9.7 LTS as an InnoDB Cluster: three Group Replication members in one location with automatic failover, behind MySQL Router. Optional Percona XtraBackup full backups and continuous binlog shipping to Amazon S3, with point-in-time restore.

## Architecture

- **Members** (`stateful`, 3 replicas by default) run MySQL in single-primary Group Replication. A majority certifies every commit, so a failover loses no acknowledged transaction. Each member has its own volume and its own address, `replica-N.RELEASE-mysql-ha.LOCATION.GVC.cpln.local`. Members accept connections from each other, from MySQL Router and from the workloads `internalAccess` allows.
- **MySQL Router** (`standard`, 2 replicas) is the endpoint applications use. Port 3306 always reaches the current primary (reads and writes). Port 3307 reaches the secondaries (read only).
- **Volume set:** one `ext4` volume per member, with daily snapshots. **Optional:** a backup container per member (XtraBackup full backups and binlog shipping to S3) and a retention `cron` with its own delete-capable credential.

## Prerequisites

**Three secrets must exist BEFORE you install.** A missing one shows only as `secret-does-not-exist` in `cpln workload get-deployments RELEASE-mysql-ha --gvc GVC -o yaml`; the deployment recovers within about 10 minutes of creating it.

```bash
# The application's login: the primary creates this user and database once
cpln secret create-dictionary --name my-mysql-ha-credentials \
  --entry username=appuser --entry password="$(openssl rand -hex 24)" --entry database=appdb

# The MySQL root password (the members also use it to manage the cluster)
printf '%s' "$(openssl rand -hex 24)" | cpln secret create-opaque --name my-mysql-ha-root-password --encoding plain -f -

# The password of MySQL Router's own account
printf '%s' "$(openssl rand -hex 24)" | cpln secret create-opaque --name my-mysql-ha-router-password --encoding plain -f -
```

**Install into a GVC with one location.** Each extra location would run a separate cluster with its own data, and nothing replicates between locations.

Backups also need an S3 bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) and an IAM policy (see **Storage setup**).

## Configuration

### Cluster

```yaml
replicas: 3 # Group Replication members: 3, 5 or 7 (a majority must stay up to accept writes)
image: mysql:9.7.4.1 # MySQL Community 9.7 LTS (includes MySQL Shell); stay on the 9.7 series
resources:
  minCpu: 250m
  maxCpu: 1
  minMemory: 1Gi
  maxMemory: 2Gi
innodbBufferPoolSize: 768M # InnoDB cache per member; keep it near 40% of resources.maxMemory
multiZone: false # spread members across availability zones; never turn it off once it has been on
```

With `multiZone` on, the Console shows each member's zone on the workload's deployments, when the location has more than one zone.

### Credentials, storage and access

```yaml
credentialsSecretName: my-mysql-ha-credentials # dictionary: username, password, database (your app's login)
rootPasswordSecretName: my-mysql-ha-root-password # opaque (encoding: plain): the MySQL root password
routerPasswordSecretName: my-mysql-ha-router-password # opaque (encoding: plain): MySQL Router's own account

volumeset:
  capacity: 10 # initial capacity per member in GiB (minimum is 10)
  autoscaling:
    enabled: true # grows each member's volume as data and binlogs grow
    maxCapacity: 100
  snapshots:
    schedule: "0 3 * * *" # volume snapshots of every member, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d

internalAccess: # who may connect to MySQL Router and the members (applications use Router)
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads: [] # only used when type is workload-list

router:
  image: container-registry.oracle.com/mysql/community-router:9.7.1
  replicas: 2
  resources:
    cpu: 250m
    memory: 256Mi
```

With `workload-list` or `none`, the platform takes a few minutes to admit a newly created workload, so after a fresh install Router starts serving a few minutes later.

### Backups (Amazon S3)

```yaml
backup:
  enabled: false
  image: percona/percona-xtrabackup:9.7.2-3
  intervalSeconds: 86400 # a full backup every 24 h (minimum 3600)
  binlogFlushSeconds: 60 # binlogs ship at least this often: the most recent data a restore can lose (10-3600)
  resources: # the backup container on each member
    cpu: 500m
    memory: 512Mi
  aws:
    bucket: my-mysql-ha-backup-bucket
    region: us-east-1
    cloudAccountName: my-backup-cloudaccount
    policyName: my-mysql-ha-backup-policy # IAM policy scoped to the bucket: write + read, no delete
    prefix: "" # object prefix; empty means mysql-ha/RELEASE. Objects go under PREFIX/LOCATION/
  retention:
    enabled: false
    dryRun: true # true = only log what would be deleted; set false to delete
    schedule: "0 8 * * *"
    keepDays: 7 # point-in-time restore reaches back this far
    maxAgeHours: 36 # delete nothing (and fail) if the newest verified backup is older than this
    resources:
      cpu: 100m
      memory: 128Mi
    aws:
      policyName: my-mysql-ha-cleanup-policy # IAM policy: list + read + delete, no write
```

One member backs up at a time: the first ONLINE secondary, or the primary when it is alone. Every member ships its own closed binlogs, so the stream survives a failover; binlog storage is therefore about `replicas` times one member's binlogs. A backup counts only once its `manifest.json` is written. Objects are stored under `PREFIX/LOCATION/full/NAME/` and `PREFIX/LOCATION/binlogs/`.

## Storage setup

1. Create an S3 bucket, and a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for its AWS account.
2. Create an IAM policy named as `backup.aws.policyName`. It covers every release's prefix under `mysql-ha/`, so a restore can read another release's backups:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    { "Effect": "Allow", "Action": ["s3:PutObject", "s3:GetObject", "s3:AbortMultipartUpload"],
      "Resource": "arn:aws:s3:::BUCKET/mysql-ha/*" },
    { "Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::BUCKET",
      "Condition": { "StringLike": { "s3:prefix": ["mysql-ha/*"] } } }
  ]
}
```

3. For retention cleanup, create a second policy (`backup.retention.aws.policyName`) with `s3:ListBucket` (same condition), `s3:GetObject` and `s3:DeleteObject` on the same resources. The cleanup job runs under its own identity, so the members can never delete a backup. If you set `prefix`, use it in place of `mysql-ha` in both policies.

## Restoring to a point in time

A restore always builds a NEW release from another release's backups. It applies only when the new cluster is first created.

```yaml
backup:
  enabled: true # with the same bucket settings as the source release
  restore:
    enabled: true
    fromPrefix: mysql-ha/my-old-release # the source release's prefix
    backupName: LATEST # or a backup name from the bucket, e.g. 20261221T030000Z
    targetTime: "2026-12-21 14:30:00" # UTC; empty replays every shipped binlog
```

replica-0 restores the newest full backup that finished before `targetTime` and replays one member's shipped binlogs up to it. A stream with a gap is skipped for another member's; if every stream has one, the restore stops with an error naming the missing transactions. Only when no binlogs were shipped at all does it stop at the full backup. The other members then join by clone, and this release's own secrets and prefix apply. Progress shows on replica-0 as log lines starting `restore:`. Set `restore.enabled: false` afterwards: a member that later starts with an empty volume while another member is reachable joins by clone instead of restoring.

## Connecting

| What | Value |
|---|---|
| Read/write endpoint | `RELEASE-mysql-ha-router.GVC.cpln.local:3306` |
| Read-only endpoint (secondaries) | `RELEASE-mysql-ha-router.GVC.cpln.local:3307` |
| Application login | `username` / `password` / `database` from `credentialsSecretName` |
| Admin login | `root` with the password from `rootPasswordSecretName` |
| From your machine | `cpln port-forward RELEASE-mysql-ha-router 3306:3306 --gvc GVC`, then `mysql -h 127.0.0.1 -P 3306 -u appuser -p` |

MySQL 9 signs in with `caching_sha2_password`, so a client's first login needs TLS or the server's RSA public key. The Control Plane mesh already encrypts the connection, and Router serves TLS with a self-signed certificate. No certificate or secret is needed: in your driver, turn on TLS without certificate verification (Node.js mysql2: `ssl: { rejectUnauthorized: false }`) or allow public-key retrieval (JDBC: `allowPublicKeyRetrieval=true`). The `mysql` client uses TLS by default.

## Important Notes

- **Connect through Router, never to a member.** The primary moves on failover, and Router follows it.
- **Every table needs a primary key** under Group Replication. Tables created without one get an invisible `my_row_id` key automatically.
- **Losing a majority stops writes.** With 3 members, two down means no writes until one returns. After a complete outage the cluster restarts by itself once every member is reachable again; after 10 minutes an `ERROR complete outage` log line reports how many members are missing. A member that returns with a lost or stale volume rejoins by copying a healthy member (clone). Forcing a minority to continue (`cluster.forceQuorumUsingPartitionOf()` in MySQL Shell) is always a manual decision.
- **Never turn `multiZone` off once it has been on.** Each volume stays in its zone, so a member whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning it on later is safe. Keep it in your values file on every upgrade. To recover, upgrade with it on, then run `cpln workload force-redeployment RELEASE-mysql-ha --gvc GVC`.
- **Members fill their disks together.** Every member holds the same data, so a full disk stops the whole cluster. Members log a `WARN` at 80% full once autoscaling cannot grow the volume further, and an `ERROR` at 95%: raise `volumeset.autoscaling.maxCapacity` before then. MySQL reuses the space of deleted rows but never returns it, and volumes never shrink; `OPTIMIZE TABLE` compacts a table.
- **A new or replaced member grows its own volume before it copies the data.** New volumes start at `volumeset.capacity`, so before joining by clone a member expands its volume to fit the cluster's data, up to `maxCapacity`. With autoscaling off it logs the `cpln volumeset expand` command to run instead. A volume can be expanded at most 4 times in 24 hours.
- **Uninstalling keeps a final snapshot of every volume,** billed until its `retentionDuration` ends.
- **Passwords are applied when the cluster is created.** To rotate one, first run `ALTER USER` through Router as root. Then update the secret and run `cpln workload force-redeployment` (a secret change alone redeploys nothing).
- **Upgrades restart members one at a time, highest index first.** Each restart waits for the previous member to rejoin, and the primary hands its role to a secondary before it stops. A data directory from another MySQL series is refused: that member stays not ready and the rollout stops while the others serve. To back out, upgrade with the previous image, then run `cpln workload replica stop RELEASE-mysql-ha --gvc GVC --location LOCATION --replica-name RELEASE-mysql-ha-N`. Moving to another series is a restore into a new release.

## Links

- [InnoDB Cluster](https://dev.mysql.com/doc/mysql-shell/9.7/en/mysql-innodb-cluster.html)
- [Group Replication](https://dev.mysql.com/doc/refman/9.7/en/group-replication.html)
- [MySQL Router](https://dev.mysql.com/doc/mysql-router/9.7/en/)
- [Percona XtraBackup](https://docs.percona.com/percona-xtrabackup/9.7/)
