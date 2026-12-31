# MySQL

MySQL is the world's most widely used open-source relational database. This template deploys a single MySQL instance on a persistent volume, with an optional phpMyAdmin console and optional scheduled dumps to S3, GCS or a volume set in the GVC.

## Architecture

- **Workload** (`stateful`) — MySQL serving TCP on port 3306, one replica.
- **Volume set** — `ext4` volume mounted at `/var/lib/mysql`, holding all database data.
- **Identity + policy** — grants the database, backup and restore workloads `reveal` on exactly the two credential secrets you created; nothing else.
- **phpMyAdmin workload** (`serverless`, optional) — browser admin console on port 80. Off by default, and internal-only when enabled. It holds no identity and reads no secret.
- **Backup workload** (`cron`, optional) — scheduled, verified `mysqldump` of the database to an S3 or GCS bucket via a Control Plane cloud account, or to a shared volume set (`{release}-mysql-dumps`) with no bucket.
- **Restore workload** (`{release}-db-restore`, `cron`, suspended) — replays a backup into the database when you start it. Present when backups are on.
- **No template-created secret** — every credential lives in your own prerequisite secrets.

## Prerequisites

**Two secrets must exist BEFORE you install** — the deployment wedges waiting on them otherwise. Neither value passes through Helm values, so neither lands in the release.

**Application credentials** (`credentialsSecretName`) — a `dictionary` secret with exactly the keys `username`, `password` and `database`. MySQL creates this user and this database on first boot, and this is the credential you put in your applications' connection strings:

```bash
cpln secret create-dictionary --name my-mysql-credentials \
  --entry username=appuser \
  --entry password='YOUR-STRONG-PASSWORD' \
  --entry database=appdb
```

**Root password** (`rootPasswordSecretName`) — an `opaque` secret (`encoding: plain`) holding the MySQL `root` password. It is kept separate from the credentials above so that sharing the application credentials with a teammate or another workload does not hand out root:

```bash
printf '%s' 'YOUR-STRONG-ROOT-PASSWORD' | cpln secret create-opaque --name my-mysql-root-password --encoding plain -f -
```

Backups to a bucket additionally require the bucket and a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) — see **Storage setup**. Backups to a volume set need nothing created first.

## Configuration

### Image

```yaml
image: mysql:9 # MySQL 8.0 and later work, including the backup feature (the backup image dumps whichever database is configured)
```

### Credentials

```yaml
credentialsSecretName: my-mysql-credentials   # dictionary secret: username, password, database — must EXIST BEFORE INSTALL
rootPasswordSecretName: my-mysql-root-password # opaque secret (encoding: plain): the root password — must EXIST BEFORE INSTALL
```

### Resources and storage

```yaml
resources:
  minCpu: 100m
  maxCpu: 400m
  minMemory: 128Mi
  maxMemory: 512Mi

capacityAI: false # true: the platform sizes the database from its usage, between the min and max above

timeoutSeconds: 15

volumeset:
  capacity: 10                # initial capacity in GiB (minimum is 10)
  autoscaling:
    enabled: false            # Set to true to enable autoscaling
    maxCapacity: 100          # Maximum capacity in GiB when autoscaling is enabled
    minFreePercentage: 10     # Minimum free percentage to trigger scaling when autoscaling is enabled
    scalingFactor: 1.2        # Scaling factor to determine how much to scale up when autoscaling is triggered
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

`capacityAI: true` lets the platform size the database between `resources.minCpu` / `minMemory` and the
maximums; the CPU minimum may then be more than 4 times below the maximum.

### Database access

```yaml
internalAccess:               # Which workloads may reach MySQL on port 3306
  type: same-gvc              # options: none, same-gvc, same-org, workload-list
  workloads: []               # only used when type is workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

MySQL is never published to the internet by this template. Reach it from inside the GVC, or from outside through your own proxy.

### phpMyAdmin

```yaml
phpMyAdmin:
  enabled: false              # true deploys a phpMyAdmin console alongside the database
  image: phpmyadmin:5.2.3-apache
  publicAccess:
    enabled: false            # true publishes the console, and its login form, to the whole internet
  internalAccess:
    type: same-gvc            # options: none, same-gvc, same-org, workload-list
    workloads: []             # only used when type is workload-list
      #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
  resources:
    cpu: 100m
    memory: 128Mi
```

