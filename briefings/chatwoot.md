# Chatwoot — Maintainer Briefing

## What it is
- Open-source customer-engagement platform: live-chat widget, shared email inbox, omni-channel agent desk (the self-hosted Intercom/Zendesk alternative). Ruby on Rails + Sidekiq.
- License: MIT core. We ship the **Community Edition** image (`-ce` tag), which omits the separately-licensed enterprise code — no key, registration, or activation. SSO/SAML, audit logs, agent capacity, custom branding, SLA policies and Captain AI are absent by design.

## Common use cases
- Website live-chat widget backed by a real agent inbox, self-hosted so conversation data stays in the customer's own infrastructure.
- Shared team inbox for support email, with assignment, labels and canned responses.
- A support desk alongside other catalog templates — listmonk for outbound campaigns, docmost for internal knowledge, minio for attachments.

## Architecture on cpln (4.0.0)
| Resource | Purpose |
|---|---|
| `{release}-chatwoot` (stateful, :3000, `chatwoot.replicas`) | Puma — dashboard, API, widget, ActionCable `/cable`; readiness `/api` (Postgres + Redis), liveness `/health` |
| `{release}-chatwoot-worker` (standard, fixed 1) | Sidekiq; **also runs `db:chatwoot_prepare` on every boot, then seeds the first super admin from `admin.secretName` while `users` is empty (3.0.0)**. No probes |
| `{release}-chatwoot-redis` (stateful, fixed 1, :6379) | `redis:8`, AOF + `noeviction` + `requirepass` — queues, ActionCable pub/sub, cache, the install-onboarding flag (`alfred:CHATWOOT_INSTALLATION_ONBOARDING`) |
| `{release}-postgres-ha` + etcd + `-postgres-ha-proxy` (postgres-highly-available **4.0.0, default**) | `patroni-postgres:0.9`: **new clusters PostgreSQL 18**, a 1.x cluster keeps 17 in place (image bundles 14-18); pgvector 0.8.7 native. **Chatwoot (web + worker) reaches the database only through `{release}-postgres-ha-proxy`**; the members admit only the pgha release's own workloads (members, HAProxy, logical backup), etcd only its members + Patroni; Patroni REST writes need `patroni` + the DB secret's password (4.0.0) |
| `{release}-postgres` (postgres **4.2.0**, opt-in) | single-instance on **`pgvector/pgvector:0.8.7-pg19`** with the major-version boot guard (`upgradeHint.pinImage: pgvector/pgvector:0.8.7-pg{major}`) |
| Prerequisite secrets (user-created) | root keys (`secrets.name`), first super admin (`admin.secretName`: `email`, `password`; 3.0.0), DB credentials (`postgresHA`/`postgres` `.config.credentialsSecretName`), Redis password (`redis.credentialsSecretName`) |
| Volumesets ×2, start-script secrets, 2 identities + 2 policies | Redis AOF + `/app/storage` (local mode only); `{release}-chatwoot-identity` (web + Redis) and `{release}-chatwoot-worker-identity` (3.0.0), each with `reveal` on exactly its workloads' secrets — only the worker's reaches the admin secret; keyless S3 identity carries only the user's bucket policy (**`cpln-connector` dropped in 2.0.0**) |

