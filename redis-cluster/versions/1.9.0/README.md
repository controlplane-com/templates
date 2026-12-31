## Redis Cluster App

This app creates a Redis Cluster with at least 6 nodes on Control Plane Platform.

### Architecture

- **Stateful Redis workload** — `replicas` nodes forming a Redis Cluster, sharded across masters with one replica each.
- **Volume set** — per-node persistence.
- **Secrets** — the cluster configuration and the startup/bootstrap script, plus an auth secret created only when an inline `redis.password` is set (a password from your own secret is read from that secret instead).
- **Identity and policy** — `reveal` on this template's secrets (and on your password secret when you use one), and cloud storage access when backups are on.
- **Backup cron workload** *(optional)* — a scheduled backup to S3 or GCS.

This template does not create a GVC.

### Prerequisites

None for a default install, which runs without a password.

To protect the cluster with a password (recommended), create a dictionary secret holding it **before** you install, then point `redis.auth.fromSecret` at it:

```bash
cpln secret create-dictionary --name my-redis-cluster-auth --entry password=$(openssl rand -hex 24)
```

The key defaults to `password` (`redis.auth.fromSecret.passwordKey`). Use a password without spaces or quotes.
If the secret is missing, the nodes never start and `cpln logs` shows nothing; the reason is in `status.versions[].message` of `cpln workload get-deployments RELEASE_NAME-redis-cluster --gvc GVC_NAME -o yaml`.

