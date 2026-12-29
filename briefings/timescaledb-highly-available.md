# Briefing — timescaledb-highly-available

## What it is
- Patroni-managed, multi-replica HA TimescaleDB (PostgreSQL time-series) — the HA sibling of the single-instance `timescaledb` template, same relationship as `postgres` → `postgres-highly-available`.
- License: **TimescaleDB Community / TSL** (a source-available license: free to self-host and run in production at any scale; the only bar is you may not resell TimescaleDB itself as a managed database service) + the PostgreSQL License for the engine. No key, no registration.

## Common use cases
- Downtime-intolerant time-series / metrics / IoT / events store needing automatic failover.
- Postgres HA where the workload also needs hypertables, columnar compression, and continuous aggregates.
- Drop-in HA upgrade path for teams outgrowing the single-instance `timescaledb` template.
- Backing store for analytics pipelines that must survive a node loss without data loss.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| stateful workload `{release}-timescaledb-ha` | Patroni cluster, `replicas: 3` (1 leader + 2 hot standbys), per-replica DNS + per-replica volume |
| stateful workload `{release}-etcd` | Consensus store (DCS) for Patroni — from the `etcd` subchart dependency |
| standard workload `{release}-timescaledb-ha-proxy` | HAProxy leader-only endpoint; routes writes to the current primary (on by default) |
| standard workload `{release}-pgbouncer` | Connection pooler (optional, off by default) |
| cron workload `{release}-timescaledb-ha-backup` | Scheduled logical `pg_dumpall` to S3/GCS/MinIO (optional, off) |
| volumeset, 2 script secrets, identity, policy | Per-replica storage; Patroni/HAProxy start scripts; least-privilege secret reveal. The config secret exists only when backups are on and holds no credentials |

- **Availability posture: HA by default.** Multi-instance is free in TimescaleDB Community and platform-proven by `postgres-highly-available`. `replicas` default 3 tolerates one member loss (quorum = majority of members must agree). `replicas: 1` = degenerate, no failover.
- Single-location, `createsGvc: false`. Reach the DB **only through the proxy** (`{release}-timescaledb-ha-proxy.{gvc}.cpln.local:5432`), never a raw replica address.

## Key knobs
| Knob | Default | Note |
|---|---|---|
| `replicas` | 3 | cluster member count (1 leader + N-1 standbys) |
| `image` | `timescale/timescaledb-ha:pg18.6-ts2.31.0` | PG 18.6 + TS 2.31.0 Community + pgvector 0.8.7, Patroni bundled (1.2.1; was `pg18.4-ts2.28.3`) |
| `postgres.credentialsSecretName` | `my-timescaledb-ha-credentials` | **prerequisite** `dictionary` secret with `username`, `password`, `database` (1.1.0+) |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / 7d | scheduled volume snapshots, `""` = off (1.3.0) |
| `proxy.enabled` | true | HAProxy leader endpoint; auto-on with pgbouncer |
| `pgbouncer.enabled` | false | pooler in front of the proxy |
| `backup.enabled` + `provider` | false / aws | logical cron backup to aws/gcp/minio |
| `internal_access.type` | same-gvc | HAProxy + PgBouncer firewall only from 2.0.0 (members and etcd: release-only; `etcd.internal_access` fixed by the chart) |

## Troubleshooting / considerations
- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **`failsafe_mode: true` is why an etcd blip no longer costs a failover.** When the primary cannot reach
  etcd it polls every other member over the Patroni REST API first; if they all still see it as leader it
  keeps serving instead of demoting. Only a member listed in the DCS `/failsafe` key may win a leader race,
  so it cannot split-brain. Caveat worth stating to anyone debugging: *all* members must answer, so a fault
  that also hides a replica still demotes.
- **The etcd endpoint list is `etcd3.hosts`, NOT `etcd3.host` — and the difference is invisible until it
  isn't.** The singular key is parsed as ONE `host:port`; a comma-joined list handed to it resolves as a
  single garbage hostname (`patroni --validate-config` says `Name or service not known`). Through 2.5.x
  this chart rendered the singular key and survived **only** because the script also exports
  `PATRONI_ETCD3_HOSTS`, which Patroni maps natively to `etcd3.hosts`, and `hosts` wins in
  `_get_machines_cache_from_config`. Rename or drop that export and the cluster silently loses its DCS.
