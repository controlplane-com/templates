# Aegra — Maintainer Briefing

## What it is
- Aegra 0.11.0: an open-source agent server for LangGraph agents, with the same API as the LangGraph Agent Server (LangGraph Platform). Apache-2.0 (permissive: free to use, modify and host).
- The template runs **your** agent image on PostgreSQL (pgvector, a vector-search extension) and Redis. The default image is the community build `upstreamyard/aegra:0.11.0` with Aegra's example agents (`stress_test` needs no model key; `agent` needs `OPENAI_API_KEY`). USER `10001`, tini as PID 1, CMD `aegra serve`, `AEGRA_CONFIG=/app/aegra.json`, port 2026.

## Common use cases
- Self-host LangGraph agents without a LangGraph Platform licence.
- Long agent jobs as background runs whose checkpoints live in PostgreSQL.
- A chat frontend (Agent Chat UI, the LangGraph SDK) streaming agent output.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-aegra` (standard, 1-10 replicas, :2026, default 1) | API, background workers, lease reaper and cron scheduler, all in one process |
| `postgres` 4.0.2 (default, `pgvector/pgvector:0.8.7-pg19` = PostgreSQL 19, boot guard naming `postgres.image`) or `postgresHA` 3.0.0 (patroni-postgres 0.9: new clusters PostgreSQL 18, 1.x clusters stay on 17) | Threads, runs, checkpoints, store |
| `redis` 3.9.0, `mode: dev` (1 node) | Job queue and run event streams |
| identity + policy | `reveal` on exactly the named secrets (DB, plus agent / Langfuse / Redis when set); the chart creates no secrets |

- Config is env-only: `HOST`, `PORT`, `POSTGRES_*` (each a `cpln://secret/` reference; Aegra URL-encodes the user and password itself, not the database name, so the password may hold any character; verified locally with `<>^&#:%`), `REDIS_BROKER_ENABLED=true`, `REDIS_URL` (composed from `$(AEGRA_REDIS_PASSWORD)` when Redis auth is on, so that password must be URL-safe), Langfuse `OTEL_TARGETS`/`LANGFUSE_*`, one env per `agentSecrets.keys` entry, then `extraEnv`.
- The chart does not override command/args: users bring their own image, and an override would fight their Dockerfile.
- Replicas are interchangeable. **Aegra does not drain on SIGTERM**: `aegra serve` runs uvicorn via `subprocess.run` with no SIGTERM handler, so tini's SIGTERM reaches only the CLI, which exits at once; the container ends and uvicorn never runs its shutdown (measured locally: `docker stop` returned in 1 s, exit 143). The in-flight run is re-claimed by the lease reaper and retried. On Control Plane (live 2026-11-05, `replica stop`, 2 replicas): no drain or shutdown line in any log; the stopped replica went quiet ~46 s after the stop command, the run was re-claimed 22.5 s after its last log line (lease 30 s + reaper) and resumed from its checkpoint; with a SIGSTOP hang the re-claim took ~32 s. A rolling update with 1 replica delays an in-flight run by ~50 s; with 2 replicas the runs on the replica that was stopped resume ~25-30 s later. No request failed during either rollout (290/290 and 278/278 `GET /info` returned 200).
- Defaults are single everything (maintainer ruling Q4). HA = `aegra.replicas: 2` + `postgresHA.enabled: true`. Redis stays one node: Aegra takes a single Redis URL and cannot follow Sentinel.
- **Sandbox support is out of 1.0.0** (ruling Q2): no `sandbox:` values, nothing outside the install GVC.

## Key knobs
`aegra.image` · `aegra.replicas` (1-10) · `aegra.resources` · `aegra.requestTimeoutSeconds` (600; 1-3600, the platform refuses 3601) · `aegra.extraEnv` · `agentSecrets.{secretName,keys}` · `publicAccess` (off) · `internalAccess` · `langfuse.{secretName,baseUrl}` · `postgres` / `postgresHA` · `redis.redis.auth.fromSecret`

