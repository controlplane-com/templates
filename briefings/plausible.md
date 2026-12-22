# Plausible Analytics — Maintainer Briefing

## What it is
- Plausible Community Edition: privacy-friendly web analytics with no cookies, an alternative to Google Analytics.
- License: **AGPL-3.0** (a strong open-source license: anyone offering a modified version as a service must share their changes). Free, nothing to buy.
- CE lacks funnels, ecommerce revenue goals, SSO and the Sites API (Plausible Cloud only). The Stats API and shared links are in CE.

## Common use cases
- Website traffic stats (visitors, sources, pages, countries) without a cookie banner.
- Goals and custom events for a web app.
- Public or password-protected shared dashboards for clients.
- Raw event SQL in ClickHouse for your own reporting.

## Architecture on cpln

| Resource | Purpose |
|---|---|
| `{release}-plausible` (standard, 1 replica) | Dashboard, tracker script, `/api/event`, cron jobs; port 8000; no volume |
| `{release}-postgres` (postgres 4.2.0 subchart, `postgres:19`) | Accounts, sites, goals, job queue |
| `{release}-clickhouse-server` (clickhouse 3.2.0, `provider: local`) | Every event and session, on its volumeset; no bucket |
| identity + reveal policy + GVC-view policy | Reveal on exactly the secrets read; `view` on its own GVC for the boot-time location check |

