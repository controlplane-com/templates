# PostGIS — maintainer briefing

**What it is.** PostgreSQL with the PostGIS spatial extension, single instance on a persistent volume, with
optional scheduled `pg_dump` backups to S3 or GCS. Deploys into an existing GVC.

**Common use cases.** Location-aware applications — mapping, geofencing, routing, store locators — anywhere
the app wants spatial types and indexes alongside ordinary relational tables.

## Architecture

| Resource | Notes |
|---|---|
| workload `-postgis` (stateful) | one replica on `5432` |
| volumeset `-postgis-vs` | `PGDATA`, optional autoscaling; daily snapshots kept 7 d from 1.5.0 (none were ever taken through 1.4.1) |
| secret `-postgis-config` *(optional)* | backup bucket and region only; created when `backup.enabled` |
| identity + policy | `reveal` on the prerequisite credentials secret, plus the backup config secret and Cloud Account binding when backups are on |
| workload `-postgis-backup` (cron, optional) | `pg_dump` to S3 or GCS |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `postgis/postgis:18-3.6` | PostgreSQL 18 + PostGIS 3.6 |
| `config.credentialsSecretName` | `my-postgis-credentials` | **prerequisite** `dictionary` secret (1.4.0+) |
| `resources` | `200m`/`528Mi` → `500m`/`1024Mi` | |
| `volumeset.capacity` | `10` | GiB |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | `""` = off; at most hourly (1.5.0) |
| `internalAccess.type` | `same-gvc` | no public access knob |
| `backup.enabled` | `false` | `aws` or `gcp`; requires PostGIS 17+ |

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
- **Match `backup.image` to the server major.** The tag encodes it (`18.1.0` = Postgres 18, `17.1.0` = 17);
  a mismatched `pg_dump` client refuses to dump a newer server.

## What 1.5.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`postgis.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. The README carries the upgrade note under Warning (this README has no Important Notes section).
- **1.5.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.
