# airflow

Self-hosted **Apache Airflow 3.x** with the CeleryExecutor. One webserver workload runs the API server, scheduler, dag-processor and triggerer together; Celery workers run tasks at a fixed replica count, or scaled by **KEDA** on the Redis queue length when the GVC has KEDA turned on. Apache-2.0, nothing gated.

**2.0.0 is the GVC conversion.** 1.x created its own GVC, because KEDA is a GVC-level setting and the chart wanted to own it. It no longer does: 2.0.0 deploys into the GVC you install into, KEDA became an opt-in that requires a GVC prerequisite, and the whole release is pinned to a single `location`.

**In-place 1.5.0 → 2.1.0, keeping the GVC (5434):** README "Upgrading in place from 1.5.0" — `scripts/keep-gvc.py`, `--gvc` = the 1.x GVC, a new-name DB credentials secret created first, `keda.enabled` kept as 1.x had it (the first 2.x boot has no init marker, so the boot checks are fatal once). Render-verified only (same resource names), not live-proven.

**2.1.0 removes the last plaintext credential.** `postgres.config.username/password/database` became one prerequisite dictionary secret named by `postgres.config.credentialsSecretName` (keys `username`, `password`, `database`). The chart no longer creates `{rel}-airflow-config`; the upgrade deletes it, so the new secret must use another name (the chart `fail`s on that name, and on the three old keys). Every Airflow credential is now a prerequisite secret; nothing sensitive is a value.

