# Plane — maintainer briefing

## What it is

- **Chart 3.2.0, Plane Community Edition 1.5.2** (AGPL-3.0, unmodified upstream images): open-source Jira/Linear alternative with work items, cycles, modules, roadmaps and wiki pages with a real-time collaborative editor. Nothing we ship is enterprise-gated.
- First template in the project-tracking space. Use cases: a self-hosted issue tracker and sprint board, roadmap and cycle planning with a REST API, team wiki pages, read-only published views (`/spaces`).

## Architecture on cpln

| Resource | Purpose |
|---|---|
| `{r}-plane` (standard, 6 containers) | `proxy` (Caddy :80, the only port) + `web` 3000, `space` 3001, `admin` 3002, `live` 3003, `api` 8000 on loopback |
| `{r}-plane-worker` (standard) | Celery workers: notifications, activity, imports, exports, invites |
| `{r}-plane-beat` (standard, always 1) | Celery scheduler AND the migration runner (`python manage.py migrate` on every start) |
| `{r}-plane-redis` / `-mq` / `-minio` (stateful + volumeset) | Valkey 8.1.11, RabbitMQ 4.3.7, Silo (`pgsty/silo`, the MinIO fork; absent with `storage.type: s3`) |
| `{r}-postgres` (postgres 4.2.0 subchart, default) | All Plane data, `postgres:19` (boot guard refuses another major's data); optional `postgres.backup` (pg_dumpall cron) |
| `{r}-postgres-ha*` (postgres-highly-available 4.0.0, alias `postgresHA`, opt-in) | Instead of `{r}-postgres`: 3 Patroni (PG 18, `patroni-postgres:0.9`) + 3 etcd + HAProxy `{r}-postgres-ha-proxy` (Plane's DB host in HA mode; members + etcd admit only the release's own database workloads); optional logical or WAL-G backups |
| identity + 2 policies | `reveal` on exactly the secrets read (3 chart config files + the prerequisites); `view` on the install GVC; AWS keyless S3 = `cloudAccountLink` + `policyRefs [storage.s3.policyName]` only (`cpln-connector` dropped in 2.0.0) |

- The six HTTP services share one workload because Plane's frontends are built with relative URLs: `/api`, `/live`, `/spaces`, `/god-mode` must answer on one origin.
- **HA:** `plane.replicas` and `worker.replicas` scale freely; beat stays 1. **Database: single-instance by default** (not a cascade-availability app, ruling 2026-08-06); `postgresHA.enabled: true` + `postgres.enabled: false` is the opt-in HA path (umami/nocodb 2.0.0 shape, added to PR #772 at the maintainer's request 11-30). Exactly one is on (`plane.validateDatabaseMode`); `postgresHA.proxy.enabled` must stay true; `plane.validatePostgresHAImage` refuses `patroni-postgres` 0.1-0.7. Same prerequisite credentials secret in both modes (`plane.db.secretName`). Switching modes on a release is NOT in place (new DB empty, old deleted): README "Switching database mode" (side-by-side dump/restore); the wizard blocks a mode change on upgrade.
- **Backups:** `postgres.backup` and `postgresHA.backup` pass-throughs, off by default, prefix `plane/backups`, minio keys secret `my-plane-backup-minio-credentials` (distinct from the object store's). No `cpln-connector` on any identity; README Backups has the bucket-scoped IAM JSON. Attachments are not covered (object store).

## Key knobs

| Knob | Default | Effect |
|---|---|---|
| `location` | `aws-us-east-1` | The ONE GVC location every Plane workload is pinned to; bare name only |
| `plane.imageTag` | `v1.5.2` | Moves all six Plane images together |
| `plane.replicas` / `worker.replicas` | `1` / `1` | HTTP tier / Celery workers |
| `worker.concurrency` | `4` | Celery children per replica (OOM trap below) |
| `plane.appUrl` | `""` | Empty = canonical endpoint; custom domain must carry its scheme |
| `secrets.name` | `my-plane-secrets` | Prerequisite: `SECRET_KEY`, `LIVE_SERVER_SECRET_KEY` |
| `postgres.config.credentialsSecretName` | `my-plane-db-credentials` | Prerequisite: `username`, `password`, `database` (HA mode: `postgresHA.config.credentialsSecretName`) |
| `postgres.enabled` / `postgresHA.enabled` | `true` / `false` | Database mode; exactly one; choose at install |
| `postgres.backup.enabled` / `postgresHA.backup.enabled` | `false` | Scheduled DB backups (aws, gcp, minio; HA adds `mode: wal-g`) |
| `redis.credentialsSecretName` | `my-plane-redis-credentials` | Prerequisite: `password` |
| `rabbitmq.credentialsSecretName` | `my-plane-mq-credentials` | Prerequisite: `username`, `password` (first boot only) |
| `storage.type` / `storage.minio.credentialsSecretName` | `minio` / `my-plane-minio-credentials` | Prerequisite with minio: `accessKey`, `secretKey`; `s3` = AWS keyless or S3-compatible keys |
| `publicAccess.enabled` | `false` | Ships closed (god-mode trap below) |
| `internalAccess.type` | `same-gvc` | `none` refused; this release's own workloads are always allowed |

## 2.0.0 — PostgreSQL 19 (work item 5605)

- postgres subchart 3.4.1 → **4.0.2**, `postgres.image: postgres:19`. A 1.x release's data is **PostgreSQL 16** (1.0.0 default `postgres:16.15`): a plain upgrade is refused by the guard (replica not ready, volume untouched; api/worker wait for the DB). The log names `--set postgres.image=postgres:16` via `postgres.upgradeHint` (`pinImage` default `postgres:{major}`, so the pin is `postgres:16`, a 16.x minor bump from 16.15) and the console field "Upgrade > Datastores > PostgreSQL image".
- Wizard: postgres import 4.0.2 with `image`/`resources` still parent-owned on the Datastores step (no separate "Database server" step; Plane already binds every postgres field there). The image field is no longer advanced; upgrade notes + cross-major warning name "Upgrading from 1.x"; a parent migration `>=1.0.0 <2.0.0` keeps the installed image.
- NOTES print the pin unconditionally (`cpln helm` reports IsUpgrade=false).
- Move to 19 = side-by-side: new release with the same `secrets.name` (SECRET_KEY decrypts God Mode settings), DB credentials and storage settings; stop `-plane`/`-plane-worker`/`-plane-beat` of BOTH releases; `pg_dump --clean --if-exists | psql` from the new postgres container; `mc mirror` the bucket from the new Silo container (Silo ships `mc`); start the new release. Plane creates no extensions or extra roles; Redis (cache) and RabbitMQ (transient Celery queues) carry nothing worth moving.
- **Upstream support:** Plane's own deployment files pin PostgreSQL 15.7 (compose, plane-ce chart); 19 is not listed. Local probe (Docker, 2026-11-25): `plane-backend:v1.4.3` ran all migrations on `postgres:19` (19.0) with no PostgreSQL warning, the API served `/api/instances/`, and ORM writes (user, workspace, project, work item) succeeded. Shipped per the batch-5 ruling (temporal 3.0.0 precedent); README and docs make no upstream-support claim.
- e2e: baseline `2.0.0.yaml` = default (single, PG 19) plus variant `[ha]` (every app check runs there; `ha-worker-consumed` reads the work item + worker activity through the HAProxy endpoint; `ha-postgres-major` = 3 members on 18, all running/streaming; single-only DB checks skip `[ha]`); `upgradeFrom 1.0.0` refused then pinned `postgres:16`; `since: 2.0.0` checks `fresh-is-19`, `pinned-stays-16`, `guard-holds` (`phase: refused`). `data-survives` proves the 1.0.0 work item and attachment after the pinned upgrade.

## Troubleshooting / considerations

- **Celery concurrency is pinned.** Upstream's worker entrypoint omits `--concurrency`, so Celery sizes the pool from the HOST CPU count: 16 children, repeated silent OOM kills, and no notifications, exports or invites while the UI reports success. The inline worker script passes `--concurrency`; raise `maxMemory` with it.
- **RabbitMQ 4.x needs `deprecated_features.permit.transient_nonexcl_queues = true`** (chart-created conf.d drop-in). Without it Celery's control mailbox fails `queue.declare` with `541 INTERNAL_ERROR` and the worker never consumes.
- **God mode is claimed by the first visitor.** Install closed, claim over `cpln port-forward {r}-plane 8080:80`, then upgrade with public access on.
- **Email, sign-in methods (unique codes, GitHub/Google/GitLab OAuth) and telemetry are God Mode settings**, stored in the DB; no chart values. Magic-link codes and GitHub OAuth proven live 11-09; OAuth secrets are encrypted with `SECRET_KEY`.
- **"Waiting for migrations" forever = beat is not running.** api and worker wait with no timeout; read beat's logs first.
- **First install runs ~164 migrations in beat before the api turns ready.** `beat.resources.maxCpu` (default `1000m`, `minCpu` `50m`) is what they run on; the api startup window is 30 + 30×30 = 930 s and liveness starts at 600 s, both sized to cover a 250m ceiling. beat's applied-migrations probe retries, then exits on error rather than guessing.
- **Missing secret created late, or an upgrade that changes the reveal policy:** the paused revision needs `cpln workload force-redeployment` on `-plane`, `-plane-worker`, `-plane-beat` and the affected datastore.
- **Missing prerequisite secret = silent wedge.** No logs; `status.versions[].message` from `get-deployments` names it. Five secrets (four always, the MinIO one with `storage.type: minio`); the chart refuses empty names and a legacy `postgres.credentials`.
- **Credentials are interpolated into URLs** (`$(DB_USER)`, `$(REDIS_PASSWORD)`, `$(RABBITMQ_PASSWORD)`), so they must be URL-safe. Rotation needs `force-redeployment`; RabbitMQ and PostgreSQL read their users only on first init.
- **MinIO port is `protocol: tcp` on purpose.** Presigned URLs are signed against the public Host; an `http` port makes the mesh route by Host and 503 every `/{bucket}` request.
- **`CORS_ALLOWED_ORIGINS` doubles as `CSRF_TRUSTED_ORIGINS`**; Plane sets no `SECURE_PROXY_SSL_HEADER`. A scheme-less `appUrl` breaks every POST, so it is refused.
- **Neither database subchart is location-pinned** (an unused copy per extra GVC location; beat logs a warning) and has its own `internalAccess`: `none` or a `workload-list` missing `-plane`, `-plane-worker`, `-plane-beat` is refused at render and in the wizard.
- **Rate limits:** app sign-in 10/min and anonymous API 30/min per IP. The e2e checks sign in once each.
- **e2e checks clear the cookies' `Secure` flag** in the Python client: they talk to the proxy over `http://127.0.0.1`, where `requests` would not send Plane's Secure `csrftoken`. Test-only; the chart sets no insecure-cookie option.
- **S3-compatible `storage.s3.endpoint` must be browser-reachable** (public HTTPS): presigned URLs are built from it verbatim.
- **Silo is started as `silo`** explicitly (`command -v silo || command -v minio`), not through the image entrypoint's argv translation.
- **Telemetry** goes to `telemetry.plane.so` from the worker; off only in God Mode (database flag, no env var).

- **Volume snapshots (2.1.0, work item 5219):** the bundled object store volume (`{r}-minio` volume set, ext4; uploads/attachments) gets `storage.minio.volumeset.snapshots.schedule` (default `0 3 * * *`, `""` = off) + `retentionDuration` 7d and `createFinalSnapshot: true`; through 2.0.0 it rendered no `snapshots` block. Guard `plane.validateSnapshots` (at most hourly, minio mode only) is mirrored by a wizard rule on the Bundled object store step. Subcharts move to postgres 4.1.0 / postgres-highly-available 3.1.0, which snapshot the database volumes daily by default. Redis and RabbitMQ volumes get none (cache/queue volumes stay unsnapshotted, ruling 2026-11-25).

- **etcd volume snapshots (2.2.0, work item 5219):** postgres-highly-available 3.1.0 → 3.2.0, whose etcd volumes now snapshot daily at 03:00 UTC with 7d retention, like the database volumes already did. Turn off with `postgresHA.etcd.volumeset.snapshots.schedule: ""`; README Important Notes carries the upgrade note.

## 3.0.0 — postgres-highly-available 4.0.0, postgres 4.2.0 (dependency sweep 2026-12-11)
- **MAJOR because of the HA database:** pg-ha 4.0.0 closes the Patroni members and etcd to everything outside the release's database workloads and puts basic auth (user `patroni`, the DB password) on Patroni REST writes. Plane already used `{r}-postgres-ha-proxy`; an external client on `replica-N` or etcd breaks. In-place upgrade, members restart one by one. Single-instance (default) changes nothing user-visible.
- **`postgresHA.internal_access` workload-list:** now governs only HAProxy (pg-ha adds PgBouncer + logical backup itself; members/etcd are fixed). The list needs only `-plane`, `-plane-worker`, `-plane-beat`; 2.x told users to add `-postgres-ha`, `-postgres-ha-proxy`, `-postgres-ha-backup` (now unneeded, harmless). Wizard warning rule dropped the `-postgres-ha` requirement; README Access + "Upgrading from 2.x" say so.
- **postgres 4.2.0:** verified backups, optional `postgres.backup.retention` (AWS/MinIO; declared in values with `my-plane-backup-cleanup-policy` / `my-plane-backup-minio-cleanup-credentials`), backup credential write + read only; `postgres.backup.image` default → `postgres-backup:19.2.0`. Catalog lists the two retention prerequisites.
- Wizard: imports postgres 4.2.0 / pg-ha 4.0.0, `postgresHA.adopt` excluded + yamlOnly, upgrade note (< 3.0.0, HA).
- **E2E (`since: 3.0.0`, `[ha]`):** `patroni-rest-write-needs-auth`, `database-internals-closed-to-plane` (api container: proxy answers SSLRequest, member + etcd do not). The `[ha]` variant now sets `internal_access` to a workload-list of the three Plane workloads only, so every app check proves the shorter list works. `upgradeFrom: 2.2.0` (single); the HA 2.2.0 → 3.0.0 upgrade is a live row.

- **3.1.0** (2026-12, work item 5864): bundled `postgres` 4.2.0 → 4.3.0, which adds the in-place major upgrade: `postgres.majorUpgrade.enabled: true` for one upgrade converts an older data directory to PostgreSQL 19 with pgautoupgrade, then turned off. README upgrade section, NOTES and the guard's log name it; the wizard's major-change warning is bypassed while it is on. A 1.x release is on PostgreSQL 16: the same switch converts 16 → 19.

## 3.2.0 — Plane v1.4.3 → v1.5.2 (security bump for upstream outreach, 2026-12-21)
- **Why:** v1.5.0-v1.5.2 fix a large access-control set, among them the highs GHSA-3mh8-m6p6-xq59 (member raises a pending invite to admin), GHSA-59h7-j27m-3h35 (stored XSS in the editor), GHSA-8fgw-5hj4-m25p (editor image path sends DELETE/POST as another user), plus cross-workspace reads and missing-authorization fixes. Medium GHSA-j9rj-m6v5-qq97 (project cover deletes files in other workspaces) is fixed only in 1.5.3, still rc1 on 12-21: next bump.
- **MINOR, not major:** no values key changes. Three migrations (0123 drops `apitoken.is_service`/`allowed_rate_limit`, 0124 index, 0125 RunPython with noop reverse) are reversible with `python manage.py migrate db 0122` run from the 3.2.0 api container before going back; README "Upgrading from 3.1.0" + wizard note (< 3.2.0) say back up first. That rollback command has not been run yet: it is a live row.
- **Admin is Caddy now:** v1.5.0 moved the admin and web images from nginx to Caddy with a fixed `:3000` and no PORT. The chart mounts the image's own `/etc/caddy/Caddyfile` with `:3002` (verbatim otherwise; `caddy validate` passes in the v1.5.2 image) under the SAME secret name `{r}-plane-admin-nginx` (helper renamed `plane.secret.admin.name`), so the upgrade adds no new secret and no reveal stall. A render guard `plane.validateImageTag` (mirrored in the wizard) refuses tags < v1.5.0, which would bring back nginx on 3000. `tw carry` moves both default and pinned v1.4.3 releases to v1.5.2.
- **Client address:** v1.5.2 keys rate limits (sign-in 10/min) on the `NUM_PROXIES=1` entry from the right of X-Forwarded-For. Caddy appends its peer (the mesh sidecar), which would put every user behind one allowance. The proxy Caddyfile sends `header_up X-Forwarded-For {client_ip}` on every in-pod route; `NUM_PROXIES: "1"` is declared. `{client_ip}` is the RIGHTMOST non-private entry (`trusted_proxies static private_ranges` + `trusted_proxies_strict`): measured on cpln (test round 2026-12-21), the edge appends the caller's real address on the right of any client-sent header and internal hops add no X-Forwarded-For, so the leftmost entry (3.1.0 and the first 3.2.0 build) let a client pick its own key and dodge the sign-in limit (14 sign-ins with random headers never throttled). In-GVC callers (no header) key on the sidecar. Proven locally against the v1.5.2 proxy image (spoofed left entries ignored); live row in round 2.
- **Env:** `LIVE_SERVER_SECRET_KEY` added to `plane.backendEnv` (api/worker/beat send it to live's `/convert-document`, used when duplicating pages/work items; same secret key as live, no new prerequisite); `APP_VERSION` (bare, e.g. `1.5.2`) on the api so God Mode shows the version. PostHog vars were never set. `rediss://` verification does not apply (plain `redis://`).
- **Live rows for the test round:** login + God Mode over port-forward (`http://localhost`; v1.5.x marks session/CSRF cookies Secure whenever WEB_URL is https, and WEB_URL is the canonical https endpoint even when private; Safari refuses Secure cookies on http); same-origin writes through the public endpoint and a custom domain; sign-in throttle keys differ per client and ignore a forged XFF; page duplicate keeps its description (worker → live through the public URL); upgrade 3.1.0 → 3.2.0 data survives; rollback command.
- **E2E (`since: 3.2.0`):** `live-key-shared` (api's key converts a document via the proxy, wrong key 401), `instance-version` (Instance.current_version = baseline var `plane_version`). Baseline 3.2.0 upgrades from 3.1.0.

## 3.3.0 — Plane v1.5.3, RabbitMQ 4.4.2, Valkey 8.1.13 (security fixes, work item 6103, 2027-01-01)
- **Why:** v1.5.3 continues the v1.5.2 access-control work (guest scoping in analytics/relations/notifications, project-member role changes, cycle/page edit limits, cross-workspace asset and estimate links incl. GHSA-j9rj-m6v5-qq97 project cover deletes), sessions (admin API accepts only god-mode sign-in sessions; unverified-email account claim resets the password, ends sessions, disables API tokens; email change signs out everywhere), API comment HTML sanitizing, live-server WebSocket limits. RabbitMQ 4.4.2 fixes CVE-2026-144233, CVE-2026-137016, CVE-2026-160624; Valkey 8.1.13 is the 8.1 patch line.
- **No migrations** in v1.5.3 (compare v1.5.2...v1.5.3 adds none) and no Caddyfile changes (admin and proxy Caddyfiles untouched upstream), so the mounted admin Caddyfile is unchanged.
- **APP_VERSION:** the v1.5.3 backend image now bakes `APP_VERSION=v1.5.3`; the chart still sets it (bare `1.5.3`, from `plane.imageTag`), which overrides the image. register_instance stores release tags without the "v" and God Mode's new `formatInstanceVersion` adds it back, so it shows v1.5.3 (never vv1.5.3). `instance-version` check with `plane_version: "1.5.3"`.
- **Tag floor raised:** `plane.validateImageTag` (and the mirrored wizard rule) now refuses v1.5.0-v1.5.2 as well as < v1.5.0; a `--reuse-values` upgrade pinned to v1.5.2 fails at render naming v1.5.3.
- **RabbitMQ 4.3.7 → 4.4.2** on the same volume (direct step; every shipped release ran 4.3.7 fresh, so all flags are on). The transient_nonexcl_queues permit is unchanged. New: the bundled broker gets the rabbitmq template's postStart `enable_feature_flag all` hook, so the next series can start on an upgraded node. One-way, and the RabbitMQ volume has no snapshots (README says so; it holds only queued Celery tasks). Wizard: upgrade note (< 3.3.0) plus an info rule on a RabbitMQ image change.
- **E2E (`since: 3.3.0`):** `mq-rabbitmq-4-4-2`, `mq-feature-flags-all-enabled`, `redis-valkey-8-1-13` (`valkey-cli INFO server`). Baseline 3.3.0 upgrades from 3.2.0. Not deployed by the builder; CI is the first live run.
