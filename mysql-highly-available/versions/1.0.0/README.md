# MySQL (highly available)

MySQL Community 9.7 LTS as an InnoDB Cluster: three Group Replication members in one location with automatic failover, behind MySQL Router. Optional Percona XtraBackup full backups and continuous binlog shipping to Amazon S3, with point-in-time restore.

## Architecture

- **Members** (`stateful`, 3 replicas by default) run MySQL in single-primary Group Replication. A majority certifies every commit, so a failover loses no acknowledged transaction. Each member has its own volume and its own address, `replica-N.RELEASE-mysql-ha.LOCATION.GVC.cpln.local`. Members accept connections only from each other and from MySQL Router.
- **MySQL Router** (`standard`, 2 replicas) is the endpoint applications use. Port 3306 always reaches the current primary (reads and writes). Port 3307 reaches the secondaries (read only).
- **Volume set:** one `ext4` volume per member, with daily snapshots. Each workload's identity can reveal only the secrets it needs.
- **Optional:** a backup container per member (XtraBackup full backups and binlog shipping to S3), and a retention `cron` with its own delete-capable credential.

## Prerequisites

**Three secrets must exist BEFORE you install.** If one is missing, the members wait with no logs. The only signal is `secret-does-not-exist` in `cpln workload get-deployments RELEASE-mysql-ha --gvc GVC -o yaml`. The deployment recovers by itself within about 10 minutes of the secret being created.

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
    minFreePercentage: 10
    scalingFactor: 1.2
  snapshots:
    schedule: "0 3 * * *" # volume snapshots of every member, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d

internalAccess: # who may connect to MySQL Router; members accept only this release
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads: [] # only used when type is workload-list

router:
  image: container-registry.oracle.com/mysql/community-router:9.7.1
  replicas: 2
  resources:
    cpu: 250m
    memory: 256Mi
```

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
    roleName: "" # use an existing IAM role instead of policyName (Cross-account backups)
    assumeRoleArn: "" # a role in another account to write as (Cross-account backups)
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
      roleName: ""
      assumeRoleArn: ""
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

### Cross-account backups

- **Existing role (`roleName`):** the identity uses an existing IAM role in the cloud account's AWS account instead of `policyName`. The role's trust policy must allow `sts:AssumeRole` for the cloud account's connector role, `arn:aws:iam::ACCOUNT:role/cpln-ORG`, with no ExternalId condition.
- **Role in another account (`assumeRoleArn`):** the backup container assumes this role for every S3 call and refreshes the credentials itself. The role's trust policy allows the identity's role, `arn:aws:iam::ACCOUNT:role/cpln/ORG/GVC/NAME`, where `NAME` is `status.objectName` in `cpln identity get RELEASE-mysql-ha-identity --gvc GVC -o yaml` and `ACCOUNT` is the cloud account's AWS account. The identity's own policy must also allow `sts:AssumeRole` on the role.
- **Bucket policy:** a bucket policy in the other account can also grant the identity's role the S3 actions above, with no `assumeRoleArn`.

An identity reports `usable: true` even when the role cannot be assumed, so check what the backup container runs as (with `assumeRoleArn`, the role in the other account):

```bash
cpln workload exec RELEASE-mysql-ha --gvc GVC --container backup -- \
  bash -c 'HOME=/tmp; [ -f /tmp/aws/config ] && export AWS_CONFIG_FILE=/tmp/aws/config AWS_PROFILE=target; aws sts get-caller-identity'
```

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

replica-0 restores the newest full backup that finished before `targetTime` and replays the shipped binlogs up to it; a gap in the binlogs stops the restore with an error naming it. The other members then join by clone, and this release's own secrets and prefix apply. Progress shows on replica-0 as log lines starting `restore:`. Set `restore.enabled: false` afterwards: a member that later starts with an empty volume while another member is reachable joins by clone instead of restoring.

## Connecting

| What | Value |
|---|---|
| Read/write endpoint | `RELEASE-mysql-ha-router.GVC.cpln.local:3306` |
| Read-only endpoint (secondaries) | `RELEASE-mysql-ha-router.GVC.cpln.local:3307` |
| Application login | `username` / `password` / `database` from `credentialsSecretName` |
| Admin login | `root` with the password from `rootPasswordSecretName` |
| From your machine | `cpln port-forward RELEASE-mysql-ha-router 3306:3306 --gvc GVC`, then `mysql -h 127.0.0.1 -P 3306 -u appuser -p` |

## Important Notes

- **Connect through Router, never to a member.** The members refuse other workloads, and the primary moves on failover.
- **Every table needs a primary key** under Group Replication. Tables created without one get an invisible `my_row_id` key automatically.
- **Losing a majority stops writes.** With 3 members, two down means no writes until one returns. After a complete outage the cluster restarts by itself once every member is reachable again; a member missing for 10 minutes is named in an `ERROR complete outage` log line. A member that returns with a lost or stale volume rejoins by copying a healthy member (clone). Forcing a minority to continue (`cluster.forceQuorumUsingPartitionOf()` in MySQL Shell) is always a manual decision.
- **Never turn `multiZone` off once it has been on.** Each volume stays in its zone, so a member whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning it on later is safe. Keep it in your values file on every upgrade. To recover, upgrade with it on, then run `cpln workload force-redeployment RELEASE-mysql-ha --gvc GVC`.
- **Passwords are applied when the cluster is created.** To rotate one, first run `ALTER USER` through Router as root. Then update the secret and run `cpln workload force-redeployment` (a secret change alone redeploys nothing).
- **Upgrades restart members one at a time, highest index first.** Each restart waits for the previous member to rejoin, and the primary hands its role to a secondary before it stops. A data directory from another MySQL series is refused: that member stays not ready and the rollout stops while the others serve. To back out, upgrade with the previous image, then run `cpln workload replica stop RELEASE-mysql-ha --gvc GVC --location LOCATION --replica-name RELEASE-mysql-ha-N`. Moving to another series is a restore into a new release.

## Links

- [InnoDB Cluster](https://dev.mysql.com/doc/mysql-shell/9.7/en/mysql-innodb-cluster.html)
- [Group Replication](https://dev.mysql.com/doc/refman/9.7/en/group-replication.html)
- [MySQL Router](https://dev.mysql.com/doc/mysql-router/9.7/en/)
- [Percona XtraBackup](https://docs.percona.com/percona-xtrabackup/9.7/)
