# MinIO

MinIO is a high-performance, S3-compatible object storage server. This template deploys it in
distributed mode, running [Silo](https://github.com/pgsty/silo), the maintained open-source fork of
MinIO (MinIO no longer publishes a public image), with erasure coding, spreading every object across all replicas so the cluster
keeps serving reads and writes while nodes are down.

## Architecture

- **MinIO workload** (`{release}-minio`, stateful) — `replicas` nodes forming one erasure-coded
  pool. S3 API on port 9000, web console on port 9001.
- **Volume set** (`{release}-minio-vs`) — one `ext4` general-purpose SSD volume per replica mounted
  at `/data`, snapshotted daily, with a final snapshot on deletion and 7-day retention.
- **Startup secret** (`{release}-minio-startup`) — the boot script each node runs; it derives the
  peer list from the replica index and `CPLN_LOCATION`.
- **Identity and policy** — `reveal` on exactly two secrets: the startup script and your
  credentials secret.

Per-replica addressing (`replicaDirect`) is enabled so each node reaches its peers at a stable
`replica-{index}` address. This chart creates no credential of its own: the MinIO root user and
password are a secret you create yourself.

## Prerequisites

1. **A root credentials secret — create it BEFORE installing.** A `dictionary` secret with exactly
   the keys `username` and `password`. These become `MINIO_ROOT_USER` and `MINIO_ROOT_PASSWORD` —
   the S3 access key and secret key every client will use.

   ```bash
   cpln secret create-dictionary --name my-minio-credentials \
     --entry username=minioadmin \
     --entry password="$(openssl rand -hex 24)"
   ```

   Then set `admin.credentialsSecretName` to that name. Read it back later with
   `cpln secret reveal my-minio-credentials -o yaml` — the `-o yaml` is required, as the plain
   command prints only a summary table. MinIO requires a username of at least 3 characters and a
   password of at least 8.

   **If the secret does not exist at install time the deployment wedges silently.** `cpln logs`
   returns zero lines — the container never starts, so there is nothing to log. The only diagnostic
   is `status.versions[].message` in
   `cpln workload get-deployments {release}-minio --gvc {gvc} -o yaml` (note **`get-deployments`** —
   plain `cpln workload get` has no `versions` key). Create the secret and it recovers on its own in
   6–8.5 minutes, or clear it immediately with
   `cpln workload force-redeployment {release}-minio --gvc {gvc}` (~90 s).

2. **Replica quota (only above 6 replicas)** — the workload uses per-replica addressing, so the
   quota that applies is `replicas-per-replica-direct-workload`, **6** by default. The default
   `replicas: 6` fits it. For more replicas, check your org's limit with
   `cpln quota get --max 0 | grep replicas-per-replica-direct-workload` and request an increase first.

## Configuration

### Server and sizing

```yaml
image: pgsty/silo:RELEASE.2026-10-18T00-00-00Z # Silo, the maintained AGPL fork of MinIO; MinIO no longer publishes a public image

replicas: 6 # Must be at least 4 and an even number

resources: # Defaults are set for minimal production usage
  minCpu: 1
  minMemory: 2Gi
  maxCpu: 2
  maxMemory: 4Gi
```

### Root credentials

```yaml
admin:
  # REQUIRED PREREQUISITE SECRET — CREATE IT BEFORE YOU INSTALL.
  # A `dictionary` secret holding exactly two keys: `username` and `password`.
  # These are the MinIO root credentials, i.e. the S3 access key and secret key
  # every client and every other template will use. If the secret does not exist
  # at install time the deployment WEDGES silently — `cpln logs` returns nothing
  # at all. See Prerequisites in the README for the exact
  # `cpln secret create-dictionary` command.
  credentialsSecretName: my-minio-credentials
```

### Storage

```yaml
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

`capacity` is per replica, so usable space is roughly `replicas × capacity ÷ 2` after erasure-coding
parity.

The snapshot schedule is a 5-field cron in UTC with a single fixed minute: the platform takes
snapshots at most hourly, and the chart refuses a more frequent schedule at render. Each run
snapshots every replica's volume. Deleting the volume set (uninstall) takes a final snapshot whatever
the schedule.

### Network access

```yaml
internalAccess: # Sets the internal firewall scope - if set to none, replicas will not be able to reach each other
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads:  # Note: can only be used if type is same-gvc or workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

## Replica count

`replicas` must be **an even number, minimum 4**, and 6 or more is recommended for production.
MinIO stripes each object with data and parity blocks across all nodes in the pool, so the replica
count sets both the usable capacity ratio and how many nodes may be lost while writes continue.
Choose it before installing — see Important Notes on why it is not an online knob.

## Connecting

| What | Where |
|---|---|
| S3 API | `{release}-minio.{gvc}.cpln.local:9000` (the short name `{release}-minio` also resolves in-GVC) |
| Web console | port 9001 on the same host — `cpln port-forward {release}-minio 9001:9001 --gvc {gvc}`, then open `http://localhost:9001` |
| Individual node | `replica-{index}.{release}-minio.{location}.{gvc}.cpln.local` |
| Credentials | the `dictionary` secret named by `admin.credentialsSecretName` — `cpln secret reveal <name> -o yaml` |

Internal only — this template exposes no public endpoint. From another workload in the GVC, using
the MinIO client:

```sh
mc alias set minio http://{release}-minio:9000 USERNAME PASSWORD
```

Other templates in this catalog that back up to MinIO take the same two values as their access key
and secret key.

## Upgrading from 1.5.x

1.6.0 turns on daily volume snapshots. Earlier versions kept snapshots for 7 days but never scheduled
any, so none were taken. Upgrade with the values you already use; set
`volumeset.snapshots.schedule: ""` to keep them off.

## Upgrading from 1.4.x

1.5.0 adds readiness and liveness probes and starts every node at once instead of one after another.
Upgrade with the values you already use: the workload and its volumes are kept, and so are your
objects. The upgrade restarts the nodes one at a time, about two minutes each, and the pool keeps
serving reads and writes throughout.

## Upgrading from 1.3.x

MinIO's own images are no longer publicly pullable (Docker Hub removed them, and quay.io now refuses
anonymous pulls), so a 1.3.x node that restarts on a new host cannot start again. 1.4.0 runs Silo
instead: same S3 API, same `MINIO_*` settings and the same on-disk data format, so your objects,
buckets and credentials carry over. Upgrade with the values you already use.

