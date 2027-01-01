# MongoDB

A single-replica MongoDB 9.0 document database on a persistent volume, with optional scheduled backups to a bucket or a volume set and a job that restores them.

## Architecture

- **Stateful MongoDB workload** (`RELEASE_NAME-mongo`) — one replica serving `27017`, pinned to a single instance.
- **Volume set** (`RELEASE_NAME-mongo-vs`) — the data directory, with optional autoscaling and daily snapshots.
- **Identity and policy** — grants `reveal` on exactly the credentials secret you create, plus the Cloud Account binding when backups go to a bucket.
- **Backup cron workload** (`RELEASE_NAME-mongo-backup`, optional) — a scheduled, verified `mongodump` to S3, GCS or a volume set.
- **Restore cron workload** (`RELEASE_NAME-db-restore`, with backups) — suspended; started on demand to replay a backup.
- **Dump volume set** (`RELEASE_NAME-mongo-dumps`, with `backup.provider: volume`) — a shared volume set holding the backups.

This template creates no credential secret of its own, and does not create a GVC.

## Prerequisites

**One `dictionary` secret must exist BEFORE you install.** These are the credentials you put in every application's connection string, so they are not values — putting them in values would leave them in the Helm release.

```bash
cpln secret create-dictionary --name my-mongodb-credentials \
  --entry username=myuser \
  --entry password='YOUR-STRONG-PASSWORD' \
  --entry database=mydb
```

Set `config.credentialsSecretName` to the name you used. Secret names are organization-wide, so give each release its own.

On first boot MongoDB creates the user in the `admin` database with the `root` role, so connection strings must carry `authSource=admin`. The `database` entry is the name your applications use in their connection strings — MongoDB does not create it up front; it appears on the first write.

**If the secret does not exist at install time, the deployment wedges silently.** `cpln logs` returns **zero lines** — the container never starts, so it has nothing to log. The one place the reason appears is `status.versions[].message`:

```bash
cpln workload get-deployments RELEASE_NAME-mongo --gvc GVC_NAME -o yaml
```

Creating the secret repairs the deployment on its own within several minutes, or force a redeployment to skip the wait.

## Upgrading from 1.6.x

This version moves MongoDB from 8.3.18 to 9.0.9. **MongoDB 9.0 starts only on data whose feature compatibility version (FCV) is `8.3`.** A release installed on 1.6.x is at `8.3` already; a release that was upgraded to 1.6.x from 1.5.0 or earlier is at `8.2` until you raise it.