phpMyAdmin is off by default, and internal-only when turned on. It presents a login form and you supply either the application credentials or `root` plus the root password; nothing is pre-filled, and the workload has no access to any secret. `phpMyAdmin.internalAccess` governs the console only — the database's own `internalAccess` is a separate knob.

### Backups

```yaml
backup:
  enabled: false
  image: ghcr.io/controlplane-com/backup-images/mysql-backup:2.0.0 # MySQL 8.0 and later
  schedule: "0 2 * * *"       # daily at 2am UTC

  resources:
    cpu: 100m
    memory: 128Mi

  provider: aws               # options: aws, gcp, volume

  aws:
    bucket: my-backup-bucket
    region: us-east-1
    cloudAccountName: my-backup-cloudaccount
    policyName: my-backup-policy
    prefix: mysql/backups     # folder name where your backups will be stored

  gcp:
    bucket: my-backup-bucket
    cloudAccountName: my-backup-cloudaccount
    prefix: mysql/backups     # folder name where your backups will be stored

  volume:                     # a shared volume set in this GVC, instead of a bucket (provider: volume)
    capacity: 10              # GiB (minimum is 10)
    keepOnUninstall: true     # keep the dump volume set, and the backups on it, when the release is uninstalled
    existingVolumeset: ""     # mount this volume set instead of creating one

  retention:                  # provider volume only: the backup job deletes old backups after each backup
    keepDaily: 7              # the newest backup of each of the last 7 days that have one
    keepWeekly: 4             # the newest backup of each of the last 4 weeks that have one
    maxAgeHours: 36           # safety limit: delete only when the newest verified backup is newer than this
```

Each backup is one consistent dump of the database named in your credentials secret: its tables, views,
triggers, stored routines and events. It holds no user accounts. The job checks the dump while it writes
it, and once the stored copy is verified it writes `BACKUP_FILE.sql.gz.manifest.json` next to it. A dump
without a manifest is a failed run, or was taken by a version before 1.7.0.

## Storage setup

Only needed when `backup.enabled: true`. A volume set needs nothing created first; a bucket needs the steps under AWS S3 or GCS.

### Volume set (no bucket)

With `backup.provider: volume` the chart creates a shared volume set, `{release}-mysql-dumps`, and the
backup job writes each dump and its manifest to the folder `{release}-mysql` on it. No cloud account,
bucket or credential is involved, and the backup job has no outbound internet access.

```yaml
backup:
  enabled: true
  provider: volume
  volume:
    capacity: 10
```

- **The backup job deletes old backups itself.** After each backup it keeps the newest verified backup of
  each of the last `backup.retention.keepDaily` days and `keepWeekly` weeks and deletes the rest. `maxAgeHours` is a
  safety limit: the job deletes nothing unless its newest verified backup is newer than that.
- **Size it for the backups you keep.** With the defaults and a daily schedule that is up to 11 dumps;
  nothing is deleted until backups exist on `keepDaily` different days. For a volume set the chart
  created, each run logs `Volume usage: N MiB of N GiB` and warns from 80%. A full volume refuses the write, and the backup
  fails without leaving a partial dump. To grow an existing volume, run
  `cpln volumeset expand RELEASE_NAME-mysql-dumps --gvc GVC_NAME --location LOCATION --new-size 20`,
  and set `backup.volume.capacity` to the same number: the value alone only sizes a new volume.
- **The volume set outlives the release.** With `backup.volume.keepOnUninstall: true` (the default),
  `cpln helm uninstall` leaves `{release}-mysql-dumps` in the GVC, and it is billed until you delete it:
  `cpln volumeset delete RELEASE_NAME-mysql-dumps --gvc GVC_NAME`.