- **Credentials are YAML-escaped before being written into the Patroni config** (`yaml_escape()` escapes
  `\` and `"`). They are user-chosen prerequisite-secret values now, so this is not theoretical: measured
  against 11 realistic passwords, the pre-fix template failed 2 and the timescaledb sibling failed 8 —
  four of those *silently*, yielding a different password than the user set (`#secret` -> null,
  `{secret}` -> a map, trailing space trimmed).
- **NEVER put a backtick in a heredoc comment in these startup scripts.** The config heredocs are unquoted
  (`<<EOF`), so backticks are command substitution. A comment reading ``loop_wait + 2*retry_timeout <= ttl``
  in backticks was executed at boot, logged `=: No such file or directory`, and the deployed config ended up
  reading `# Patroni enforces  and, when that is` — the shell deleted the rule from the comment whose
  purpose was to state it. Caught in live testing 2026-08-24, not by review.
- **`max_slot_wal_keep_size` is a quarter of `volumeset.capacity`.** Patroni keeps a replication slot per
  member (`use_slots` defaults true); without a cap, one member staying down retains WAL until the volume
  fills and takes the primary with it. Exceeding the cap invalidates that member's slot and it is re-cloned.
- **`maxDbConnections` is per PgBouncer pod, not cluster-wide** — PgBouncer instances do not coordinate,
  so the real ceiling is `maxReplicas x maxDbConnections`. Shipped values give 4 x 100 = 400 against
  `max_connections: 100` (97 usable after `superuser_reserved_connections`). The README said the opposite
  until 2026-08-24. The defaults were left alone deliberately: it is a tuning call, not a bug fix.
- **The DCS timeouts were wrong from 1.0.0 through 1.1.x, and Patroni hid it.** The chart shipped
  `ttl: 30`, `loop_wait: 10`, `retry_timeout: 30`, violating Patroni's own
  `loop_wait + 2*retry_timeout <= ttl`. Patroni does not fail on that — `_validate_and_adjust_timeouts`
  **silently** rewrites it to `loop_wait: 1`, `retry_timeout: (ttl-1)/2 = 14` and logs a warning nobody
  reads. So a cluster configured for a 30s DCS budget demoted its primary after 14. Found from a production
  incident: a ~14.8s blackout between Patroni and etcd exhausted the clamped budget, and the
  demote/restart-as-standby/re-promote cycle cost ~12s of refused writes while the database itself was
  healthy throughout. **1.2.0 ships `ttl: 45`, `loop_wait: 10`, `retry_timeout: 15`** (10 + 2×15 = 40 ≤ 45; the README's Failover table matches).
- **1.2.0 does NOT fix a running cluster.** `bootstrap.dcs` applies once, at first init; after that the
  values live in etcd. Existing clusters need `patronictl edit-config`, all three set together — raising
  `ttl` alone leaves `retry_timeout` clamped and drops `loop_wait` to 1, multiplying etcd traffic.
- **`retry_timeout` is divided across the etcd endpoints.** The per-request read timeout is
  `retry_timeout / len(endpoints)`, so a 3-node etcd at `retry_timeout: 14` gives 4.67s per request. Handy
  when reading someone's logs: a `read timeout=4.666…` is the fingerprint of a clamped 14, not of anything
  they configured.
- **The DCS timeouts are deliberately NOT values.** Patroni reads `bootstrap.dcs` only while the data
  directory is empty, so a knob would look adjustable while only ever applying at first init, and would do
  nothing on every cluster that already exists. They are fixed in the chart and retuned with
  `patronictl edit-config --force -s ttl=… -s loop_wait=… -s retry_timeout=…` against
  `/tmp/patroni_config.yml`.
- **Image runs as `postgres` (UID 1000), NOT root** — a real deviation from `postgres-highly-available` (which runs as root). The Patroni start script must not `chown`/`gosu`; volume writability comes from `securityOptions.filesystemGroupId: 1000`. If a fresh install hangs at bootstrap with permission errors on `/home/postgres/pgdata`, this is the cause.
- **No `wal-g` in the image** (only pgBackRest) — so v1 backup is **logical-only** (`pg_dumpall` cron). Continuous WAL archiving / point-in-time restore is a staged pgBackRest follow-up, not shipped.
- **Always connect via the proxy, never a replica** — the leader moves on failover; a pinned replica address will break. Backups and pgbouncer already route through the proxy.
- **Credentials are a prerequisite secret from 1.1.0**, not values; `backup.minio.{accessKey,secretKey}` moved the same way. An upgrade still carrying the old keys is refused at render. Missing secret = silent wedge with **zero** log lines; diagnose with `status.versions[].message` from `get-deployments`.
- **2.0.1: the database name is quoted.** 2.0.0 and earlier put `database` unquoted into the Patroni `post_init` `CREATE DATABASE` (and the `-d` of the extension step), so a name starting with a digit failed the bootstrap and capitals were folded to lowercase. From 2.0.1 `post_init` reads the name from the environment at run time and passes it as a psql variable (`:"db"`): letters, digits and `_` in any order, up to 63 characters, kept as written. An existing cluster is unaffected (post_init runs only at bootstrap). CI's baseline uses `9Db_e2e` (check `database-name-exact`).
- **Changing the secret after first boot does nothing** — credentials are baked into the data directory at bootstrap. To reset, uninstall (deletes volumes) and reinstall.
- **`replicas: 1` has no HA** — it renders a single-member Patroni cluster with no failover; only use for throwaway testing.
- **etcd is a hard dependency** — if the etcd members are unhealthy, Patroni loses its DCS and the cluster goes read-only / cannot elect a leader. Check `{release}-etcd` first when the DB won't accept writes.
- **PG version:** pinned PG18 to match the single-instance template. If PG18 + bundled Patroni ever misbehaves, the tested fallback was `pg17.10-ts2.28.3` — that tag carries pgvector < 0.8.7, so use a pg17 tag built after 2026-10-01 (also change the start script's `bin_dir` to `/usr/lib/postgresql/17/bin`).
- **TimescaleDB activation** relies on `shared_preload_libraries = timescaledb` in the Patroni config plus a `CREATE EXTENSION` post-init — if a user reports "no timescaledb functions," confirm the extension exists in *their* database (it's created only in the database named by the `database` key of the credentials secret).
- **Rolling upgrades** trigger a Patroni switchover via the preStop hook for near-zero downtime; brief errors from the old leader during the handoff are expected, not a fault.
- **`aws::ReadOnlyAccess` was removed from the backup identity in 1.1.1.** It granted read access to every bucket in the AWS account and contains no write actions, so it was never carrying the backup — what it did carry was account-wide read. The identity is now `cpln-connector` plus the user's bucket-scoped policy only. The documented IAM policy was widened to ten actions at the same time, because `ReadOnlyAccess` had been silently supplying any read action a user's policy omitted; **an upgrading user must update their IAM policy first**.
- **1.2.1 (2026-10-23, work item 5376): image `pg18.4-ts2.28.3` → `pg18.6-ts2.31.0`** for pgvector 0.8.7 (CVE-2026-103484; the old tag has 0.8.5). Also PG 18.4 → 18.6 (18.5 was never released; no dump/restore) and TimescaleDB 2.28.3 → 2.31.0. The image keeps every older `timescaledb-2.x.so` (2.23.0 → 2.31.0) and ships `timescaledb--2.28.3--2.31.0.sql`, so existing databases keep running 2.28.3 after the restart until `ALTER EXTENSION timescaledb UPDATE;` is run on the leader (`psql -X -c`, fresh session) in each database. `tsdb-ha.validateImage` (mirrored in the wizard) refuses pinned `pg18[.N]-ts2.x.y` tags ≤ ts2.30.1 and the frozen `pg18-ts2.0`…`pg18-ts2.29` tags — all last pushed before pgvector 0.8.7 existed (2026-10-01; Docker Hub dates); `pg18.6-ts2.30.2` was rebuilt 2026-10-20 and carries 0.8.7, so it passes. Measured: `pg18.6-ts2.30.1` → 0.8.6, `pg18.6-ts2.30.2` → 0.8.7, `pg18.6-ts2.31.0` → 0.8.7, Patroni 4.1.5, still USER postgres (1000). A Timescale rebuild of an old pinned tag would be refused falsely (it happened to `pg15.18-ts2.28.3` on 2026-10-21) — narrow the guard if a user hits it.
- **1.2.1 also fixed the chart-upgrade write outage (HAProxy startup).** Through 1.2.0 the proxy's start script waited for EVERY member to answer :8008 (600 s timeout) with no readiness probe; every chart upgrade redeploys the proxy while Patroni rolls, so the old proxies were retired while the new ones sat in the gate: **73.7 s of refused writes** with the leader untouched (2026-10-26). 1.2.1 waits at most 60 s for ANY member, re-resolves server names at runtime (`resolvers mesh`, as pgedge — measured healing a placeholder 192.168.x answer to the real 240.240.x mesh VIP in 32 s without a restart), and has a readinessProbe on `/stats` :8405 (HAProxy listening). Measured: upgrade 1.2.0 → 1.2.1 = 5.4 s (planned handover only), proxy redeploy with a member hung = 0 s, three hang-failovers 0 proxy restarts.
  - **Readiness must NOT be `/healthz` :8404** (false whenever no leader is routable): tried first; in a hang failover it stayed false ~60 s and the platform then stopped BOTH proxy replicas (exit 137) ~9 s after the new leader was UP — 155 s instead of 70 s. HAProxy marks every server UP until its first check (~1-2 s after start); the 5 s `initialDelaySeconds` covers that, so do not shorten it.
- **1.2.1 fixed PgBouncer being uninstallable** (1.2.0 regression from the credentials move): `ADMIN_USERS` read the removed `postgres.username`, rendered null, and the API rejected the workload (`"spec.containers[0].env[0].value" must be a string`), leaving a failed release with no workaround. It now reads `cpln://secret/{credentialsSecretName}.username`; measured: installs, pools through to the leader, `SHOW POOLS` works as the superuser.
- **Pre-existing drift, deferred:** the timescaledb-ha workload drifts on six probe fields (liveness/readiness `httpGet.scheme`, `initialDelaySeconds`, `successThreshold`); the proxy is clean.
- **1.3.0 (2026-11-25, work item 5219): volume snapshots are scheduled, daily at 03:00 UTC by default** (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one. A schedule more frequent than hourly fails at render (`tsdb-ha.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. **The bundled etcd subchart's volume set (etcd 1.4.2) still has no schedule**; it follows when etcd's own fix ships and this chart bumps etcd. E2E tests onboarded (`cluster-healthy`, `hypertable-write-read-via-proxy`, `rejects-bad-password`, `data-survives-upgrade`; upgrade from 1.2.1); the deferred probe drift above shows as a warning (no `driftBlocks`).
- **1.3.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.

- **etcd volume snapshots (1.4.0, work item 5219):** the etcd subchart moves 1.4.2 → 1.5.0, whose volume set renders `snapshots` with a daily `0 3 * * *` schedule, 7d retention and a final snapshot (through 1.4.2 none was ever taken). Exposed as `etcd.volumeset.snapshots.schedule` (`""` = off) + `retentionDuration` in values, README and the wizard (advanced; the subchart enforces at most hourly at render).

## What 2.0.0 changed (security 5592 §3, MAJOR)

- **Patroni REST auth:** `restapi.authentication` = user `patroni` + the credentials secret's `password` (no new prerequisite). The preStop `POST /switchover` and the cleanup PATCH pass it on curl stdin (`-K -`), never in argv; GETs (probes, HAProxy check, `/config`) stay open. Verified from Patroni 4.1.5 source in the pinned image: `POST /failsafe` is auth-checked and Patroni sends `restapi.auth` on member-to-member calls (live row still owed).
- **Firewalls:** with HAProxy or PgBouncer on (default) the TimescaleDB workload is `workload-list` of the release's own workloads (with both off it keeps `internal_access`, own workloads appended under `workload-list`) (`tsdb-ha.patroniAllowLinks`, toggle-gated, sorted); `internal_access` governs HAProxy/PgBouncer only, with PgBouncer and the backup appended to HAProxy's list under `workload-list` (the wizard's "add your own workloads" warning is gone). etcd (still the published 1.5.0) gets `workload-list` [etcd, TimescaleDB] through a parent override of the subchart's `etcd.validateReplicas` that fails closed (values default `workload-list` with an empty list; same design as postgres-highly-available 4.0.0, see its briefing).
- **3b, DCS password:** `bootstrap.dcs.postgresql.authentication` removed. Every member, on every start, runs an authenticated `PATCH /config {"postgresql":{"authentication":null}}` once its API answers (idempotent: Patroni answers 200 without writing when the key is absent), so an upgraded 1.x cluster is cleaned by its first restarted member. Done from every member, not only the leader: with the preStop switchover the leader is usually a replica when it restarts, so a leader-only cleanup could never run.
- **Breaks** direct-to-member / direct-to-etcd clients (README "Upgrading from 1.x").
- **E2E:** `rest-api-needs-auth`, `dcs-has-no-password` (on the 1.4.0 → 2.0.0 upgrade it proves the cleanup), `patroni-refuses-other-workloads`, `etcd-refuses-other-workloads`, all `since: 2.0.0`; upgrade from 1.4.0.
- **Probe drift fixed:** the Patroni probes declare `scheme: HTTP`, `successThreshold: 1` and the API's `initialDelaySeconds` (60 liveness / 10 readiness), as postgres-highly-available does.

## 2.0.2 (2026-12-28, work item 5729)

Image-only patch from 2.0.1: PgBouncer `edoburu/pgbouncer:v1.25.2-p0` (CVE-2026-6665 in 1.25.1); HAProxy `haproxy:3.0.33` (3.0 LTS; 2.9 is end of life and carries CVE-2026-55203; same config, `haproxy -c` clean). No value or template changes; upgrades in place.

## 2.0.3 (2026-12-29, work item 6103)

Image-only patch from 2.0.2: backup image `postgres-backup 18.2.0`, rebuilt on current Debian packages (CVE-2026-111497, Brotli, on CISA's known-exploited list). Same backup script; no value or template changes; upgrades in place.