1. Take a backup: a volume snapshot, or a `mongodump` (see [Backups](#backups)).
   ```bash
   cpln volumeset snapshot create RELEASE_NAME-mongo-vs --snapshot-name before-mongo-9-0 --gvc GVC_NAME
   ```
2. Read the FCV.
   ```bash
   cpln workload exec RELEASE_NAME-mongo --gvc GVC_NAME --container mongo -- \
     mongosh --quiet -u USERNAME -p 'PASSWORD' --authenticationDatabase admin \
     --eval 'db.adminCommand({getParameter: 1, featureCompatibilityVersion: 1}).featureCompatibilityVersion.version'
   ```
3. If it is `8.2`, raise it to `8.3` while the database still runs MongoDB 8.3. After this, 1.5.0 no longer starts on the data.
   ```bash
   cpln workload exec RELEASE_NAME-mongo --gvc GVC_NAME --container mongo -- \
     mongosh --quiet -u USERNAME -p 'PASSWORD' --authenticationDatabase admin \
     --eval 'db.adminCommand({setFeatureCompatibilityVersion: "8.3", confirm: true})'
   ```
4. Remove `image` and `backup.image` from your values if you set them, then upgrade the release to this version. The replica restarts on 9.0.9 with the same data and the FCV stays at `8.3`. As long as the FCV is `8.3`, upgrading the release back to 1.6.x returns it to 8.3.18.
5. Once your applications work on 9.0, raise the FCV to `9.0` with the command of step 3 and `"9.0"`. After this, 1.6.x no longer starts on the data.

**A release on 1.5.0 or earlier (MongoDB 8.2.3)** takes the same path with one more step: upgrade to this version with `--set image=mongo:8.3.18`, do steps 2 and 3, then upgrade again without the image. Releases on 1.1.x or older first need a new release (see [Important Notes](#important-notes)).

**If the database does not become ready after the upgrade** and its log says `REFUSING TO START`, the FCV was not `8.3`. Nothing on the volume was changed. Run the upgrade again with `--set image=mongo:8.3.18`, do steps 2 and 3, and upgrade once more without the image. The platform replaces a replica that never became ready only after its startup window, so allow about 10 minutes for the replica with the 8.3 image to start.

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-mongo"} |= "mongo-guard"' --since 15m
```

What else changes: the backup image moves to `mongo-backup:9.0.0` (bucket backups are now verified and get a manifest next to each dump), a suspended restore job is added when backups are on, the `RELEASE_NAME-mongo-config` secret is removed (the backup job reads the bucket name from its own settings), and the database gets a readiness probe. A new install of this version starts at FCV `9.0`.

## Configuration

### Image

```yaml
image: mongo:9.0.9
```

Move one MongoDB release series at a time (8.3 → 9.0), each after raising the FCV.

### Credentials

```yaml
config:
  credentialsSecretName: my-mongodb-credentials
```

### Resources and storage

```yaml
resources:
  minCpu: 200m
  minMemory: 256Mi
  maxCpu: 500m
  maxMemory: 512Mi

capacityAI: false # true: the platform sizes the database from its usage, between the min and max above

volumeset:
  capacity: 10 # initial capacity in GiB (minimum is 10)
  autoscaling:
    enabled: false # Set to true to enable autoscaling
    maxCapacity: 100 # Maximum capacity in GiB when autoscaling is enabled
    minFreePercentage: 10 # Minimum free percentage to trigger scaling when autoscaling is enabled
    scalingFactor: 1.2 # Scaling factor to determine how much to scale up when autoscaling is triggered
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The snapshot schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall) takes a final snapshot whatever the schedule.

`capacityAI: true` lets the platform size the database between `resources.minCpu` / `minMemory` and the maximums; the CPU minimum may then be more than 4 times below the maximum.

### Database access

```yaml
internalAccess: # Which workloads may reach MongoDB on port 27017
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads:  # only with same-gvc or workload-list. With workload-list and backups on, list RELEASE_NAME-mongo-backup and RELEASE_NAME-db-restore too
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME

directLoadBalancer:
  enabled: false
```

`directLoadBalancer.enabled: true` exposes port `27017` on a dedicated load balancer IP.

### Backups

```yaml
backup:
  enabled: false
  image: ghcr.io/controlplane-com/backup-images/mongo-backup:9.0.0 # MongoDB Database Tools 100.20, for MongoDB 9.0 and earlier
  schedule: "0 2 * * *"   # daily at 2am UTC

  resources:
    cpu: 100m
    memory: 128Mi

  provider: aws # options: aws, gcp, volume

  aws:
    bucket: my-backup-bucket
    region: us-east-1
    cloudAccountName: my-backup-cloudaccount
    policyName: my-backup-policy
    prefix: mongodb/backups # folder name where your backups will be stored

  gcp:
    bucket: my-backup-bucket
    cloudAccountName: my-backup-cloudaccount
    prefix: mongodb/backups # folder name where your backups will be stored

  volume: # a shared volume set in this GVC, instead of a bucket (provider: volume)
    capacity: 10 # GiB (minimum is 10)
    keepOnUninstall: true # keep the dump volume set, and the backups on it, when the release is uninstalled
    existingVolumeset: "" # mount this volume set instead of creating one

  retention: # provider volume only: the backup job deletes old backups after each backup
    keepDaily: 7 # the newest backup of each of the last 7 days that have one
    keepWeekly: 4 # the newest backup of each of the last 4 weeks that have one
    maxAgeHours: 36 # safety limit: delete only when the newest verified backup is newer than this
```

Each backup is one `mongodump` archive of every database on the server, with its indexes, gzip compressed. The job checks the dump while it writes it, and once the stored copy is verified it writes `BACKUP_FILE.archive.gz.manifest.json` next to it. A dump without a manifest is a failed run, or was taken by a version before 2.0.0.

## Storage setup

Only needed when `backup.enabled: true`. A volume set needs nothing created first; a bucket needs the steps under AWS S3 or GCS.

### Volume set (no bucket)

With `backup.provider: volume` the chart creates a shared volume set, `RELEASE_NAME-mongo-dumps`, and the backup job writes each dump and its manifest to the folder `RELEASE_NAME-mongo` on it. No cloud account, bucket or credential is involved, and the backup job has no outbound internet access.

```yaml
backup:
  enabled: true
  provider: volume
  volume:
    capacity: 10
```

- **The backup job deletes old backups itself.** After each backup it keeps the newest verified backup of each of the last `backup.retention.keepDaily` days and `keepWeekly` weeks and deletes the rest. `maxAgeHours` is a safety limit: the job deletes nothing unless its newest verified backup is newer than that.
- **Size it for the backups you keep.** With the defaults and a daily schedule that is up to 11 dumps; nothing is deleted until backups exist on `keepDaily` different days. For a volume set the chart created, each run logs `Volume usage: N MiB of N GiB` and warns from 80%. A full volume refuses the write, and the backup fails without leaving a partial dump. To grow an existing volume, run `cpln volumeset expand RELEASE_NAME-mongo-dumps --gvc GVC_NAME --location LOCATION --new-size 20`, and set `backup.volume.capacity` to the same number: the value alone only sizes a new volume.
- **The volume set outlives the release.** With `backup.volume.keepOnUninstall: true` (the default), `cpln helm uninstall` leaves `RELEASE_NAME-mongo-dumps` in the GVC, and it is billed until you delete it: `cpln volumeset delete RELEASE_NAME-mongo-dumps --gvc GVC_NAME`.
- **Reuse a volume set with `backup.volume.existingVolumeset`.** The chart then creates none and mounts the one you name. Use it to install again after an uninstall (an install under the same release name fails while the kept volume set exists, unless you set this), and to restore another release's backups into a new one (see [Restoring a Backup](#restoring-a-backup)). A release never deletes a volume set it mounts this way.
- **A bucket is the safer place for production backups.** Deleting the GVC deletes the volume set and every dump on it, the volume takes no snapshots, and nothing stops a job that mounts it from deleting dumps. In a GVC with several locations each location has its own volume. A BYOK location needs shared storage set up before it can hold a shared volume set.

### AWS S3

1. Create your bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.
2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `backup.aws.cloudAccountName` to its name.
3. Create a new IAM policy with the following JSON (replace `YOUR_BUCKET_NAME`) and set `backup.aws.policyName` to match:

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

Only this policy is attached to the backup identity. A policy written for 1.4.0 or earlier may lack some of these actions: bring it to this list before upgrading.

### GCS

1. Create your bucket. Set `backup.gcp.bucket` to its name.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the GCP project holding the bucket, granting its service account the **Storage Admin** role, and set `backup.gcp.cloudAccountName` to its name. The template binds `roles/storage.objectAdmin` on exactly that bucket.

### Backup retention

With `backup.provider: volume` the backup job prunes old backups itself (see above); the rest of this section is for buckets. On a bucket the backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy with its manifest next to it (the same prefix, so one rule covers both), so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too.

The rules below use the default prefix `mongodb/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"mongodb/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["mongodb/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["mongodb/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

## Connecting

MongoDB is reachable inside the GVC at:

```
RELEASE_NAME-mongo.GVC_NAME.cpln.local:27017
```

The user lives in the `admin` database, so connection strings must carry `authSource=admin`:

```
mongodb://USERNAME:PASSWORD@RELEASE_NAME-mongo.GVC_NAME.cpln.local:27017/DATABASE?authSource=admin
```

A password with `@`, `:`, `/`, `?`, `#` or `%` must be percent-encoded in a connection string. The backup and restore jobs need no encoding.

## Restoring a Backup

### With the restore job

The release has a suspended job, `RELEASE_NAME-db-restore`, whenever backups are on. It replays a verified backup into this release's database. Start it, then read its result and log:

```bash
cpln workload cron start RELEASE_NAME-db-restore --gvc GVC_NAME --location LOCATION

cpln workload cron get RELEASE_NAME-db-restore --gvc GVC_NAME

cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-db-restore"}' --since 15m
```

The job picks the newest backup that has a manifest, reads it in full and compares its size and checksum with the manifest, and only then replays it with `mongorestore`. The run is `Successful` and the log ends with `RESTORE COMPLETE` when every document and index was restored; otherwise the last line is `RESTORE FAILED:` with the reason.

- **It restores into an empty server.** If any database other than `admin`, `config` and `local` already holds a collection, the job refuses. Restore into a new release, or drop those databases first.
- **Databases come back under the names they had.** Use the same `database` value in a new release's secret.
- **Users and roles are not restored.** The job leaves the `admin` database as the release has it: the release keeps its own user and password, and users you created with `createUser` must be created again.
- **A backup restores into the same MongoDB release series or a newer one** (an 8.3 backup into 9.0, not the reverse).
- **The job connects like any other workload.** With `internalAccess.type: workload-list`, add `//gvc/GVC_NAME/workload/RELEASE_NAME-db-restore` to `internalAccess.workloads`; with `none` it cannot connect.

Add `--env NAME=VALUE` to the `cron start` command to change what is restored:

| Variable | Use |
|---|---|
| `RESTORE_DUMP` | The backup to restore, by file name (`mongo-2027-01-31T02-00-00Z.archive.gz`). Default: the newest verified backup. |
| `RESTORE_FROM` | Read another release's backups: `OTHER_RELEASE-mongo` on a dump volume set this release mounts, or another `prefix` in the same bucket. |
| `RESTORE_ALLOW_UNVERIFIED` | `true`, together with `RESTORE_DUMP`, restores a backup that has no manifest (taken by an earlier version). It must still be a complete archive. The job never picks a backup without a manifest by itself. |
| `RESTORE_ALLOW_NONEMPTY` | `true` restores into a server that holds collections. Each collection in the backup replaces the collection of the same name; other collections are kept. |

To restore another release's volume backups into a new release, install the new release with `backup.volume.existingVolumeset=OLD_RELEASE-mongo-dumps`, wait until the database is ready, then start its restore job with `--env RESTORE_FROM=OLD_RELEASE-mongo`.

### By hand

Each backup is a standard `mongodump` archive, gzip compressed. Restore a backup that has a manifest. Run the following from a client that can reach both the bucket and the server — a workload inside the GVC, or your own machine with `cpln port-forward RELEASE_NAME-mongo 27017:27017 --gvc GVC_NAME` open and `--host=127.0.0.1` in place of the internal hostname (replace `aws s3 cp` with `gsutil cp` for GCS; a backup on a volume set is restored with the restore job). By default `mongorestore` adds the archive's documents to existing collections and keeps any document whose `_id` already exists; add `--drop` to replace each collection with the backup's contents. Without `--nsExclude`, it also restores the users and roles of the server the backup came from.

```sh
aws s3 cp s3://BUCKET_NAME/PREFIX/BACKUP_FILE.archive.gz - \
  | mongorestore \
      --host=RELEASE_NAME-mongo.GVC_NAME.cpln.local \
      --port=27017 \
      --username=USERNAME \
      --password='PASSWORD' \
      --authenticationDatabase=admin \
      --archive --gzip \
      --nsExclude='admin.*' --nsExclude='config.*'
```

## Important Notes

- **Do not scale past one replica.** Extra replicas are separate, empty instances, not a replica set. Use the `mongodb-cluster` template for a replica set.
- **MongoDB 9.0 needs data at FCV `8.3`.** Read [Upgrading from 1.6.x](#upgrading-from-16x) before you upgrade an existing release.
- **Capacity AI (`capacityAI: true`) restarts the database when you turn it on or off**, like any change to the workload.
- **The dump volume set of `backup.provider: volume` is kept on uninstall and keeps being billed** until you delete it (`backup.volume.keepOnUninstall`).
- **Credentials are read only when the volume is first initialized.** Changing the secret afterwards does not change the user in the database; change it with `changeUserPassword` inside MongoDB, then update the secret so the backup job can still log in.
- **Create the credentials secret before installing** — the workload wedges waiting on a secret that does not exist.
- **Upgrading from 1.1.x or older:** 1.2.0 renamed the workload and volume set (`RELEASE_NAME` → `RELEASE_NAME-mongo` and `RELEASE_NAME-mongo-vs`), so an in-place `helm upgrade` starts the database on a new, empty volume and removes the old one. Install a new release of this version instead, move the data across, then remove the old release.
- **Upgrading from 1.3.x:** delete `config.username` and `config.password` from your values and create the secret instead, using the credentials the database already has. An upgrade that still carries either key is refused at render. If the workload then stays at "transitioning to version …" with "not allowed to reveal the secret" in its deployment status, run `cpln workload force-redeployment RELEASE_NAME-mongo --gvc GVC_NAME` to resume it.
- **Upgrading from 1.4.2 or earlier turns on daily volume snapshots.** Set `volumeset.snapshots.schedule: ""` to keep them off.

## Links

- [MongoDB documentation](https://www.mongodb.com/docs/manual/)
- [MongoDB 9.0 release notes](https://www.mongodb.com/docs/manual/release-notes/9.0/)
- [MongoDB Database Tools](https://www.mongodb.com/docs/database-tools/)
- [Control Plane: Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account)
