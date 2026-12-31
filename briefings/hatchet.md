# Hatchet — Maintainer Briefing

## What it is
- Hatchet v0.120.24: an open-source (MIT: use, modify and resell freely) task queue and durable workflow engine. Code defines tasks with the Python, TypeScript, Go or Ruby SDK; Hatchet queues, retries, schedules and records every run.
- The template ships the server (engine, REST API, dashboard) on bundled PostgreSQL. Users bring their own worker code; an optional example worker (Hatchet's own load-test worker) registers sample workflows; it starts no runs itself, the user triggers one from the dashboard.
- Images `ghcr.io/hatchet-dev/hatchet/hatchet-{engine,dashboard,lite,loadtest}:v0.120.24` (one `images.tag`), multi-arch, run as root.

## Common use cases
- Background jobs with retries and timeouts (a Celery, BullMQ or Sidekiq replacement).
- Fan-out / DAG pipelines (steps that wait on earlier steps).
- Cron and delayed tasks; rate-limited or concurrency-keyed calls to third-party APIs.
- Multi-step AI-agent and LLM chains that must survive crashes.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-hatchet-engine` (standard, `engine.replicas` 1-3, :7070 grpc, :8733 health) | gRPC server workers connect to. Sidecar `bootstrap` (hatchet-lite): migrations under a Postgres advisory lock, first-boot admin seed, then the in-cluster `hatchet-admin` CLI |
| `{release}-hatchet` (standard, 1-2, :80) | Dashboard + REST API (hatchet-api on 8080 behind the image's static server). Public by default, login required, signup off |
| `{release}-hatchet-example-worker` (optional) | Mints its own API token (10-year expiry) into a shared scratch volume, runs the load-test worker |
| identity + policy | `reveal` on the DB, keys, admin and (if set) SMTP secrets only |
| `postgresHA` 4.0.0 (default) or `postgres` 4.2.0 | Every task, run, event, account, and the message queue (Postgres mode, LISTEN/NOTIFY). Hatchet reaches the HA database only through `{release}-postgres-ha-proxy` (`DB_HOST`; proxy-off and PgBouncer refused); from 2.0.0 the members admit only the pgha release's own workloads, etcd only its members + Patroni, and Patroni REST writes need `patroni` + the DB secret's password |

- **URLs:** every process derives the dashboard canonical URL (`SERVER_URL`, cookie domain, token issuer) and the gRPC broadcast address by rewriting its own `CPLN_GLOBAL_ENDPOINT` prefix. Tokens embed both; the server checks `server_url` against its own, so every process must agree.
- **DATABASE_URL** is composed in each start script with every credential byte percent-encoded (Hatchet does not encode its `DATABASE_POSTGRES_*` parts).
- **Availability (S6, live 12-03):** engine replicas coordinate only through Postgres, and gRPC load balancing per request is fine with long-lived worker streams. With 2 replicas: 600 events through the example worker, then a run where one replica's engine was killed mid-load (back in about 4 s, gate kept): 300/300 executed exactly once. Default stays 1 (D8); 2 is the E2E baseline.
- **Public gRPC (U1, live):** the engine's canonical endpoint on 443 serves gRPC over TLS; a worker on a laptop ran 50 events with a token minted after enabling it.

## Key knobs
`images.tag` · `engine.replicas` · `dashboard.replicas` · `engine.publicAccess.*` (workers outside cpln, TLS on 443) · `dashboard.publicAccess.*` · `smtp.*` · `exampleWorker.enabled` · `internalAccess` · `postgresHA.enabled` / `postgres.enabled`

## Troubleshooting / considerations
- **Three prerequisite secrets:** DB credentials, admin (`email`/`password`, policy 8-64 with upper, lower, digit), keys (Tink keysets from `hatchet-admin keyset create-local-keys` + two 32-hex `cookieSecrets`). A missing secret wedges silently (`get-deployments` message); a malformed admin/keys secret gives a `FATAL:` line in the bootstrap log.
- **The keys secret is forever.** Changing it invalidates every API token and encrypted value.
- **Admin secret is first-boot only.** Reset: `hatchet-admin user set-password --password-stdin` via exec into `bootstrap` (revokes sessions).
- **Team access (D3 = c):** signup off. OSS has no email verification, so open signup would let anyone claim an invite by email. Members: admin seeds the account via exec, invites in Settings → Members, member accepts (works without SMTP).
- **Connection budget:** engine pool = floor((80 − 12×(D+1))/(E+1)) − 6, refused below 6 → max 3×1 or 2×2 (render fail + wizard rule).
- **No PgBouncer** (LISTEN/NOTIFY): render fail + wizard rule.
- **Migrations are one-way:** upgrade `images.tag` forward only (wizard warns on a downgrade).
- **Tokens and public gRPC:** after toggling `engine.publicAccess.enabled`, mint new tokens or set `HATCHET_CLIENT_HOST_PORT`.
- **API tokens expire after 90 days by default** (`--expiresIn` to extend).
- **First start:** Patroni/HAProxy settle for 2-3 min; the bootstrap waits and reopens a dropped lock session (fixed after the first live install crashed once). Default install ready about 3 min after `helm install`.
- **LISTEN reconnects:** the pgHA HAProxy `timeout client 2m` drops idle LISTEN sessions; Hatchet logs `WRN error in listener … unexpected EOF` and reconnects. No lost tasks in any load test. Raising that timeout belongs in postgres-highly-available, if ever.
- **Out of scope (follow-ups):** RabbitMQ queue (1.1), OAuth login, Slack alerts, Prometheus metrics, custom domains, split engine services, multi-location.
- **2.0.0 (2026-12-11, dependency sweep): postgres-highly-available 3.2.0 → 4.0.0, postgres 4.1.0 → 4.2.0 — MAJOR** because the pgha firewall change cuts off any client that reached a member (`replica-N…:5432`) or etcd directly (Hatchet itself uses the proxy). README gains "Upgrading from 1.x" and a proxy-only/patronictl note; `postgres.backup.image` → `postgres-backup:19.2.0` (verified uploads). Wizard: pgha 4.0.0 import (`adopt` excluded + yamlOnly), postgres 4.2.0 import, upgrade-from-<2.0.0 warning in the secrets step. E2E: baseline 2.0.0 upgrades from 1.0.0; `patroni-rest-write-needs-auth` and `database-internals-closed-to-hatchet` (from the engine's bootstrap container: proxy answers, member and etcd do not, `DATABASE_URL` reads the tenant). Not live-tested at build time.

## 2.0.1 (2026-12-30, work item 6103)

Dependency-only patch from 2.0.0: the bundled HA database moves from `postgres-highly-available` 4.0.0 to 4.0.2 (HAProxy 2.9 → 3.0.33, CVE-2026-55203, 2.9 end of life; PgBouncer 1.25.1 → 1.25.2, CVE-2026-6665, off by default; CREATE DATABASE name quoting). No value changes; upgrades in place. E2E: `ha-proxy-haproxy-3` (`since: 2.0.1`) reads `haproxy -v` in the database proxy.
