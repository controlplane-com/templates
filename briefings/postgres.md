# Postgres — Maintainer Briefing

## What it is

- **One** PostgreSQL 19 server (`postgres:19`, the moving major tag) on one volume set. No replication,
  no failover, pinned to 1 replica. HA is `postgres-highly-available` (still on 18); regions,
  `postgres-multi-location`. PostgreSQL Licence (permissive), nothing to buy or register.
- **The most-consumed chart in the catalog:** about 20 templates bundle it at a pinned version, so none
  picks up 4.0.0 until it deliberately bumps (dependents move in batches, ruling 11-20).

## Use cases

- An app database reached over internal GVC DNS; the bundled datastore of other templates.
- A dev/staging database where minutes of downtime on a restart are acceptable.

## Architecture on cpln

| Resource | Purpose |
|---|---|
| `{release}-postgres` (stateful, 1) | PostgreSQL, port 5432; a major-version boot guard runs before the server |
| `{release}-pg-vs` | `PGDATA` on ext4 SSD; daily snapshots from 4.1.0 (03:00 UTC, kept 7 d) and a final snapshot on delete; **no scheduled snapshots through 4.0.2** (work item 5219) |
| `{release}-pgbouncer` (serverless, optional) | Connection pooler, same secret and identity |
| `{release}-postgres-backup` (cron, optional) | `pg_dumpall` (19 client) gzip to S3/GCS/MinIO; from 4.2.0 verified while streaming (sha256, `gzip -t`, end-of-cluster marker), stored object compared (AWS CRC64NVME, GCS md5, MinIO size), `<dump>.manifest.json` written last |
| `{release}-postgres-backup-cleanup` (cron, optional, 4.2.0) | Retention: GFS over verified backups only; own identity `{release}-pg-cleanup-identity` + policy; S3/MinIO only |
| `{release}-postgres-restore` (cron, suspended, 4.4.0 / 3.6.0) | Present when backups are on; started by hand, replays a verified backup into this release |
| `{release}-postgres-dumps` (shared volume set, 4.4.0 / 3.6.0) | Holds the dumps with `backup.provider: volume`; tagged `helm.sh/resource-policy: keep` by default |
| identity + policy | `reveal` on the credentials (+ MinIO) secret; from 4.2.0 the backup is write + read only (AWS Put/Get/AbortMultipartUpload on the prefix; GCP `objectCreator` + `objectViewer`, was `objectAdmin`); MinIO reveal also in its own policy `{release}-pg-backup-reveal` |

- Readiness: fails while the guard holds, else `pg_isready -h 127.0.0.1` (TCP, so the socket-only
  first-boot server never counts). 15 / 10 / 6 → startup window ≈ 315 s.

## Key knobs (4.0.0)

| Knob | Default | Note |
|---|---|---|
| `image` | `postgres:19` | A 3.x release must pin `postgres:18`; the wizard keeps the installed image on upgrade |
| `config.credentialsSecretName` | `my-postgres-credentials` | REQUIRED dictionary secret: `username`, `password`, `database` |
| `volumeset.capacity` | `10` GiB | `autoscaling.*` off |
| `internalAccess.type` | `same-gvc` | `none` also blocks PgBouncer, the backup job and the restore job |
| `backup.image` | `postgres-backup:19.3.0` (4.4.0; `18.4.0` in 3.6.0) | The 19 client also dumps a server pinned to 17 or 18; 19.1.0 has no verification or cleanup |
| `capacityAI` | `false` | Postgres workload only; on, the 4:1 floor rule no longer applies |
| `backup.provider` | `aws` | `aws`, `gcp`, `minio`, `volume` (4.4.0 / 3.6.0) |
| `backup.volume.capacity` / `keepOnUninstall` / `existingVolumeset` | `10` / `true` / `""` | Dump volume set; `volume` needs retention on with dry run off |
| `backup.retention.enabled` | `false` | Cleanup cron; refused with `gcp` (chart `fail` + wizard rule) |
| `backup.retention.dryRun` | `true` | Logs `KEEP` / `WOULD DELETE` only; set `false` to delete |
| `backup.retention.keepDaily` / `keepWeekly` | `7` / `4` | Newest per UTC day / ISO week; union kept |
| `backup.retention.maxAgeHours` | `36` | Newest verified backup older than this (or none) = delete nothing, exit 1; wizard requires ≥ 24 |
| `backup.retention.aws.policyName` / `.minio.credentialsSecretName` | `""` | Cleaner's own AWS policy / MinIO secret (list, read, delete; no write) |

