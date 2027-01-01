# MongoDB — maintainer briefing

**What it is.** A single-replica MongoDB 9.0 document database on a persistent volume, with optional
scheduled, verified `mongodump` backups to S3, GCS or a shared volume set, and a restore job. Deploys into
an existing GVC.

**Common use cases.** Application document stores, catalogs, event/activity data, and anything with an
evolving schema where a single instance is enough.

## Architecture

| Resource | Notes |
|---|---|
| workload `-mongo` (stateful) | one replica on `27017`, pinned to `minScale: 1, maxScale: 1`; boot wrapper + readiness probe (2.0.0) |
| volumeset `-mongo-vs` | `/data/db`, optional autoscaling; daily snapshots kept 7 d |
| identity + policy | `reveal` on the prerequisite credentials secret only; Cloud Account binding when backups go to a bucket |
| workload `-mongo-backup` (cron, optional) | `mongodump` archive + manifest to S3, GCS or the dump volume set |
| workload `-db-restore` (cron, suspended, with backups) | started on demand with `cpln workload cron start` |
| volumeset `-mongo-dumps` (shared, `backup.provider: volume`) | kept on uninstall by default |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `mongo:9.0.9` | official image; one release series at a time, each after raising the FCV |
| `config.credentialsSecretName` | `my-mongodb-credentials` | **prerequisite** `dictionary` secret (`username`, `password`, `database`) |
| `resources` | `200m`/`256Mi` → `500m`/`512Mi` | |
| `capacityAI` | `false` | `true` also lifts the 4:1 CPU limit of the stateful workload |
| `volumeset.capacity` | `10` | GiB |
| `internalAccess.type` | `same-gvc` | with `workload-list`, the backup and restore workloads must be listed |
| `directLoadBalancer.enabled` | `false` | exposes `27017` on a dedicated LB IP |
| `backup.enabled` / `provider` | `false` / `aws` | `aws`, `gcp` or `volume` |
| `backup.volume.*` | `capacity: 10`, `keepOnUninstall: true`, `existingVolumeset: ""` | `existingVolumeset` mounts another release's dumps |
| `backup.retention.*` | `keepDaily: 7`, `keepWeekly: 4`, `maxAgeHours: 36` | volume provider only; buckets use lifecycle rules |

## What 2.0.0 changed (work item 6113)

- **MongoDB 8.3.18 → 9.0.9.** 9.0 starts only on FCV 8.3 (or 8.0) data. A release installed on 1.6.x is at
  8.3; one upgraded from 1.5.0 or earlier is at 8.2 until the user raises it. Major version because of this
  manual step.
- **Boot guard.** On FCV 8.2 data `mongod` exits 62 before changing anything. The boot wrapper then writes
  `/tmp/mongo-fcv-guard`, repeats `[mongo-guard] REFUSING TO START …` in the log and holds; the readiness
  probe keeps the replica not ready. Fix: upgrade again with `--set image=mongo:8.3.18`, raise the FCV to
  8.3, upgrade without the image.
- **Volume backups + restore job + Capacity AI**, same design as postgres/mysql: backup image
  `mongo-backup:9.0.0` (Database Tools 100.20.1, shared backup library), manifest next to each dump,
  retention in the job for the volume provider, render refusals for bad capacity/retention/`capacityAI`.
- **Restore** refuses a non-empty server and an older target series, skips `admin.*` and `config.*` (users
  and roles are not restored), and ends with `RESTORE COMPLETE … documents=N`.
- **`-mongo-config` secret removed**: bucket and region are plain env values of the backup job. Passwords
  with `@ : / #` now work for backups (credentials go through a config file, not a URI).
- E2E: baseline `2.0.0` (upgrade 1.6.1; 1.5.0 refused then pinned to 8.3.18; 1.0.0 known issue; `volume`
  variant with Capacity AI at `minCpu: 50m`), checks `server-version-and-fcv-9`, `fcv-guard-holds`.

## Troubleshooting traps

- **"Not ready after the upgrade to 2.0.0"** is the FCV guard until proven otherwise:
  `cpln logs '{gvc="GVC", workload="RELEASE-mongo"} |= "mongo-guard"'`.
- **The fix upgrade is slow to roll out.** The platform replaces a never-ready stateful replica only after
  its startup window (10 s + 30 × 10 s) plus about 2.5 minutes, so the 8.3 replica appears up to ~8 minutes
  after the held one was created. Restarting the container does not shorten it; nothing is wrong.
- **Rollback limits.** 9.0.9 at FCV 8.3 can go back to 1.6.x (8.3.18); after FCV 9.0 it cannot (exit 62).
- **Upgrading from 1.1.x or older loses the data** (1.2.0 renamed the workload and volume set). Ruling
  2026-10-26: no chart fix; the README says to install a new release and move the data.
- **Upgrade from 1.3.x can stall** on "not allowed to reveal the secret" (platform race);
  `cpln workload force-redeployment` resumes it (ruling 2026-11-25).
- **A missing prerequisite secret wedges the deployment silently**: zero log lines; read
  `status.versions[].message` from `cpln workload get-deployments RELEASE-mongo`.
- **Credentials are applied only on first startup**; changing the secret later does not change the user.
- **Do not scale it**: more replicas are isolated instances. Use `mongodb-cluster` for a replica set.
- **The kept dump volume set blocks a same-name reinstall** unless `backup.volume.existingVolumeset` names it,
  and it is billed until deleted.
- `mongodb-cluster` and 1.x keep `mongo-backup:8.0.1`; 9.0.0 is for this template's 2.x.
