# MongoDB — maintainer briefing

**What it is.** A single-replica MongoDB document database on a persistent volume, with optional scheduled
`mongodump` backups to S3 or GCS. Deploys into an existing GVC.

**Common use cases.** Application document stores, catalogs, event/activity data, and anything with an
evolving schema where a single instance is enough.

## Architecture

| Resource | Notes |
|---|---|
| workload `-mongo` (stateful) | one replica on `27017`, autoscaling pinned to `minScale: 1, maxScale: 1` |
| volumeset `-mongo-vs` | `/data/db`, optional autoscaling; daily snapshots kept 7 d from 1.5.0 (none were ever taken through 1.4.2) |
| secret `-mongo-config` *(optional)* | backup bucket and region only; created when `backup.enabled` |
| identity + policy | `reveal` on the prerequisite credentials secret, plus the backup config secret and Cloud Account binding when backups are on |
| workload `-mongodb-backup` (cron, optional) | `mongodump` to S3 or GCS |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `mongo:8.3.18` | official image; move one release series at a time (8.2 → 8.3 → 9.0) after setting the FCV |
| `config.credentialsSecretName` | `my-mongodb-credentials` | **prerequisite** `dictionary` secret (1.4.0+) |
| `resources` | `200m`/`256Mi` → `500m`/`512Mi` | |
| `volumeset.capacity` | `10` | GiB |
| `internalAccess.type` | `same-gvc` | |
| `directLoadBalancer.enabled` | `false` | exposes `27017` on a dedicated LB IP |
| `backup.enabled` | `false` | `aws` or `gcp` |

## Troubleshooting traps

- **Upgrading from 1.1.x or older loses the data.** 1.2.0 renamed the workload and volume set (`{release}` → `{release}-mongo` / `-mongo-vs`), so `helm upgrade` starts on an empty volume and removes the old one. Proven by the e2e CI (5161). Maintainer ruling 2026-10-26: keep today's names, no chart fix; the README tells users to install a new release and move the data. No customer has been seen upgrading these.

- **Do not scale it.** Autoscaling is pinned to one replica; more replicas are isolated instances, not a
  replica set. Use `mongodb-cluster` for a real replica set.
- **Credentials are a prerequisite secret from 1.4.0** — `username`, `password`, `database`. An upgrade still
  carrying `config.username`/`config.password` is refused at render. They are applied only on first startup,
  when the data directory is empty, so changing the secret later does not change the database.
- **A missing prerequisite secret wedges the deployment silently** — `cpln logs` returns **zero** lines. Read
  `status.versions[].message` from `cpln workload get-deployments RELEASE_NAME-mongo`. Note the workload is
  `-mongo`, not `-mongodb`; the README named the wrong one until it was fixed in place.
- **`appVersion` said `6` until 1.4.1** while the image was `mongo:8.2.3`, so the marketplace displayed a
  MongoDB 8 template as v6.

1.4.2 declares the fields the API backfills on the mongo workload(s) (`autoscaling.maxConcurrency: 0`, `scaleToZeroDelay: 300`, `target: 95`, `defaultOptions.timeoutSeconds: 5`), found by drift-diff on a template bundling 1.4.1. Its e2e drift check blocks (`driftBlocks: true`). Nothing about how it runs changes.

## What 1.5.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). 1.4.2 and earlier rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`mongo.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply.
- E2E baseline `1.5.0` added (upgrade from 1.4.2).
- **1.5.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.
- **Upgrade from 1.3.x can stall (platform race, also in 1.4.x):** moving onto the credential secrets with the reveal policy granted in the same apply can leave the workload paused on "not allowed to reveal the secret"; `cpln workload force-redeployment` resumes it. README upgrade note; the E2E 1.3.2 row is a knownIssue (ruling 2026-11-25).

## What 1.6.0 changed

- **MongoDB 8.2.3 → 8.3.18.** 8.2 went end of life 2026-07-31; 8.3 (Community/EA) is supported to 2029-10-31 (MongoDB lifecycle table; only Atlas auto-upgrade drops 8.3 in 2026-10). 8.3.18 carries the fixes 8.2.3 lacks, incl. CVE-2026-9740 (pre-auth stack overflow, 8.7), CVE-2026-13074 (pre-auth DoS), CVE-2026-13059 (RBAC bypass) and CVE-2026-118383 (pre-auth UAF, 9.5).
- **Why 8.3 and not 9.0.** 9.0 accepts only 8.3 or 8.0 data at FCV 8.3/8.0, so an 8.2 user needs 8.2 → 8.3 → FCV → 9.0; doing both binary steps in one chart means automating an irreversible FCV change on a stateful single replica. 8.3 is one supported step from 8.2 and starts on FCV 8.2 data. The backup image's Database Tools 100.17.0 supports 8.3 but not 9.0 (that needs 100.18+), so 9.0 also needs a backup-image rebuild first.
- **Upgrade from 1.5.0 is manual for the FCV.** `helm upgrade` restarts on 8.3.18 with FCV still 8.2 (proven: upgrading back to 1.5.0 then works). The user raises FCV to 8.3 with `setFeatureCompatibilityVersion` (README "Upgrading from 1.5.0"); after that 1.5.0 exits with code 62 on the data and upgrading to 1.6.0 again recovers it (proven). A fresh 1.6.0 install starts at FCV 8.3. A future 9.0 chart requires FCV 8.3.
- E2E: baseline `1.6.0`, check `server-version-and-fcv` (fresh: 8.3.18 + FCV 8.3; upgrade: FCV 8.2, then the README step raises it to 8.3).
- **`backup.schedule` is quoted (#5588).** Through 1.5.0 it rendered unquoted, so a schedule starting with `*` (`*/5 * * * *`) failed at render with a YAML error; 1.6.0 renders it quoted.

## 1.6.1 (2026-12-29, work item 6103)

Image-only patch from 1.6.0: backup image `mongo-backup 8.0.1`, rebuilt on current Debian packages (CVE-2026-111497, Brotli, on CISA's known-exploited list). Same backup script; no value or template changes; upgrades in place.