**2.3.0 is Airflow 3.4.1** (from 3.0.3). The Celery workers now run the official `apache/airflow` image (`airflow celery worker`, command overridden so the image's entrypoint script is bypassed) instead of `controlplanecorporation/celery:v1`, our own build of Airflow 3.0.3 that nobody maintained: the workers must run the same Airflow and Task SDK as the API server they report to. The metadata DB driver is psycopg 3 (`postgresql+psycopg://`, the 3.4 default), and the DAG-processor settings moved to their `[dag_processor]` names, so `airflow.scheduler.minFileProcessInterval` takes effect for the first time (it was silently ignored: Airflow 3 reads `[dag_processor] min_file_process_interval`, default 30). Its chart default moved 10 → 30 in 2.3.0 (maintainer ruling 2026-12-23) so upgraders keep the parse load they actually had. The wizard warns when the worker image differs from the webserver image. The image is now Python 3.13 on Debian 13 ("Docker Hardened Images" base); curl, timeout and python3 used by the startup script are all present.

## Common use cases

- Scheduled ETL / data pipelines with dependency graphs and retries.
- Orchestrating jobs across external systems (warehouses, APIs, cloud services) via Airflow Connections.
- Bursty batch work where workers should scale to zero between runs — that is what KEDA buys here, at the cost of a GVC prerequisite.
- DAGs delivered from a Git repository (git-sync sidecar) rather than baked into an image.

## Architecture

| Resource | Type | Notes |
|---|---|---|
| `{rel}-airflow-webserver` | workload (`stateful`) | UI + REST API on :8080, plus scheduler/dag-processor/triggerer in one container. Pinned to **1 replica**. The only tier with external inbound, and the only one that runs the boot-time GVC checks. |
| `{rel}-airflow-celery-worker` | workload (`stateful`) | Task execution. Fixed `airflow.celeryWorker.replicas`, or KEDA on Redis `listName: default`. |
| `{rel}-airflow-postgres` | workload (`stateful`) + `-vs` volumeset (ext4) | Metadata DB. **The one thing that must be backed up.** Daily volume snapshots kept 7 d from 2.2.0. |
| `{rel}-airflow-redis` | workload (`stateful`) + `-vs` volumeset (ext4) | Celery broker. Transient: scheduled snapshots off by default (a restored broker would replay stale tasks); final snapshot on delete from 2.2.0. |
| `{rel}-airflow-vs` | volumeset (**shared**) | Airflow home — DAGs and logs — mounted by the webserver AND every worker. A shared volumeset provisions **one volume per LOCATION**, which is why the release is single-location. |
| *(user's)* `postgres.config.credentialsSecretName` | secret (dictionary, **prerequisite**) | Metadata DB `username`/`password`/`database`. Postgres reads it at initdb; webserver + workers build `SQL_ALCHEMY_CONN` and the Celery result backend from it with `$(VAR)` env expansion, never at render. Until 2.0.0 the chart created `{rel}-airflow-config` from plaintext values. |
| `{rel}-airflow-webserver-startup` | secret (opaque, plain) | The webserver's startup script — the topology guards plus Airflow's own boot sequence. New in 2.0.0. |
| identity + 2 policies | | `reveal` on the database credentials secret, the startup script, the user's auth secret and (optionally) the git token; `view` on the ONE install GVC (never `target: all`). |

Every workload carries `defaultOptions.minScale/maxScale: 0` and a single complete `localOptions` entry for `location` — so a GVC location the values do not name runs **nothing**.

## Key knobs (defaults as shipped in 2.3.0)

| Knob | Default | Notes |
|---|---|---|
| `location` | `aws-us-east-1` | Single location NAME (string). Was `gvc.locations` in 1.x. Must already be a GVC location. |
| `airflow.auth.secretName` | `my-airflow-auth` | **Required prerequisite** dictionary secret: `jwtSecret`, `fernetKey`, `adminPassword`. |
| `airflow.admin.username` | `admin` | Stays a value — interpolated into `AIRFLOW__CORE__SIMPLE_AUTH_MANAGER_USERS` as `admin:ADMIN`, which cannot be a secret ref. |
| `airflow.celeryWorker.image` | `apache/airflow:3.4.1` | Same image as the webserver (2.3.0); was `controlplanecorporation/celery:v1` (Airflow 3.0.3). |
| `airflow.celeryWorker.replicas` | `1` | New in 2.0.0. Fixed worker count; ignored when `keda.enabled`. |
| `postgres.config.credentialsSecretName` | `my-airflow-db-credentials` | **Required prerequisite** dictionary secret: `username`, `password`, `database`. New in 2.1.0; replaces the plaintext `postgres.config.username/password/database`. May not be `{rel}-airflow-config`. |
| `postgres.volumeset.snapshots.schedule` / `redis.volumeset.snapshots.schedule` | `"0 3 * * *"` / `""` | `retentionDuration: 7d` each; more often than hourly fails at render (`airflow.validateSnapshotsPostgres` / `…Redis`, mirrored in the wizard). The shared Airflow home has no knob: `shared` volume sets take no snapshots. New in 2.2.0. |
| `firewallConfig.inboundAllowCIDR` | `[]` | Closed by default since 1.5.0. |
| `internalAccess.type` / `.workloads` | `same-gvc` / `[]` | New in 2.0.0. Under `workload-list` the release's own four workloads are merged in automatically, plus `cpln://internal/keda` on the Redis tier when KEDA is on. |
| `keda.enabled` / `minScale` / `maxScale` | **`false`** / `1` / `3` | Was `true` in 1.x. Requires `spec.keda.enabled: true` on the GVC. |
| `gitSync.enabled` | `false` | `gitSync.auth.secretName` is an OPTIONAL opaque secret (a PAT), `""` = public repo. |
| `airflow.webserver.resources` | `cpu: 2000m`, `memory: 3Gi` | Bare `cpu`/`memory`: limit only. |
| `postgres.resources` | `250m/500m`, `512Mi/1024Mi` | min+max block, so `minCpu`/`maxCpu` naming. 2:1, inside the stateful 4:1 cap. |

## Troubleshooting traps

- **Airflow is single-location and that is structural.** A `shared` volumeset provisions one volume PER LOCATION (docs, `reference/volumeset`), so two locations means two Airflow homes that cannot see each other's DAGs or logs — and the metadata DB and broker are each one volume on one replica. There is no multi-location shape to offer; do not add one without solving DAG/log sharing first.
- **KEDA is a GVC-level setting and the chart can no longer set it.** `keda.enabled: true` now means "my GVC already has `spec.keda.enabled: true`". Measured 2026-08-28: a `metric: keda` workload is **accepted without error** into a GVC where KEDA is off, and simply sits at `minScale` — at `minScale: 0` that is `desiredScale: None`, zero replicas, no versions, no message. The webserver's boot check exists precisely because nothing else reports it.
- **Never hand-write a partial GVC file for `cpln apply`.** Measured 2026-08-28: applying a GVC file carrying only `spec.keda` **wiped `spec.staticPlacement.locationLinks`** — `cpln apply` replaces a GVC's `spec` rather than merging it. Always `cpln gvc get X -o yaml-slim > f.yaml`, edit, apply.
- **`target` is rejected under `metric: keda`.** `"spec.defaultOptions.autoscaling.target" failed custom validation because target is not allowed when metric is 'keda'` — invisible to `helm template`. The chart omits it on the KEDA branch and sends it on the disabled branch.
- **`keda` IS accepted inside `localOptions[].autoscaling`** (measured 2026-08-28, stored verbatim). That is what makes the 0/0-defaultOptions pattern compatible with KEDA at all; without it the two would be mutually exclusive.
- **The webserver boot guards are fatal ONLY on a fresh Airflow home.** "Fresh" = no `/opt/airflow/.cpln-airflow-initialized`, which is written after `airflow db migrate` succeeds. On an established install the same conditions WARN and Airflow keeps scheduling — a location that is momentarily absent must never stop a live cluster. Eight cases were exercised against `apache/airflow:3.0.3` at build time.
- **The GVC read is bounded and the bound was tested against slow failures.** `timeout 8 curl --max-time 6`, three tries, `sleep 2` → 24 s worst case; measured in the pinned image against a blackholed address (connect hangs) and an accept-never-respond server at 6 s each, versus an unbounded control still hanging at 25 s. An NXDOMAIN control returned in 0 s and proves nothing.
- **The fernet key cannot be rotated.** It encrypts every Connection and Variable in the metadata DB. Change it and all of them become unreadable — there is no re-encrypt path. This is also why a 1.x → 2.0.0 migration must point at the SAME auth secret.
- **The database credentials secret only takes effect at first install.** `POSTGRES_*` are read at initdb only; changing the secret on an existing volume leaves the DB on the old password while Airflow's connection string uses the new one. Rotation = `ALTER ROLE`, update the secret, `force-redeployment` webserver + celery-worker (a secret update alone restarts nothing). The README has the procedure.
- **2.0.0 → 2.1.0 must carry the CURRENT credentials into a NEW secret name.** The upgrade deletes `{rel}-airflow-config`; the new secret holds its `username`/`password` plus the old `postgres.config.database` (default `airflow`). The policy gains a reveal grant on a brand-new secret, so the new workload versions may wait ~10 min on `is not allowed to reveal the secret` (authorization edge cache) while the old versions keep running. Not yet measured on this chart — a named test row.
- **The credential values are interpolated into URLs** (`postgresql+psycopg2://$(POSTGRES_USERNAME):$(POSTGRES_PASSWORD)@…`) without escaping, so a password with `@`, `/`, `:` or `%` breaks the connection. The README says letters, digits, `-` and `_` only (hex from `openssl rand -hex` is safe).
- **Missing prerequisite secret = zero log lines.** `cpln logs` returns nothing because the container never starts. Diagnose with `get-deployments` → `status.versions[].message`, not plain `get`. Self-heals in ~5.5–10.5 min, or ~90 s with a forced redeployment.
- **A wide fan-out silently loses tasks** — a concurrent-import race in `kombu/transport/redis.py`, measured 7 failed / 9 success on a 24-task burst with `controlplanecorporation/celery:v1`. Not reproduced at the 2.3.0 test round on either image (3 × 24-task bursts, 2 workers × concurrency 4, all success on 2.2.0 and 2.3.0), so the repro conditions are unknown and the README/wizard warning stays. Concurrency 8 at the default 512Mi OOM-kills the worker (prefork children), on either image.
- **The UI is remote code execution.** It triggers DAGs and can decrypt every stored Connection, and auth is Airflow's `SimpleAuthManager` (no SSO/LDAP). Hence the closed default. Reach it with `cpln port-forward {rel}-airflow-webserver 8080:8080` — the container sets `AIRFLOW__API__HOST: 0.0.0.0`, so loopback is served and the tunnel works.
- **Volume snapshots (2.2.0, work item 5219).** Through 2.1.0 no volume set had a `snapshots` block, so nothing was ever snapshotted. 2.2.0 renders the whole block on the Postgres (daily) and Redis (schedule off, final snapshot only) volume sets; the `shared` Airflow home still has none, as shared volume sets do not support snapshots.
- **CI:** `airflow/tests/` onboarded in 2.2.0 (`write-read-variable`, `rejects-wrong-password`, `data-survives-upgrade` via an Airflow Variable in the metadata DB). 2.3.0 adds `celery-task-runs` (a DAG dropped into the DAG folder runs on a Celery worker reporting the API server's Airflow version) and upgrades from 2.2.0 and 2.1.0. 2.0.0 is not an upgrade source (needs the renamed credentials secret).
- **2.2.0 → 2.3.0 migrates the metadata DB** (`airflow db migrate` in the webserver's boot) and cannot be rolled back on the same volume; the README says snapshot the PostgreSQL volume set first. The upgrade also restarts PostgreSQL (every resource's version tag changes), so the first migrate attempts can fail on a closed connection and the container restarts until the database is back; that is expected. After an upgrade, `airflow.cfg` on the shared home is the one 3.0.3 wrote, so Airflow logs deprecation warnings about `[webserver]` options; harmless.
- **SimpleAuthManager logs a production-shape warning on 3.4** (plaintext password file, dev-only by design). Known: the UI ships closed and the admin password comes from a prerequisite secret; an OAuth/FAB auth manager is not offered.
- **Old-values guards.** `gvc` (the whole 1.x key), `locations` (plural), `airflow.auth.jwtSecret`, `airflow.auth.fernetKey`, `airflow.admin.password`, `gitSync.auth.token`, `airflow.auth.jwtExpirationDelta`, `airflow.auth.jwtRefreshThreshold` and (2.1.0) `postgres.config.username/password/database` all `fail` at render with the replacement named. No compatibility shims — the version bump IS the migration.
- **The 1.x → 2.x data move** (README "Migrating from 1.x") copies the `pg_dump -Fc` file and the DAG folder through the operator's machine in checksummed 8 MB pieces (README fixed in place 2026-11-30: `cpln workload exec` silently truncates long stdout, so the earlier base64 streams could arrive short). The dump cannot run inside the new database against the old host: 1.x's PostgreSQL firewall is `same-gvc` and the old release lives in its own GVC. Proven live 2026-11-30 between two 2.1.0 releases in one GVC (36 MB of DAG files md5-identical, a Variable and a Fernet-encrypted Connection readable after restore, `pg_restore` clean); the cross-GVC 1.x leg itself has not been run.