**Plan the upgrade as a maintenance window.** Nodes switch to Silo one at a time, and a Silo node does
not join a pool that still runs mostly MinIO nodes: until about half the nodes run Silo, a share of S3
reads and writes fail. Pause writers, or make sure clients retry, until every node is ready. Once the
rollout finishes, do not return to 1.3.x.

If you set your own `image`, the chart still works with it: it starts whichever of `silo` or `minio`
the image contains.

## Important Notes

- **The credentials secret must exist before you install.** Without it the workload wedges with no
  log output at all; see Prerequisites for the one diagnostic that shows it.
- **Rotating the root credentials takes about 11 minutes of split state — plan it as a maintenance
  window.** MinIO reads the root credentials on every start and they are per-node environment, so the
  rollout restarts one replica at a time. Measured mid-rollout over service DNS: the
  new credential succeeded 15 times and failed auth 5 times, while the old one failed all 20 — so
  clients see intermittent failures with **both** keys until every replica has cycled. It does
  converge cleanly, and no re-encryption of internal IAM data is needed.
- **`cpln secret update` cannot rotate it** — that command only edits a secret's description and
  tags. Update the value with `cpln apply -f <secret.yaml>`, then `cpln workload force-redeployment
  <release>-minio --gvc <gvc>` to apply it. Update every client and every other template configured
  with these keys in the same window.
- **Treat `replicas` as fixed at install time.** MinIO grows by adding server pools, which this
  template does not model; changing the value rewrites every node's peer list for the existing pool.
- **Do not set `internalAccess.type: none`.** Replicas discover and reach each other over internal
  GVC traffic, so cutting it off breaks the cluster rather than just isolating it.
- **`helm uninstall` deletes the volume sets**, so stored objects do not survive a reinstall. The
  credentials secret is yours and is left alone.
- **Any change to the workload restarts the nodes one at a time**, about two minutes each, waiting
  for each to pass its readiness check before the next. Clients should retry: a request in flight to
  the node being stopped can fail.
- **Readiness is per node, not per pool.** A node reports ready as soon as its server answers, so it
  can rejoin the pool (a quorum-gated check would stop a cold start). For pool health use
  `/minio/health/cluster` on port 9000, which answers 200 only while the pool has write quorum.
- **Firewall changes take 30–150 seconds to take effect.** After changing `internalAccess`, re-test
  rather than trusting the first response.

## Links

- [Silo documentation](https://silo.pigsty.io/)
- [Silo compatibility with MinIO](https://silo.pigsty.io/compatibility/)
- [Erasure coding](https://silo.pigsty.io/operations/concepts/erasure-coding/)
- [Erasure-coding thresholds](https://silo.pigsty.io/operations/concepts/thresholds/)
- [MinIO Client (`mc`)](https://silo.pigsty.io/reference/minio-mc/)