- **Reuse a volume set with `backup.volume.existingVolumeset`.** The chart then creates none and mounts
  the one you name. Use it to install again after an uninstall (an install under the same release name
  fails while the kept volume set exists, unless you set this), and to restore another release's backups
  into a new one (see [Restoring a Backup](#restoring-a-backup)). A release never deletes a volume set it
  mounts this way.
- **A bucket is the safer place for production backups.** Deleting the GVC deletes the volume set and
  every dump on it, the volume takes no snapshots, and nothing stops a job that mounts it from deleting
  dumps. In a GVC with several locations each location has its own volume. A BYOK location needs shared
  storage set up before it can hold a shared volume set.

### AWS S3


<b>Upgrading from 1.5.0:</b> 1.5.1 removed <code>aws::ReadOnlyAccess</code> from the backup identity.
That managed policy granted read access to every bucket in your AWS account and contained no write actions,
so it was never carrying the backup itself — but it <i>was</i> silently supplying any read action your
bucket-scoped policy happened to omit. <b>Update your IAM policy to the full action list in this section before
upgrading</b>; if it already matches, no action is needed. Nothing else changes.


1. Create your bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the AWS account holding the bucket, and set `backup.aws.cloudAccountName` to its name.
3. Create an IAM policy with the JSON below (replace `YOUR_BUCKET_NAME`) and set `backup.aws.policyName` to its name. The template attaches it to the workload's identity:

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

### GCS

1. Create your bucket. Set `backup.gcp.bucket` to its name.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the GCP project holding the bucket, granting its service account the **Storage Admin** role, and set `backup.gcp.cloudAccountName` to its name. The template binds `roles/storage.objectAdmin` on exactly that bucket.

### Backup retention

With `backup.provider: volume` the backup job prunes old backups itself (see above); the rest of this section is for buckets. On a bucket the backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy with its manifest next to it (the same prefix, so one rule covers both), so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

The rules below use the default prefix `mysql/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"mysql/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["mysql/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["mysql/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Connecting

| Path | Address | Notes |
|---|---|---|
| Database | `<release>-mysql.<gvc>.cpln.local:3306` | Subject to `internalAccess.type`. |
| phpMyAdmin (internal) | `http://<release>-mysql-phpmyadmin.<gvc>.cpln.local` | Only when `phpMyAdmin.enabled: true`. |
| phpMyAdmin (public) | `https://<canonical-endpoint>` | Only when `phpMyAdmin.publicAccess.enabled: true`. Read it from `status.canonicalEndpoint` in `cpln workload get <release>-mysql-phpmyadmin -o yaml`. |
| Application credentials | your `credentialsSecretName` secret — `cpln secret reveal <name> -o yaml` | Never stored in the Helm release. |
| Root password | your `rootPasswordSecretName` secret — `cpln secret reveal <name> -o yaml` | Never stored in the Helm release. |

## Restoring a Backup

### With the restore job

The release has a suspended job, `RELEASE_NAME-db-restore`, whenever backups are on. It replays a verified
backup into this release's database. Start it, then read its result and log:

```bash
cpln workload cron start RELEASE_NAME-db-restore --gvc GVC_NAME --location LOCATION

cpln workload cron get RELEASE_NAME-db-restore --gvc GVC_NAME

cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-db-restore"}' --since 15m
```

The job picks the newest backup that has a manifest, reads it in full and compares its size and checksum
with the manifest, and only then replays it. The run is `Successful` and the log ends with
`RESTORE COMPLETE` when every statement was applied; otherwise the last line is `RESTORE FAILED:` with the
reason.

- **It restores into an empty database.** If the database the backup holds already has tables in this
  release, the job refuses. Restore into a new release, or drop that database first.
- **The database comes back under the name it had.** A new release whose credentials secret names
  another database gets the restored one beside its own, and its application user has no rights on it.
  Use the same `database` value in the new release's secret.
- **User accounts are not in a backup.** The release keeps its own root and application user and their
  passwords. Accounts you created by hand, and their grants, are not restored.
- **A backup restores into the same MySQL release series or a newer one**, and never into the other of
  MySQL and MariaDB.
- **The job connects like any other workload.** With `internalAccess.type: workload-list`, add
  `//gvc/GVC_NAME/workload/RELEASE_NAME-db-restore` to `internalAccess.workloads`; with `none` it cannot
  connect.

Add `--env NAME=VALUE` to the `cron start` command to change what is restored:

| Variable | Use |
|---|---|
| `RESTORE_DUMP` | The backup to restore, by file name (`mysql-2027-01-31T02-00-00Z.sql.gz`). Default: the newest verified backup. |
| `RESTORE_FROM` | Read another release's backups: `OTHER_RELEASE-mysql` on a dump volume set this release mounts, or another `prefix` in the same bucket. |
| `RESTORE_ALLOW_UNVERIFIED` | `true`, together with `RESTORE_DUMP`, restores a backup that has no manifest (taken by an earlier version). It must still be a complete dump. The job never picks a backup without a manifest by itself. |
| `RESTORE_ALLOW_NONEMPTY` | `true` replays over a database that holds tables. Existing tables are replaced by the backup's. |

To restore another release's volume backups into a new release, install the new release with
`backup.volume.existingVolumeset=OLD_RELEASE-mysql-dumps`, wait until the database is ready, then start
its restore job with `--env RESTORE_FROM=OLD_RELEASE-mysql`.

### By hand

Each backup is a gzip-compressed SQL script that recreates the database it contains, so it is loaded as `root` without naming one. Restore a backup that has a manifest. Run it from a client that can reach both the bucket and the server — a workload inside the GVC, or your own machine with `cpln port-forward RELEASE_NAME-mysql 3306:3306 --gvc GVC_NAME` open and `--host=127.0.0.1` in place of the internal hostname (replace `aws s3 cp` with `gsutil cp` for GCS; a backup on a volume set is restored with the restore job). The root password is the payload of your `rootPasswordSecretName` secret.

```sh
export MYSQL_PWD='ROOT_PASSWORD'

aws s3 cp s3://BUCKET_NAME/PREFIX/BACKUP_FILE.sql.gz - \
  | gunzip \
  | mysql \
      --host=RELEASE_NAME-mysql.GVC_NAME.cpln.local \
      --port=3306 \
      --user=root

unset MYSQL_PWD
```

## Important Notes

- **Capacity AI (`capacityAI: true`) restarts the database when you turn it on or off**, like any change to the workload.
- **The dump volume set of `backup.provider: volume` is kept on uninstall and keeps being billed** until you delete it (`backup.volume.keepOnUninstall`).
- **Upgrading from 1.6.0 moves the backup image to `mysql-backup:2.0.0`.** Bucket backups are now verified and get a manifest next to each dump, the dump also holds stored routines and events, and a suspended restore job is added when backups are on. If your values set `backup.image`, move it to 2.0.0: the restore job needs it.
- **Create both secrets before installing** — the workload wedges waiting on a secret that does not exist, and looks broken.
- **Credentials are read only when the volume is first initialized.** Rotating either secret afterwards does not change the stored passwords; change them with `ALTER USER` inside MySQL instead.
- **Do not scale past one replica.** This is a single-instance MySQL on one volume; extra replicas would mount nothing and corrupt nothing usefully.
- **`phpMyAdmin.publicAccess.enabled: true` puts a database console on the internet.** Anyone reaching it needs only a valid database password to read and write everything. Prefer leaving it off and reaching the console from inside the GVC.
- **Access changes take up to a couple of minutes** to propagate after an `internalAccess` or `publicAccess` change.
- **Data lives on the volume set** and survives redeploys; `cpln helm uninstall` deletes it, after a final volume snapshot kept for `volumeset.snapshots.retentionDuration`.
- **Upgrading from 1.4.x is a breaking change.** `config.*` and `enablePhpMyAdmin` no longer exist — an install that still sets them fails at render with instructions. Create the two secrets first, and expect the credentials on an existing volume to stay whatever they already were.
- **Do not `helm upgrade` from 1.1.x or older.** 1.2.0 renamed the workload and volume set (`RELEASE_NAME` → `RELEASE_NAME-mysql` and `RELEASE_NAME-mysql-vs`), so an in-place `helm upgrade` starts the database on a new, empty volume and removes the old one. Install a new release of this version instead, move the data across, then remove the old release.
- **Upgrading from 1.5.2 or earlier turns on daily volume snapshots, and uninstalling now takes a final snapshot.** Earlier versions took no volume snapshots at all. Set `volumeset.snapshots.schedule: ""` to keep scheduled ones off.
- **The cloud identity no longer attaches the `cpln-connector` AWS policy.** Only your own bucket-scoped policy is attached; it is all the workload needs. No action is needed on upgrade.

## Links

- [MySQL documentation](https://dev.mysql.com/doc/)
- [MySQL Docker image](https://hub.docker.com/_/mysql)
- [phpMyAdmin documentation](https://docs.phpmyadmin.net/)
- [Control Plane cloud accounts](https://docs.controlplane.com/guides/create-cloud-account)