- **2.0.0 = PostgreSQL 19 (work item 5605):** new installs run `postgres:19`, backups use `postgres-backup:19.1.0`. Plausible has no HA database mode, so every install is affected. No in-place conversion: postgres 4.0.0's boot guard refuses a data directory of another major (replica not ready, volume untouched, log `[pg-guard] REFUSING TO START`). A plain `helm upgrade` from 1.x is refused until `postgres.image: postgres:18` is pinned; the wizard carries the installed image (parent migration `>=1.0.0 <2.0.0`) and warns on a major change. NOTES.txt prints the pin on every install/upgrade. postgres 4.0.1's `upgradeHint` (set in values.yaml) makes the guard's log print `--set postgres.image=postgres:<major>`, the Database step field and README "Upgrading from 1.x".
- **Moving 1.x data to 19:** side-by-side release with the same three secrets, `pg_dump --clean --if-exists` of the app database from inside the new postgres container. It does NOT copy ClickHouse events (no tested path); the README says stay on 18 to keep the history.
- No `cpln-connector` on any identity (postgres 4.0.0's backup identity dropped it in 3.4.3; the parent never had one).
- Three prerequisite secrets (signing key, PostgreSQL credentials, ClickHouse credentials); the chart creates none.
- One GVC location only. The app refuses to start in a GVC with more than one location, because postgres would run an empty copy per location, and an app on an empty database offers owner registration to anyone.
- Image guard: Plausible CE tags below v3.2.1 are refused at render (CVE-2026-8467, `/storybook` remote code execution).
- Upgrades use a surge rollout (the new replica is ready before the old one stops): rolling restarts measured 0 failed of 227 and 0 of 182 requests. A replica stop cost 2 of 151 requests (~1.5 s); ClickHouse down to recovery took 2 min 25 s (readiness lags the stop by ~50 s).

## Key knobs

| Knob | Default | Note |
|---|---|---|
| `app.secretKeyBaseSecretName` | `my-plausible-secret-key-base` | opaque, ≥ 32 bytes; never rotate |
| `app.registration` | `invite_only` | `true` = closed, `false` = open; first account always allowed |
| `app.baseUrl` | `""` | derived: canonical endpoint when public, else `http://localhost:8000` |
| `publicAccess.enabled` | `false` | turn on after registering the owner |
| `smtp.*` | off | invites, password resets, email reports |
| `postgres.backup.enabled` | `false` | PostgreSQL only, not events; needs a bucket + cloud account |
| `clickhouse.locations` | `aws-us-east-1 × 1` | must be the GVC's one location, one replica |

## Troubleshooting / considerations
- **First-run takeover:** until the first account exists, anyone who can open the URL can register as owner. Hence the private default. Register over `cpln port-forward {release}-plausible 8000:8000` at `http://localhost:8000`, then go public.
- **Login or "connection lost" through port-forward** is almost always `BASE_URL` (the base URL Plausible checks browser websocket connections against) not matching the address in the browser bar.
- **"Deployment never starts, no logs"** means a missing prerequisite secret: `cpln workload get-deployments … -o yaml` → `status.versions[].message`.
- **App log `FATAL … location`:** `clickhouse.locations[0].name` is not the GVC's location, or the GVC has several locations.
- **Never rotate `SECRET_KEY_BASE`:** it logs everyone out and breaks two-factor (TOTP, time-based one-time codes) for every enrolled user.
- **No scheduled backup or snapshot of analytics events** (ClickHouse volumeset only). PostgreSQL (accounts, sites, goals) has opt-in scheduled backups via `postgres.backup.*` (aws, gcp, minio). Uninstall deletes both volumes; each keeps one final snapshot for 7 days.
- **Why one replica:** visitor sessions live in each app replica's memory, and Control Plane does not pin a visitor to one replica, so two or more replicas would split visits and skew bounce rate. A crash is a short outage, and tracker hits in that window are lost.
- **Client address is client-controlled (all versions):** `PlausibleWeb.RemoteIP` takes the first header present of `x-plausible-ip`, `cf-connecting-ip`, `b-forwarded-for`, leftmost `X-Forwarded-For`, `forwarded`, so any client picks its own address. It feeds unique visitors and country, Shields IP blocks and the per-IP rate limits (`login_ip`, activation, TOTP setup, OAuth authorize); the per-user login limit (5/60 s) still caps guessing one account. A proxy-sidecar fix (rightmost `X-Forwarded-For` → `x-plausible-ip`, strip client copies) was declined 2026-12-21 as low gain; the README Important Notes say it instead.
- **No email without SMTP:** no invites by email, no password resets, no weekly reports.

- **MaxMind dropped from 1.0.0** (no test key; maintainer ruling 2026-11-09): locations are DB-IP country-level only.
- Probes declare `scheme: HTTP` (API backfill). A secret created after install needs `force-redeployment`.
- **Fresh-install migration skip:** Plausible migration `20240801091615_capitalize_known_sources` sends ~1000-element arrays as ClickHouse HTTP query parameters; the mesh sidecar returns `431 headers_too_large` and `db migrate` fails. Only when ClickHouse stopped at `20240709181437` AND `events_v2` + `sessions_v2` are empty, the start script records it as applied and re-runs `db migrate` (the migration only rewrites existing rows). Maintainer ruling 2026-11-10. A future Plausible migration with large URL parameters would hit the same 431.
- **Open (not fixed in 1.0.0 or 2.0.0):** `clickhouse.provider` is not validated by the parent, so `--set clickhouse.provider=aws` renders an S3 config and installs; the template is meant to keep ClickHouse local.
- **Status:** live-tested 2026-11-10 in test-gvc-3 (two fresh installs, migration-skip guard negative control, drift clean, E2E 13/13); wizard rounds 1-2 passed; maintainer walkthrough approved 2026-11-11; shipped in #711. 2.0.0 (PostgreSQL 19) built 2026-11-23 and merged; 2.1.0 and 2.2.0 below.
- **2.2.0 (2026-12-11, dependency sweep): postgres 4.1.0 → 4.2.0.** Verified backups (manifest per dump; `postgres.backup.image` default `postgres-backup:19.2.0`), optional retention cleanup `postgres.backup.retention` (AWS/MinIO, own credential, dry run by default, via the wizard's postgres import), and a backup credential without delete: README Storage setup now shows the 3-action writer policy on `my-backup-bucket/plausible/backups/*` (was ListBucket + Put/Get/Delete), GCS binds Object Creator + Viewer (was objectAdmin), MinIO uses a non-root user. "Upgrading from 2.1.0" says replace the AWS policy JSON / switch MinIO to a new writer secret / GCS nothing. No connection-path change. Baseline upgrades from 2.1.0.
- **2.1.0 (2026-12-02): postgres 4.0.1 → 4.1.0, clickhouse 3.1.0 → 3.2.0.** Both volumes now take daily snapshots (03:00 UTC, kept 7d — work item 5219; the wizard binds `postgres.volumeset.snapshots.*` itself because the postgres import excludes its volumeset); the PostgreSQL backup identity and ClickHouse's AWS identity no longer carry `cpln-connector` (work item 5619). Baseline upgrades from 2.0.0.
- **2.3.0** (2026-12, work item 5864): bundled `postgres` 4.2.0 → 4.3.0, which adds the in-place major upgrade: `postgres.majorUpgrade.enabled: true` for one upgrade converts an older data directory to PostgreSQL 19 with pgautoupgrade, then turned off. README upgrade section, NOTES and the guard's log name it; the wizard's major-change warning is bypassed while it is on.