## Key knobs
| Knob | Default | Meaning |
|---|---|---|
| `chatwoot.image` / `replicas` / `frontendUrl` | `v4.16.2-ce` / `1` / `""` | `replicas > 1` requires `storage.type` `s3`/`s3-compatible` (render-validated) |
| `worker.concurrency` | `10` | Sidekiq threads and Postgres pool |
| `admin.secretName` / `name` / `accountName` | `my-chatwoot-admin` / `Administrator` / `My Company` | REQUIRED prerequisite dictionary + display names; all three render-validated (`chatwoot.validateAdmin`), mirrored in the wizard (3.0.0) |
| `storage.type` | `local` | `local` \| `s3` (keyless only) \| `s3-compatible` (static keys + endpoint) |
| `smtp.enabled` (+ `address`, …) | `false` | knob is `smtp.address` (`SMTP_ADDRESS`) |
| `postgresHA.enabled` / `postgres.enabled` | `true` / `false` | exactly one; install-time only |
| `postgresHA.image` | `controlplanecorporation/patroni-postgres:0.9` | tags 0.1-0.7 and empty refused (`chatwoot.validatePostgresHAImage`) |
| `postgresHA.backup.logical.image` | `postgres-backup:18.2.0` | backs up 17 and 18; backup memory 512Mi from the pgha 3.0.0 default |
| `postgres.image` | `pgvector/pgvector:0.8.7-pg19` | must carry pgvector (`postgres:` prefix render-rejected); a 1.x release pins `pgvector/pgvector:0.8.7-pg18` |
| `postgres.backup.image` | `postgres-backup:19.2.0` | PG 19 client with verified uploads (manifest, postgres 4.2.0); also backs up a server pinned to 18 |

## Upgrading 3.x → 4.0.0 (MAJOR, dependency sweep 2026-12-11)
- **postgres-highly-available 3.2.0 → 4.0.0 (5592 §3):** in place, members restart one by one. Anything that reached a member (`replica-N…:5432`) or etcd directly is cut off; Chatwoot is unaffected (its `POSTGRES_HOST` is the proxy, and `chatwoot.validate` refuses `postgresHA.proxy.enabled: false`). README HA rotation moved from `curl :8008` to `patronictl -c /tmp/patroni_config.yml` (`pctl`). No values removed (chatwoot never set `postgresHA.internal_access` / `etcd.internal_access`).
- **postgres 4.1.0 → 4.2.0 (single-instance):** verified backups (`postgres-backup:19.2.0`), GCS backup binding drops to objectCreator + objectViewer, optional `backup.retention` (reached through the postgres wizard import; not surfaced in values.yaml). Old credentials keep working.
- Wizard: imports pgha 4.0.0 (`adopt` excluded + yamlOnly) and postgres 4.2.0; an upgrade-from-<4.0.0 warning on the Database step (HA only). Why MAJOR: the firewall change can break a client an existing install relies on.
- E2E: baseline 4.0.0 (upgradeFrom 3.0.0); new `patroni-rest-write-needs-auth` (401/200 + etcd positive control) and `database-internals-closed-to-chatwoot` (from the web container: proxy answers, member and etcd do not, `/api` data_services ok).

## Seeded super admin (3.0.0, ticket 5618)
- **What was wrong:** through 2.1.0, `db:seed` set the Redis flag `alfred:CHATWOOT_INSTALLATION_ONBOARDING` and `/installation/onboarding` on the PUBLIC endpoint handed the super admin to whoever submitted it first (and 2.x re-asserted the flag whenever `users` was empty).
- **Fix (verified against v4.16.2 source):** the worker start script checks `select count(*) from users` with psql; at 0 it runs `rails runner` that deletes the flag, then `AccountBuilder.new(account_name:, user_full_name:, email:, user_password:, super_admin: true, confirmed: true).perform` (kwargs from `app/builders/account_builder.rb`), then deletes the flag again. With users it skips the seed and deletes the flag with a plain `redis` client (`bundle exec ruby`, raw key `alfred:…`). The web start script now waits for `select 1 from users` instead of the `accounts` table, and the flag is deleted before the user commits, so **Puma never boots while the flag is set: no claim window** on a fresh install.
- **Password rules** (devise-secure_password, `config/initializers/secure_password.rb`): 6-128 chars, ≥1 upper, lower, digit, symbol. A bad password stops the worker with `admin seed FAILED: <class>: <validation message>` (never the value); the web tier stays down until it is fixed: `cpln secret edit SECRET_NAME` (`cpln secret update --set data.password=` fails), then force-redeploy the worker.
- **The worker has no probes and reports ready while it migrates and seeds** (and while crash-looping on a bad seed); the web tier's readiness is the real signal that the super admin exists.
- **Upgrade 2.x → 3.0.0:** create the admin secret first. Missing, the upgraded worker waits silently and did NOT recover on its own once the secret existed (5 m 40 s, live round 2026-12-04): force-redeploy `{release}-chatwoot-worker`. An install with users skips the seed. An unclaimed install's old 2.x web replica serves onboarding until replaced, so the README says to turn public access off or complete onboarding first, and to check the super-admin list at `/super_admin` (3.0.0 does not remove a stranger's claim). The worker moves to a new identity + policy; measured upgrade wait ~20 s with no reveal stall (README: usually within a minute, force-redeploy after 5 min).