## Troubleshooting

- **Not ready after upgrade + `[pg-guard] REFUSING TO START` in the logs:** a 3.x release (data on 18)
  was upgraded without a pin. Nothing started, the volume is untouched. Fix: upgrade again with
  `--set image=postgres:18`, no force-redeployment needed. The user keeps the pin in their values
  (no `--reuse-values`). The guard holds rather than crash-looping and repeats the fix every 30 s; the
  readiness-implied startup probe restarts it about every 5 min.
- **Three layers:** wizard (computed migration keeps the 3.x image; `oldSelf` rule warns on a manual
  switch), CLI (NOTES.txt prints the 3.x warning on every run, because `cpln helm` never sets
  `IsUpgrade`), runtime (the guard).
- **18 → 19 in place from 4.3.0:** `majorUpgrade.enabled=true`, wait for `Upgrade to PostgreSQL 19.0 complete`,
  then upgrade again with it off and no image pin. Measured (795 MB, 2M rows, 1 GiB): conversion 9 s, write gap
  88 s (mostly the container swap and image pull), then 83 s for the knob-off restart; data identical. The dump
  and restore into a new release (SAME credentials secret) remains the alternative.
- A 19.1.0 dump replayed into an older 18 server can print harmless `SET` errors.
- **A missing credentials secret wedges silently** (no logs); read `status.versions[].message` via
  `get-deployments`. Rotating the secret after first boot changes nothing: use `ALTER ROLE`.