## Troubleshooting / considerations
- **Upgrading a 1.x release on the single-instance database (2.0.0 is a major):** its data is PostgreSQL 18, and the postgres 4.0.2 boot guard refuses to start PostgreSQL 19 on it (`{release}-postgres` not ready, `[pg-guard] REFUSING TO START` every 30 s, volume untouched; Aegra restarts until the database is back). Fix: `--set postgres.image=pgvector/pgvector:0.8.7-pg18` and keep it in values. The guard's log names the pgvector pin (`postgres.upgradeHint.pinImage`, postgres 4.0.2); plain `postgres:18` lacks pgvector. The Console wizard carries the installed image (a parent migration) and warns on a different major (a parent rule reading the `-pgNN` suffix: the import's own rule uses `imageMajor()`, which reads `0.8.7` as 0). Moving to 19 = side-by-side new release with the same secrets, both `-aegra` stopped, `pg_dump --clean --if-exists` from the old server (README "Upgrading from 1.x"). HA releases upgrade normally and keep PostgreSQL 17 on the 0.9 image; moving a cluster to 18 is pgha's "Upgrading an existing cluster to PostgreSQL 18".
- **No auth by default.** Aegra lets every caller in as `anonymous` unless the image's `aegra.json` names an auth handler. Keep `publicAccess` off until it does; use `cpln port-forward {release}-aegra 2026:2026`.
- **Deployment stuck, no logs:** a named secret is missing; read `status.versions[].message` via `cpln workload get-deployments`.
- **Crash loop on first install** until PostgreSQL and Redis are up: Aegra exits on a DB or Redis failure at startup and the platform restarts it.
- **Streams cut off:** raise `aegra.requestTimeoutSeconds` (it is `defaultOptions.timeoutSeconds`). Measured live: it cuts requests on the PUBLIC URL (a 90-step `/runs/wait` was cut at 60.2 s with 60, finished in 92 s with 3600); calls from inside the GVC over `*.cpln.local` were not cut at 60 (121 s stream ran clean).
- **Database outage:** with postgresHA, freezing the Patroni leader for ~100 s gave 500/503 from the API for ~90 s (Aegra restarts, exit 3, until the database answers), Patroni promoted a replica 72 s after the freeze, and an in-flight background run ended in `error` (`couldn't get a connection after 30.00 sec`) instead of resuming.
- **Fresh 3-replica install on postgresHA:** all replicas restarted ~4 times while the database came up (ready 130 s after install start), one ran the migrations, the others found head; no duplicate-object errors.
- **Bring your own agent:** `FROM upstreamyard/aegra:0.11.0`, install requirements as root, copy code to `/app/agents`, `USER 10001`, `ENV AEGRA_CONFIG=/app/agents/aegra.json`. Verified locally 11-05: the graph registered and `/runs/wait` answered.
- **Env names refused at render:** everything the chart sets, `DATABASE_URL`, `RUN_MIGRATIONS_ON_STARTUP`, `LANGFUSE_*`, `CPLN_*`, invalid names and duplicates across `extraEnv` and `agentSecrets.keys`. `redis.mode` other than `dev` any `redis.redis.auth.password` setting and `redis.redis.publicAccess.enabled: true` (it moves Redis off :6379) are refused.
- **Secret rotation** needs `cpln workload force-redeployment {release}-aegra`.
- **Image choice:** a community image, chosen over building our own (ruling 2026-08-25), pinned to an exact tag. Re-check its `USER` on bumps.
- **Wizard:** the Langfuse secret sits on the Agent secrets step (2.0.0; one step for every optional secret). The first wizard to import `redis`. It excludes the mode chooser (mode is a read-only parent field), `redisAuth` `redis.auth.fromSecret` (redeclared as a parent toggle section) and `redis.publicAccess`; `redis.redis.auth.password.enabled` and `redis.redis.publicAccess` are `yamlOnly`.
- **Catalog:** `agentSecrets` is `kind: other` (its keys are user-chosen; the validator requires fixed keys for a dictionary). The `postgres.backup` / `postgresHA.backup` blocks are declared in `values.yaml` (logto pattern) so the catalog can list the bucket, cloud-account and MinIO-keys prerequisites.

## Status

- **2.1.0 (2026-12-02): postgres 4.0.2 → 4.1.0, postgres-highly-available 3.0.0 → 3.1.0, redis 3.9.0 → 3.9.2.** Database volumes now take daily snapshots (03:00 UTC, kept 7d; `""` turns them off — work item 5219); the Redis backup identity no longer carries `cpln-connector` (work item 5619). Baseline `tests/baselines/2.1.0.yaml` upgrades from 2.0.0.
2.0.0: single-instance PostgreSQL 19 (postgres 4.0.2 with `pgvector/pgvector:0.8.7-pg19`, backup image 19.1.0), HA on postgres-highly-available 3.0.0 (new clusters 18, logical backup image 18.2.0), NOTES.txt upgrade warning with the pgvector pin, wizard image carry-over + cross-major warning, README "Upgrading from 1.x". The chart's identity never attached `cpln-connector`. CI: `fresh-is-19`, refused-then-pinned upgrade from 1.0.0 (`guard-holds`, `pinned-stays-18`, `thread-persists`), and an `ha` variant (fresh HA install, `ha-is-18`).

- **etcd volume snapshots (2.2.0, work item 5219):** postgres-highly-available 3.1.0 → 3.2.0, whose etcd volumes now snapshot daily at 03:00 UTC with 7d retention, like the database volumes already did. Turn off with `postgresHA.etcd.volumeset.snapshots.schedule: ""`; README Important Notes carries the upgrade note.