## Upgrading 1.x → 2.0.0 (MAJOR)
- **HA (default) is a plain upgrade:** members restart onto 0.9 one by one and the cluster stays on PostgreSQL 17. Moving to 18 = copy into a new release (pgha 3.0.0 README). AWS backups: the backup identity lost `aws::ReadOnlyAccess`, so the bucket policy needs pgha 3.0.0's full action list (README Database backups; wizard warns on upgrade).
- **Single-instance is refused unpinned:** a 1.x data dir is PostgreSQL 18 (1.x ran the floating `pgvector/pgvector:pg18`); the guard holds the replica not-ready, data untouched, and logs `--set postgres.image=pgvector/pgvector:0.8.7-pg18`. The wizard migration keeps the installed image (the floating `pg18` stays as is, same major); a cross-major choice raises a warning that parses the `-pgNN`/`pgNN` suffix.
- **Move to 19 side by side** (README): same three prerequisite secrets and storage settings → copy `/app/storage` (local mode) via tar|base64 while both run → stop both apps → DROP/CREATE + `pg_dump | psql` in the new postgres container → (3.0.0: the flag is already cleared by the seed; the copy replaces the seeded admin with the old users) → start worker, then web → move the widget script, webhooks and callbacks.
- Wizard: imports postgres 4.1.0 (image + resources excluded, owned by a parent **Database server** step) and pgha 3.2.0 (replaces the old parent HA/backup fields). The Redis password field moved next to the root keys on the Chatwoot step (lint PREREQUISITES_SPLIT).