Backups need a bucket and a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) before they can be enabled — see [Backing Up](#backing-up).

### Configuration

**Engine** — which server the cluster nodes run. `redis` is the default and changes nothing:

```yaml
engine: redis                     # redis | valkey
valkeyImage: valkey/valkey:8.1.13  # used for every node when engine is valkey; `image` is then ignored
```

See [Engine: Redis or Valkey](#engine-redis-or-valkey) for what changes and what does not.

**Image** — the Redis image used by the cluster nodes, when `engine` is `redis`:

```yaml
# Redis image for the cluster nodes. Exact patch, so a restart never changes the server version.
image: docker.io/redis:8.12.2
```

Until 1.5.0 this was hardcoded in the chart, so pinning or upgrading Redis meant forking the template.


**Replicas and resources** — minimum of 6 replicas required for a valid cluster (3 primaries + 3 replicas):
```yaml
replicas: 6
port: 6379
cpu: 200m
memory: 250Mi
```

**Authentication** — off by default. Turn it on with ONE of the two options; the secret is the recommended one:
```yaml
redis:
  auth:
    fromSecret:
      enabled: false
      name: ""                    # e.g. my-redis-cluster-auth; create it before install (see Prerequisites)
      passwordKey: password       # the secret key that holds the password
  # Less secure: an inline password, stored in plain text in the Helm release.
  # password: "change-me-redis-cluster-password"
```

With the secret, the password reaches the nodes only through an environment variable resolved at start; it is never written into a rendered file or the release. Setting both options at once is refused at install.

When connecting to a password-protected cluster, pass the `-a` flag:
```
redis-cli -c -h {workload-name} -p 6379 -a {password} set mykey "test"
```

**Internal access** — controls which workloads can reach the cluster:
```yaml
internalAccess:
  type: same-gvc  # options: none, same-gvc, same-org, workload-list
  workloads:      # required when type is workload-list
    # - //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

**Backup** — set `backup.enabled` to `true` to enable scheduled backups to AWS S3 or GCS:
```yaml
backup:
  enabled: true
  schedule: "0 2 * * *"
  provider: aws  # Options: aws or gcp
```

**Volume storage** — configure initial capacity and optional autoscaling:
```yaml
volumeset:
  capacity: 10         # initial capacity in GiB (minimum 10)
  autoscaling:
    enabled: false
    maxCapacity: 100   # GiB ceiling
    minFreePercentage: 10
    scalingFactor: 1.2
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Engine: Redis or Valkey

Set `engine: valkey` to run every cluster node on [Valkey](https://valkey.io/) instead of Redis.
Valkey is the BSD-3-Clause fork of Redis 7.2, stewarded by the Linux Foundation. It has no paid
edition, so nothing in it is feature-gated.

**Nothing else in this template changes.** The Valkey image ships `redis-server`, `redis-cli`,
`redis-sentinel`, `redis-benchmark`, `redis-check-rdb` and `redis-check-aof` compatibility
symlinks, so the cluster bootstrap script, the config directives, the readiness probe and the
backup job all run unmodified. Sharding, `MOVED` redirects, `cluster-announce-hostname`, password
authentication, replica counts, backups and firewall behaviour are identical on both engines.

```yaml
engine: valkey
valkeyImage: valkey/valkey:8.1.13
```

| | `engine: redis` (default) | `engine: valkey` |
|---|---|---|
| Image knob read | `image` | `valkeyImage` |
| Default | `docker.io/redis:8.12.2` | `valkey/valkey:8.1.13` |
| License | RSALv2 / SSPLv1 / AGPLv3, your choice | BSD-3-Clause |
| `INFO server` reports | `redis_version:8.12.2` | `server_name:valkey`, `valkey_version:8.1.13`, and `redis_version:7.2.4` for client compatibility |

Notes that matter in practice:

- **Pick the engine at install time.** Switching an existing release is not supported — see Important Notes.
- **Use the Debian-based Valkey tags.** The `-alpine` tags have no `bash`, and the cluster start script and the readiness probe both require it.
- **`valkeyImage` wins whenever `engine` is `valkey`** — `image` is ignored entirely, so a Redis tag left in `image` has no effect.
- **The marketplace card still shows the Redis version.** A chart's `appVersion` is a constant and cannot follow a values knob.
- **Do not enable `dual-channel-replication-enabled`** on Valkey; a known upstream defect confuses replica accounting.

### Accessing redis-cluster

Workloads are allowed to access Redis Cluster based on the `firewallConfig` you specify. You can learn more about it in our [documentation](https://docs.controlplane.com/reference/workload#internal).

Important: To access workloads listening on a TCP port, the client workload must be in the same GVC. Thus, the Redis cluster is accessible to clients running within the same GVC.

#### Option 1:

Syntax: <WORKLOAD_NAME>.<GVC_NAME>.cpln.local

```
redis-cli -c -h {workload-name}.{gvc}.cpln.local -p 6379 set mykey "test"
redis-cli -c -h {workload-name}.{gvc}.cpln.local -p 6379 get mykey
```

#### Option 2: (By replica)

Syntax: <REPLICA_NAME>.<WORKLOAD_NAME>

```
redis-cli -c -h {workload-name}-0.{workload-name} -p 6379 set mykey "test"
redis-cli -c -h {workload-name}-1.{workload-name} -p 6379 get mykey
redis-cli -c -h {workload-name}-2.{workload-name} -p 6379 get mykey
redis-cli -c -h {workload-name}-3.{workload-name} -p 6379 get mykey
redis-cli -c -h {workload-name}-4.{workload-name} -p 6379 get mykey
redis-cli -c -h {workload-name}-5.{workload-name} -p 6379 get mykey
```

## Backing Up

Set your desired backup schedule in the values file and configure your AWS S3 or GCS bucket. You can also set a prefix where your backups will be stored in the bucket. The backup job produces one `.rdb.gz` file per primary shard.

### AWS S3


<b>Upgrading from 1.4.3:</b> this version removes <code>aws::ReadOnlyAccess</code> from the backup identity.
That managed policy granted read access to every bucket in your AWS account and contained no write actions,
so it was never carrying the backup itself — but it <i>was</i> silently supplying any read action your
bucket-scoped policy happened to omit. <b>Update your IAM policy to the full action list in this section before
upgrading</b>; if it already matches, no action is needed. Nothing else changes.


For the cron job to have access to an S3 bucket, ensure the following prerequisites are completed in your AWS account before installing:

1. Create your bucket. Update the value `bucket` to include its name and `region` to include its region.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Update the value `cloudAccountName`.

3. Create a new AWS IAM policy with the following JSON (replace `YOUR_BUCKET_NAME`):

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

4. Set `policyName` to match the policy created in step 3.

### GCS

For the cron job to have access to a GCS bucket, ensure the following prerequisites are completed in your GCP account before installing:

1. Create your bucket. Update the value `bucket` to include its name.

2. If you do not have a Cloud Account set up, refer to the docs to [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Update the value `cloudAccountName`.

**Important**: You must add the `Storage Admin` role to the created GCP service account.

### Backup retention

The backup job only uploads; it never deletes old backups. To keep a fixed window, add a lifecycle rule on the bucket that expires objects under the backup prefix. Each backup is a complete, standalone copy, so expiring old ones never affects restoring a newer one. Set the window to at least your retention plus one backup interval, and note that an age rule keeps no minimum: if backups stop running, the last ones expire too. In cluster mode one backup is the set of `redis-<timestamp>-node-<i>.rdb.gz` files sharing a timestamp; they are written seconds apart and expire together.

The rules below use the default prefix `redis-cluster/backups/`; change it if you changed `backup.<provider>.prefix`.

**AWS S3.** `put-bucket-lifecycle-configuration` **replaces every existing rule on the bucket**, so check for existing rules first and add them to the file:

```bash
aws s3api get-bucket-lifecycle-configuration --bucket BUCKET_NAME
cat > lifecycle.json <<'EOF'
{"Rules":[{"ID":"expire-db-backups","Filter":{"Prefix":"redis-cluster/backups/"},"Status":"Enabled",
  "Expiration":{"Days":30},"NoncurrentVersionExpiration":{"NoncurrentDays":1}}]}
EOF
aws s3api put-bucket-lifecycle-configuration --bucket BUCKET_NAME --lifecycle-configuration file://lifecycle.json
```

**Google Cloud Storage.** `--lifecycle-file` also **replaces the bucket's existing rules**; check with `gcloud storage buckets describe gs://BUCKET_NAME --format='json(lifecycle_config)'` first:

```bash
cat > lifecycle.json <<'EOF'
{"rule":[
  {"action":{"type":"Delete"},"condition":{"age":30,"matchesPrefix":["redis-cluster/backups/"]}},
  {"action":{"type":"Delete"},"condition":{"daysSinceNoncurrentTime":1,"isLive":false,"matchesPrefix":["redis-cluster/backups/"]}}]}
EOF
gcloud storage buckets update gs://BUCKET_NAME --lifecycle-file=lifecycle.json
```

Lifecycle rules run in the background; objects are removed within about a day of reaching the age. The `Noncurrent` parts matter only on a versioned bucket, where expiry otherwise just adds a delete marker.

### Restoring a Backup

Each primary shard produces its own backup file (`redis-<timestamp>-node-0.rdb.gz`, etc.), a standard gzipped RDB file taken with `redis-cli --rdb`.

**There is no verified procedure for restoring one of these files into a running node of this template.** Copying the decompressed file to `/data/dump.rdb` on the node and restarting it does nothing: the chart runs with `appendonly yes`, and when both AOF and RDB persistence are enabled Redis rebuilds the dataset from the AOF at startup and ignores `dump.rdb`. Note also that `redis-cli --rdb FILE` *downloads* an RDB from a server; it does not load one.

RDB files are portable. The upstream-documented way to read one is to start a standalone Redis or Valkey server with AOF disabled and the decompressed file in place as its `dump.rdb` — for example on a local machine with Docker — and from there inspect the data or replay the keys into your cluster with your own tooling, letting the cluster route each key to its shard. Loading a file into this template's nodes in place has not been tested; if you need that path, rehearse it on a throwaway release before relying on it.

### Supported External Services
- [Redis Documentation](https://redis.io/docs/)
- [Redis Cluster Documentation](https://redis.io/docs/latest/operate/oss_and_stack/management/scaling/)

### Important Notes

- **`ready` means the node answers, not that the cluster exists.** The readiness probe asks the local server for a `PONG`; it cannot also require `cluster_state:ok`, because the cluster is not created until every node is up — a probe that waited for it would deadlock the ordered rollout. So during first boot a node can report ready with no cluster yet, for up to about a minute while creation retries. Check `CLUSTER INFO`, not the workload's ready flag, to know the cluster is formed.
- **A transient DNS blip during first-boot no longer restarts the node.** Cluster creation re-resolves every peer hostname, and a name that answered moments earlier can briefly stop resolving. That used to kill the container and was measured costing 7 restarts and ~20 minutes on a default install. It now retries in place, and still fails loudly if creation genuinely cannot succeed.
- **Changing `port` also moves the cluster bus.** Redis derives the bus as `port + 10000` and this template declares both, so a custom `port` needs no extra configuration — but any firewall or client expecting `16379` must move with it.
- **`replicas` is effectively pinned at 6.** Redis Cluster needs three masters for quorum and this template pairs each with a replica, so fewer will not form a cluster. Raising it does not work either: the platform caps replica-direct workloads at 6 by a built-in org quota, and `replicas: 8` is rejected at apply with `exceed the autoscaling.maxScale of 6 (quota: replicas-per-replica-direct-workload)`. Treat 6 as the only supported value.
- **Authentication is off by default**, so anything `internalAccess` admits has full access. Turn it on with `redis.auth.fromSecret` (recommended) or an inline `redis.password`.
- **A changed password secret takes effect only after a forced redeployment**: update the secret, then run `cpln workload force-redeployment RELEASE_NAME-redis-cluster --gvc GVC_NAME`. Nodes restart one at a time, and a node on the new password cannot replicate from a node still on the old one until the rollout completes, so plan a maintenance window. The backup job reads the secret on its next run.
- **Your client must speak the Redis Cluster protocol.** A plain client pointed at one node receives `MOVED` redirects it will not follow — the most common cause of "it does not work" here.
- **This is not interchangeable with the `redis` template.** That one is primary/replica with Sentinel and a single write endpoint; this one shards the keyspace. Moving between them is a data migration.
- **The engine is chosen at install, not switched later.** Valkey cannot read the files Redis 8 writes: a switched node exits with `Can't handle RDB format version 17`, which `cpln logs` shows for that node, followed by the start script's `FATAL: redis-server exited` line. Migrate with dump/restore or replication instead.
- **The cluster bus (`port` + 10000) is not authenticated.** Redis 8.12 refuses to start a cluster node without TLS on the bus unless told otherwise, and this chart tells it to. A password protects clients only: any workload that `internalAccess` admits can join the cluster over the bus, so keep `internalAccess` to the workloads that need Redis.
- **The Redis 8 data modules are not loaded.** The image bundles JSON, Search, Time Series and Bloom, but the chart starts `redis-server` directly, so their commands (`JSON.SET`, `FT.SEARCH`, `TS.ADD`, `BF.ADD`) are refused as unknown.
- **The default `250Mi` per node is a floor, not a recommendation.** A cache left at the default will begin evicting almost immediately under real load.
- **Upgrading from 1.8.x or earlier moves the nodes from Redis 7.2 to Redis 8.12.2.** The nodes restart one at a time and load their data in place, and the cluster keeps serving; a master's restart fails its shard over to the replica. The move is one-way: a 7.2 image cannot load data Redis 8 has written, so a `helm rollback` to 1.8.x leaves the restarted nodes crash-looping. Take a volume snapshot first if you want a way back, or keep `image: docker.io/redis:7.2` in your values to stay on 7.2.
- **A stopping node shuts down cleanly and hands its shard to its replica.** The start script runs as the container's main process, so the platform's stop signal reaches the server: it flushes its append-only file and exits, and its replica takes over its slots. Until the restarted node is back, its own hostname does not resolve, so a client connected to that node, or redirected to it, gets connection errors and should retry through another node. Nodes on 1.8.x and older ignore the stop signal and are stopped only at the end of the 90-second grace period, keeping their slots until then, so the upgrade from 1.8.x is slower per node than later restarts.
- **A node that cannot start says why in `cpln logs`.** The server's own output goes to the container log, and the start script ends with `FATAL: redis-server exited with status N` when the server exits before accepting connections.
- **Do not `helm upgrade` from 1.2.x or older.** Those versions cannot start a node on the `redis:7.2` image they use, and 1.3.0 renamed the workload and its resources (`RELEASE_NAME` → `RELEASE_NAME-redis-cluster`), so an in-place upgrade does not carry the data. Install a new release of this version and move the data across.
- **Upgrading from 1.7.0 or earlier turns on daily volume snapshots, and uninstalling now takes a final snapshot.** Earlier versions took no volume snapshots at all. Set `volumeset.snapshots.schedule: ""` to keep scheduled ones off.
- **The cloud identity no longer attaches the `cpln-connector` AWS policy.** Only your own bucket-scoped policy is attached; it is all the workload needs. No action is needed on upgrade.

### Links

- [Redis Cluster specification](https://redis.io/docs/latest/operate/oss_and_stack/reference/cluster-spec/)
- [Redis documentation](https://redis.io/docs/latest/)
- [Valkey documentation](https://valkey.io/topics/)
- [Valkey cluster tutorial](https://valkey.io/topics/cluster-tutorial/)
- [Migrating from Redis to Valkey](https://valkey.io/topics/migration/)