- Every `helm upgrade` restarts the server (nothing limits a stateful rollout): a planned write outage.
- **Cleanup refused, exit 1:** `REFUSING: STALE` (backups stopped or failing: fix the backup first), `CONFIG`, `INTERNAL` or `UNEXPECTED` (listing error). Nothing is deleted. A short history logs `history shorter than policy, nothing to delete` and exits 0.
- Cleanup only ever deletes objects with a manifest (dump first, then its manifest) plus orphan manifests; manifest-less objects are never touched. It runs one aws CLI call per object, so a first real run over a long history is slow.
- **MinIO: turning backups on in an existing release** used to stall the new cron for ~10 min (an updated policy's `reveal` propagates slowly); 4.2.0 grants it through a separately created policy that applies at once.
- 1.x and 2.x used other
  workload names, so no wizard carry-over is offered from them.

## Status

4.0.0: PostgreSQL 19 default, boot guard, TCP readiness probe, NOTES.txt, wizard image carry-over,
README "Upgrading from 3.x". CI: `fresh-is-19`, `guard-passes`, refused-then-pinned upgrades from
3.4.3 and 3.2.0 (`guard-holds`). Live round passed (fresh, drift, refused + pinned, README migration, AWS backup).
4.0.1: `upgradeHint` (`imageKey`, `consoleField`, `moveHow`, `readme`; yamlOnly) lets a parent chart make the guard's log name its own values path (`postgres.image`), console field and README section; defaults render byte-identical to 4.0.0.
4.0.2: `upgradeHint.pinImage` (default `postgres:{major}`, `{major}` = the data directory's major) is the image the guard tells the user to pin; a parent that runs a pgvector image on this chart sets `pgvector/pgvector:0.8.7-pg{major}`. Defaults render byte-identical to 4.0.1.
4.1.0: volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`postgres.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. Parents pick it up when they bump to 4.1.0.
4.2.0 (and 3.5.0 for the 18 line, backup image `18.3.0`): verified backups with a manifest, narrowed backup credential, optional GFS retention cleanup (S3/MinIO; dry run by default), wizard Retention step with mirrored rules (work item 5829). CI: `dump-end-marker` + a `retention` variant (install, drift, upgrades, uninstall); the job behaviour (backup, short history, over-threshold delete, stale refusal, credential separation on MinIO/AWS/GCP) was proven live, not in CI yet (harness has no S3 endpoint).
4.3.0 (work item 5864): in-place major upgrade. `majorUpgrade.enabled` swaps the container image for `majorUpgrade.image` (`pgautoupgrade/pgautoupgrade:19.0-trixie`, community image, no own build) and lets the guard pass OLDER data to its entrypoint, which runs `pg_upgrade --link`, `ANALYZE` and (with `PGAUTO_REINDEX=no`) no reindex, then serves 19. Readiness passes while `$PGDATA/upgrade_in_progress.lock` exists, so the 315 s startup kill cannot interrupt it. An upgrade interrupted after the conversion (PG_VERSION already 19, no old/ new/) has its lock cleared at the next start; any other leftover state holds (`[pg-upgrade] HOLDING`). Recovery turns the upgrade OFF first (image pinned to 18): the knob-off guard holds on the lock and starts by itself once the user restores `old/` and removes it. Found live: restoring while the knob is on lets the next startup kill re-run the conversion. The user then turns the knob off; that second restart moves to the normal image. Proven live on a 3.4.3 release: happy path, drift clean and no-op Unchanged on postgres:19, and the interrupted path (a `regproc` column makes pg_upgrade refuse) recovered to 18 with data identical. CI: 3.4.3 refused, then `majorUpgrade` (`upgraded-in-place`); 3.2.0 still refused-then-pinned. Parents pinned to 4.2.0 are unaffected.

## 4.3.1 (2026-12-28, work item 5729)

Image-only patch from 4.3.0: PgBouncer `edoburu/pgbouncer:v1.25.2-p0` (CVE-2026-6665 in 1.25.1). No value or template changes; upgrades in place.

## 4.4.0 and 3.6.0 (2026-12-30, work item 6113)

The same change on both lines (3.6.0 = PostgreSQL 18, backup image `18.4.0`; 4.4.0 = 19, `19.3.0`). Defaults render as before.

- **`backup.provider: volume`**: dumps go to a shared volume set, folder `{release}-postgres`; no bucket, cloud account or credential, and no outbound access for the job. The backup job prunes after each backup, so there is no cleanup workload or identity. The chart refuses `volume` unless `backup.retention.enabled: true` and `dryRun: false`.
- **`backup.volume.capacity`** (10), **`keepOnUninstall`** (true), **`existingVolumeset`** (""). A kept volume set blocks an install under the same release name unless `existingVolumeset` names it; a release never deletes a volume set it mounts that way.
- **Restore job**: `cpln workload cron start {release}-postgres-restore --gvc G --location L`, options by `--env`: `RESTORE_DUMP` (required on aws and minio, whose backup credential cannot list), `RESTORE_FROM` (another folder), `RESTORE_ALLOW_UNVERIFIED`, `RESTORE_ALLOW_NONEMPTY`. It checks the dump against its manifest first, refuses a target with tables and a dump from a newer major, and leaves the superuser's password as the release's secret has it.
- **`capacityAI`** (false) on the Postgres workload only. On, the platform accepts a floor far below the maximum (25m / 32Mi under 500m / 256Mi); the wizard keeps the 4:1 rule only while it is off. Switching it restarts the server (aws-us-east-1).
- **Upgrading a release that already backs up to a bucket** adds the suspended restore job and nothing else.

Troubleshooting:
- **Backup fails with `Disk quota exceeded`**: the dump volume is full (hard limit at its size). Expand it: `cpln volumeset expand {release}-postgres-dumps --gvc G --location L --new-size N`. Raising `backup.volume.capacity` alone only sizes new volumes.
- **`RESTORE FAILED: no verified backup in /backup/{release}-postgres`** on a new release that adopted a volume set: pass `--env RESTORE_FROM={old release}-postgres` (the message lists the folders).
- **`RESTORE FAILED: cannot list ...`** on aws or minio: name the dump with `RESTORE_DUMP`.
- **Install fails on `{release}-postgres-dumps` "missing the 'cpln/release' tag"**: a kept volume set from an earlier release of that name; set `backup.volume.existingVolumeset`.
- The first no-op upgrade after an install can report `Updated` on `pg-vs` and the backup workload with identical stored specs; the next reports `Unchanged`.

Limits: deleting the GVC deletes the dumps; no snapshots on a shared volume; any job that mounts the volume can delete dumps; one dump volume per location. A bucket stays the recommendation for production.

Tested live on both lines (backup, restore across releases and from 18 into 19, same-name reinstall, Capacity AI on and off with data, drift). Not run live: restore from a bucket on the platform, a Capacity AI load run, the browser wizard. Running the cron jobs is not in CI (the harness cannot start a cron); the `volume` variant proves install, drift, no-op upgrades and uninstall.