## Availability posture
- Multi-replica web is shipped (default 1; `>1` with object storage); measured at 2 replicas: cross-replica ActionCable fan-out, rolling restart 558/560 with zero 5xx, replica kill 200/200.
- Worker fixed at 1 (owns migrations), Redis fixed at 1 (pub/sub, no Sentinel support in Chatwoot's ActionCable). A full `helm upgrade` is not zero-downtime (Redis restarts; ~32% failed requests over ~3 min measured).

## Troubleshooting / considerations
- **After ANY Redis restart, restart `{release}-chatwoot`** or live updates stay dead silently (ActionCable subscriber never reconnects; `/api` stays green).
- **Database mode is install-time only** — flipping it points Chatwoot at an empty database of another major (18 HA vs 19 single); 3.0.0 seeds a new super admin from the secret there.
- **pgvector is mandatory** (`CREATE EXTENSION "vector"`). Known gap: `docker.io/library/postgres:19` slips past the prefix check.
- **First HA install takes ~8 min** and the worker crash-loops on `PG::ConnectionBad` until Patroni elects a leader; a never-ready web container is killed after ≈ 10 + 30×25 = 760 s (readiness implies a startup budget; `failureThreshold` does not count), so widen with `periodSeconds` only. 3.0.0 adds the admin seed (~one Rails boot) to that wait and raises the liveness `initialDelaySeconds` 240 → 480 (480 + 10×30 = 780 s), so liveness no longer kills the web container at ~540 s while it waits for migrations and the seed.
- **The worker reports ready while crash-looping** (no probes); a failed migration shows as "web never ready". Read the worker logs.
- **`local` storage is an evaluation shape** — the worker has no `/app/storage`, so attachment emails and ActiveStorage jobs fail.
- **`s3Compatible.endpoint` must be reachable by the end user's browser** (ActiveStorage 302-redirects to it).
- **Rotating any root key is destructive** (`SECRET_KEY_BASE` logs everyone out; encryption keys break stored 2FA). SMTP off = mail raises (no sendmail).
- **HA password rotation order matters** — switch the leader to `-0`, `ALTER` the user and `repl`, edit the secret, redeploy (README section); a plain redeploy can promote a member on the old password and fork the timeline.
- **Upgrading from 1.2.x deletes the chart-created DB and Redis secrets** — the user creates NEW-name secrets with the current values (wizard enforces the new name).
- E2E (`chatwoot/tests/`): 3.0.0 adds `onboarding-closed` (GET 302 + a POSTed intruder cannot sign in), `seeded-admin-signs-in` (install scenarios; wrong-password control), and an upgrade from 2.1.0 whose starting install claims onboarding (`claim-onboarding-before-upgrade`) then `existing-admin-kept` (owner still signs in, the secret's admin was never created). Earlier: baseline 2.0.0 = HA default + `[single]` variant (PG 19, guard passes, schema + vector, app `/api` from its own container); upgrade from 1.3.1 is plain (HA). A refused single-instance upgrade is not expressible (the old baseline is HA) and stays a manual test row.

- **Volume snapshots (2.1.0, work item 5219):** the local attachment volume (`{release}-chatwoot-storage`, ext4) gets `storage.local.volumeset.snapshots.schedule` (default `0 3 * * *`, `""` = off) + `retentionDuration` 7d and `createFinalSnapshot: true`; through 2.0.0 it rendered no `snapshots` block, so no snapshot was ever taken. Guard `chatwoot.validateSnapshots` (at most hourly) is mirrored by a wizard rule on the local-volume step. The database subcharts move to postgres 4.1.0 / postgres-highly-available 3.1.0, which snapshot their volumes daily by default. The Redis AOF volume gets none (cache/queue volumes stay unsnapshotted, ruling 2026-11-25).
- **postgres-highly-available 3.2.0 (work item 5219):** HA mode gets daily etcd volume snapshots, kept 7 days; `postgresHA.etcd.volumeset.snapshots.schedule: ""` turns them off.
- **4.1.0** (2026-12, work item 5864): bundled `postgres` 4.2.0 → 4.3.0, which adds the in-place major upgrade: `postgres.majorUpgrade.enabled: true` for one upgrade converts an older data directory to PostgreSQL 19 with pgautoupgrade, then turned off. README upgrade section, NOTES and the guard's log name it; the wizard's major-change warning is bypassed while it is on. The pgvector packages are installed during the upgrade (outbound HTTPS needed).

## 4.1.1 (2026-12-30, work item 6103)

Dependency-only patch from 4.1.0: the bundled HA database moves from `postgres-highly-available` 4.0.0 to 4.0.2 (HAProxy 2.9 → 3.0.33, CVE-2026-55203, 2.9 end of life; PgBouncer 1.25.1 → 1.25.2, CVE-2026-6665, off by default; CREATE DATABASE name quoting). No value changes; upgrades in place. E2E: `ha-proxy-haproxy-3` (`since: 4.1.1`) reads `haproxy -v` in the database proxy.

## 4.2.0 (2027-01-01, work item 6103)

Image `chatwoot/chatwoot:v4.16.2-ce` → `v4.21.0-ce` (Rails 8, Ruby 3.4.13, Alpine 3.23). Fixes CVE-2026-158804 (help center portal spoofing via the `Host` header); the Node Brotli CVE-2026-111497 is build-time only. No new required env; `postgresql-client` is still in the final image (the start scripts' psql probes). 4.21 keeps exports on private Active Storage: our `local`/`amazon`/`s3_compatible` services come from upstream `config/storage.yml`, none sets `public: true`. Worker memory unchanged. Migrations run at web start; README "Upgrading from 4.1.1" says back up first. E2E: baseline 4.2.0 upgrades from 4.1.1; `runs-4-21-0` (`since: 4.2.0`) reads `"version":"4.21.0"` from `/api` in the web container (all scenarios).
