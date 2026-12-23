# PostGIS — maintainer briefing

**What it is.** PostgreSQL with the PostGIS spatial extension, single instance on a persistent volume, with
optional scheduled `pg_dump` backups to S3 or GCS. Deploys into an existing GVC.

**Common use cases.** Location-aware applications — mapping, geofencing, routing, store locators — anywhere
the app wants spatial types and indexes alongside ordinary relational tables.

## Architecture

| Resource | Notes |
|---|---|
| workload `-postgis` (stateful) | one replica on `5432`; a major-version boot guard runs before the entrypoint (2.0.0) |
| volumeset `-postgis-vs` | `PGDATA`, optional autoscaling; daily snapshots kept 7 d from 1.5.0 (none were ever taken through 1.4.1) |
| secret `-postgis-config` *(optional)* | backup bucket and region only; created when `backup.enabled` |
| identity + policy | `reveal` on the prerequisite credentials secret, plus the backup config secret and Cloud Account binding when backups are on |
| workload `-postgis-backup` (cron, optional) | `pg_dump` to S3 or GCS |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `postgis/postgis:19-3.7` | PostgreSQL 19 + PostGIS 3.7 (2.0.0); a 1.x release pins `18-3.6` |
| `majorUpgrade.enabled` / `.image` | `false` / `pgautoupgrade/pgautoupgrade:19.0-trixie` | in-place 18 → 19 (2.0.0) |
| `config.credentialsSecretName` | `my-postgis-credentials` | **prerequisite** `dictionary` secret (1.4.0+) |
| `resources` | `200m`/`528Mi` → `500m`/`1024Mi` | |
| `volumeset.capacity` | `10` | GiB |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | `""` = off; at most hourly (1.5.0) |
| `internalAccess.type` | `same-gvc` | no public access knob |
| `backup.enabled` | `false` | `aws` or `gcp`; `backup.image` `postgres-backup:19.1.0` (also dumps an 18 server) |

## Troubleshooting traps

- **Upgrading from 1.1.x or older loses the data.** 1.2.0 renamed the workload and volume set (`{release}` → `{release}-postgis` / `-postgis-vs`), so `helm upgrade` starts on an empty volume and removes the old one. Proven by the e2e CI (5161). Maintainer ruling 2026-10-26: keep today's names, no chart fix; the README tells users to install a new release and move the data. No customer has been seen upgrading these.

- **Single instance, no HA path.** For a replicated PostgreSQL use `postgres-highly-available`; there is no
  PostGIS equivalent, so a user who needs both spatial and HA has to build it.
- **Credentials are a prerequisite secret from 1.4.0** — `username`, `password`, `database`. An upgrade still
  carrying `config.username`/`config.password` is refused at render. They are applied only on first startup
  when the data directory is empty, so changing the secret later does not change the database; rotate with
  `ALTER ROLE` first, then update the secret.
- **Upgrade from 1.3.x can stall (platform race, also in 1.4.x):** moving onto the credential secret with the reveal policy granted in the same apply can leave the workload paused on "not allowed to reveal the secret"; `cpln workload force-redeployment` resumes it. README upgrade note; the E2E 1.3.2 row is a knownIssue (ruling 2026-12-01, as mariadb/mongodb).
- **A missing prerequisite secret wedges the deployment silently** — `cpln logs` returns **zero** lines; read
  `status.versions[].message` from `cpln workload get-deployments RELEASE_NAME-postgis`.
- **`backup.image` must be at least the server major.** The tag encodes it; an older `pg_dump` client refuses
  to dump a newer server. Restores need `psql` 19+ for the 2.0.0 default.
- **PostGIS 3.7 dropped `postgis_tiger_geocoder`.** 1.x images created it by default; after an in-place upgrade it
  stays at 3.6.4 and cannot be updated. README tells users to drop it if unused.

## What 1.5.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`postgis.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. The README carries the upgrade note under Warning (this README has no Important Notes section).
- **1.5.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.

## What 2.0.0 changed (work item 5864)

- PostgreSQL 19 + PostGIS 3.7 default, backup client 19.1.0, the pgvector-style boot guard (refuses another
  major, names the `18-3.6` pin) and a TCP readiness probe (1.x had none). Wizard: upgrade note, image carry-over
  migration for 1.3.0-1.x, `majorUpgrade` fields and mirrored rules, `upgradeHint` yamlOnly.
- In-place upgrade: `majorUpgrade.enabled` swaps the container image for `majorUpgrade.image` (`pgautoupgrade/pgautoupgrade:19.0-trixie`, community image, no own build) and lets the guard pass OLDER data to its entrypoint, which runs `pg_upgrade --link`, `ANALYZE` and (with `PGAUTO_REINDEX=no`) no reindex, then serves 19. Readiness passes while `$PGDATA/upgrade_in_progress.lock` exists, so the 315 s startup kill cannot interrupt it. An upgrade interrupted after the conversion (PG_VERSION already 19, no old/ new/) has its lock cleared at the next start; any other leftover state holds (`[pg-upgrade] HOLDING`). Recovery turns the upgrade OFF first (image pinned to 18): the knob-off guard holds on the lock and starts by itself once the user restores `old/` and removes it. Found live: restoring while the knob is on lets the next startup kill re-run the conversion. The user then turns the knob off; that second restart moves to the normal image. The guard installs `postgresql-19-postgis-3`(+scripts) and unpacks the 18 packages
  into `/usr/local-pg18`, pinned to the series in `image`'s tag (3.7). pgautoupgrade updates postgis, raster and
  topology to 3.7.0. Measured (500k points, raster, topology): packages 28 s, pg_upgrade 7 s, write gap 116 s; every
  spatial check identical; drift clean.
- Drift fixed (rendered what the API stores): autoscaling `maxConcurrency`/`scaleToZeroDelay`/`target`,
  `timeoutSeconds`, the full firewall lists. `inboundAllowWorkload` now renders only for same-gvc/workload-list.
- CI: 1.5.0 refused, then `majorUpgrade` (`upgraded-in-place`); 1.4.1 refused, then pinned; `fresh-is-19`,
  `guard-passes`, `guard-holds`.

## What 2.0.1 changed

- `backup.schedule` renders quoted (work item 5588). Through 2.0.0 it rendered unquoted, so a schedule starting with `*` (`*/5 * * * *`) failed at render with a YAML error; the default and digit-leading schedules always worked. Nothing else changes.
