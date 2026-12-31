# postgres-highly-available — Maintainer Briefing

## What it is
- A highly available PostgreSQL 18 cluster (17 for clusters created before 3.0.0): multi-replica Patroni for automatic leader election and failover, etcd for consensus, an optional HAProxy that routes writes to the current leader, and an optional PgBouncer in front of that.
- Ships `controlplanecorporation/patroni-postgres:0.9` (appVersion `18`, the PostgreSQL major of NEW clusters; it does not track the image tag). `0.9` = spilo-18 4.1-p2 + `apt-get upgrade` (PG 14.25/15.20/16.16/17.12/18.7; timescaledb and postgis held at spilo's pins) + pgvector 0.8.7 + gosu 1.20 built from source + wal-g v3.0.9. Dockerfile at `images/patroni/dockerfile` (not in git; `dockerfile.0.8` kept beside it). Logical backup default `postgres-backup:18.2.0` (PG 18.7; backup-images PR #15).
- **15 other templates depend on this chart**, which makes every change here a cascade. Treat it like `postgres`: a version bump obliges a parent-adoption cycle.

## Common use cases
- The production backing store for a bundled app that cannot tolerate minutes of downtime.
- A standalone HA database users connect their own applications to.
- Anywhere the single-instance `postgres` template's reschedule window is too long.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| workload `{release}-postgres-ha` (stateful, `replicas`) | Patroni-managed PostgreSQL |
| workload `{release}-etcd` (stateful) | Consensus for leader election — needs an ODD replica count |
| workload `{release}-postgres-ha-proxy` (optional) | HAProxy; routes writes to the current leader |
| workload `{release}-pgbouncer` (optional) | Connection pooling in front of HAProxy |
| secret `{release}-postgres-proxy-startup` | The **Patroni** startup script that WRITES Patroni's config at boot — mounted at `/patroni/start.sh` on the postgres workload. The name is historical and does not describe the content |
| secret `{release}-patroni-startup` | The **HAProxy** startup script, mounted at `/proxy/start.sh` on the proxy workload (rendered only when `proxy.enabled` or `pgbouncer.enabled`) |
| secret `{release}-postgres-ha-config` | Non-sensitive backup config only; gated on `backup.enabled` |
| identity + policy | `reveal` on the startup secrets and the user's prerequisite secrets |

## Key knobs (shipped 4.0.0 defaults)
`replicas` (3) | `config.credentialsSecretName` (`my-postgres-ha-credentials`, **must exist before install**) | `walLevel` (`replica` \| `logical`; render `fail` on anything else) | `synchronous.enabled` (false) / `synchronous.nodeCount` (1, render `fail` unless 1 ≤ n < replicas) / `synchronous.strict` (false; `fail` without enabled) | `image` (`controlplanecorporation/patroni-postgres:0.9`) | `backup.logical.image` (`postgres-backup:18.2.0`) | `resources.*` (500m-1 / 1-2Gi) | `volumeset.capacity` (10) | `volumeset.snapshots.schedule` (`"0 3 * * *"`, `""` = off) / `volumeset.snapshots.retentionDuration` (7d) | `multiZone` (false) | `proxy.enabled` | `pgbouncer.enabled` (false) | `backup.enabled` (false) / `backup.mode` (`logical` | `wal-g`) / `backup.provider` (`aws` | `gcp` | `minio`) | `backup.minio.credentialsSecretName` | `internal_access.type` / `.workloads` (`same-gvc`; HAProxy + PgBouncer only from 4.0.0; `etcd.internal_access` fixed by the chart) | `adopt.volumeset` / `adopt.dataDirectory` (`""`; 3.3.0+)

## Troubleshooting / considerations
- **Synchronous replication (3.0.0, maintainer 2026-11-23; the major bump is the maintainer's call, nothing breaks across 2.x → 3.0.0).** Patroni `synchronous_mode` / `_strict` / `synchronous_node_count`, written in `bootstrap.dcs` AND PATCHed to `:8008/config` by every member on start from env `PG_HA_SYNCHRONOUS` (an env var, not the script, so a change restarts the members — a secret change alone would not). So the chart value wins over a `patronictl edit-config`. With it on, the local `wal_sender_timeout` is 15s: at the default 60s a sync standby that HANGS (connection open) stopped all writes for 61 s even with a healthy second replica; at 15s the stall is ~17-23 s. Proven live 2026-11-23 (test-gvc-2): fresh install (Sync Standby, `synchronous_standby_names` set); switchover to an async replica refused (`candidate name does not match with sync_standby`), to the sync standby OK; leader container stop promoted the former sync standby; non-strict falls 2 → 1 → async as replicas hang and back to 2 after; strict blocks writes (`synchronous_standby_names = '*'`) for the whole outage; 2.8.1 → 3.0.0 with `nodeCount: 2` on a PG 17 cluster (data md5 identical) and back off. 0 acknowledged rows lost in every run. CI: the 3.0.0 baseline turns synchronous on, so the fresh install and the 2.4.1 upgrade (`values: new`) run it on and the 2.8.1 upgrade runs it off; check `synchronous-setting-applied` asserts the shared config matches and a `sync_standby` exists exactly when on. Not offered: Patroni `quorum` mode.
- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **Patroni metrics are scraped from port 8008, and that port MUST stay `protocol: tcp`.**
  2.7.0 wires `metrics: {path: /metrics, port: 8008}` on the patroni container; the platform
  scrapes it with no exporter. Declaring 8008 as `protocol: http` - which is what three of the
  four other metrics-enabled templates do, so it is the natural thing to copy - **breaks the
  cluster**: HAProxy could no longer talk to Patroni on :8008 (measured on 2.7.0, where its startup gate never
  cleared: `waiting for patroni endpoints to answer before starting haproxy`; the same port now carries
  its health checks), so no writes reach the database while Patroni itself still reports
  a healthy leader and two streaming replicas. Measured 2026-08-25. Same family as the Trino
  X-Forwarded-Proto break: putting a port on the mesh's HTTP path changes how it is handled.
  Verified working on `tcp` via the federate endpoint - all eight metric families present,
  three series each.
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
- **The wal-g archive settings were misindented and inert in the LOCAL block until 2.6.0.**
  `archive_mode`/`archive_command`/`archive_timeout`/`restore_command` sat as siblings of `parameters:`
  instead of inside it, and Patroni ignores unknown keys there (proved: identical effective config to
  setting nothing at all). The `bootstrap.dcs` copy was correctly nested, so a FRESH install did archive —
  which is why this was never noticed. The bite is enabling wal-g on an EXISTING cluster: `bootstrap.dcs`
  is not re-read and the local override did nothing.
- **`maxDbConnections` is per PgBouncer pod, not cluster-wide** — PgBouncer instances do not coordinate,
  so the real ceiling is `maxReplicas x maxDbConnections`. Shipped values give 4 x 100 = 400 against
  `max_connections: 100` (97 usable after `superuser_reserved_connections`). The README said the opposite
  until 2026-08-24. The defaults were left alone deliberately: it is a tuning call, not a bug fix.
- **The DCS timeouts were wrong from 1.0.0 through 2.5.x, and Patroni hid it.** The chart shipped
  `ttl: 30`, `loop_wait: 10`, `retry_timeout: 30`, violating Patroni's own
  `loop_wait + 2*retry_timeout <= ttl`. Patroni does not fail on that — `_validate_and_adjust_timeouts`
  **silently** rewrites it to `loop_wait: 1`, `retry_timeout: (ttl-1)/2 = 14` and logs a warning nobody
  reads. So a cluster configured for a 30s DCS budget demoted its primary after 14. Found from a production
  incident: a ~14.8s blackout between Patroni and etcd exhausted the clamped budget, and the
  demote/restart-as-standby/re-promote cycle cost ~12s of refused writes while the database itself was
  healthy throughout. **2.6.0 and 2.7.0 ship `ttl: 45`, `loop_wait: 10`, `retry_timeout: 15`** (10 + 2×15 = 40 ≤ 45).
- **2.6.0 does NOT fix a running cluster.** `bootstrap.dcs` applies once, at first init; after that the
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
- **2.5.0 removed the `postgres:` block.** `username`/`password`/`database` are now a `dictionary` prerequisite secret named by `config.credentialsSecretName`. 2.4.2 and earlier shipped `username: username` / `password: password` — a working superuser login published in a public repo, so anyone on ≤2.4.2 should treat those credentials as compromised rather than merely upgrade. A render guard refuses an upgrade that still carries the old block and names the replacement.
- **The credentials are expanded by the STARTUP SCRIPT at runtime, not by Helm at render.** Patroni's config is written by a shell script into `/tmp/patroni_config.yml`, and a `cpln://` reference would be inert there — it is not an env var, so the platform never resolves it. The script uses `${PGUSER}`, `${PGPASSWORD}` and `${APP_DATABASE}`, which works only because both heredocs are **unquoted** (`<<EOF`). **If you ever quote those heredocs, every credential silently becomes an empty string.**
- **4.0.1: the database name is quoted.** 4.0.0 and earlier put `database` unquoted into the Patroni `post_init` `CREATE DATABASE`, so a name starting with a digit failed the bootstrap and capitals were folded to lowercase. From 4.0.1 `post_init` reads the name from the environment at run time and passes it as a psql variable (`:"db"`): letters, digits and `_` in any order, up to 63 characters, kept as written. An existing cluster is unaffected (post_init runs only at bootstrap). CI's baseline uses `9Db_e2e` (check `database-name-exact`).
- **`PGUSER`/`PGPASSWORD` exist in TWO containers and they are not interchangeable.** The wal-g sidecar has its own pair, gated behind `backup.mode=wal-g`. The startup script runs in the MAIN container. During the 2.5.0 work the sidecar's copies made the wiring look complete while a default install would have expanded to nothing; a count of secret references in a default render is what caught it.
- **`APP_DATABASE` is deliberately separate from `PGDATABASE`.** psql and wal-g connect to the `postgres` maintenance database; the application database is the one in the credentials secret. Collapsing them breaks `post_init`.
- **`post_init` quoting is fragile.** The `CREATE DATABASE ${APP_DATABASE}` line lives inside an unquoted heredoc inside single quotes. Escaping the name as `\"${APP_DATABASE}\"` produces a literal quote and yields `-c "CREATE DATABASE "db""`. Simulate the heredoc before changing that line.
- **etcd replicas must be ODD** (3, 5, 7) for quorum. Not enforced at render.
- **MinIO backup credentials are a second prerequisite secret** (`accessKey`, `secretKey`) as of 2.5.0.
- **A missing prerequisite secret wedges the deployment silently** — `cpln logs` returns zero lines. Diagnose with `status.versions[].message` via `get-deployments`, not plain `get`.
- Drift gate clean on 2.5.0: the first no-op upgrade reported `Updated` on identities and volumesets, but the stored specs differed only in the release tag and platform-computed health fields; the second upgrade was fully `Unchanged`.
- **`aws::ReadOnlyAccess` was removed from the backup identity in 2.5.1.** It granted read access to every bucket in the AWS account and contains no write actions, so it was never carrying the backup — what it did carry was account-wide read. The identity was then `cpln-connector` plus the user's bucket-scoped policy. The documented IAM policy was widened to ten actions at the same time, because `ReadOnlyAccess` had been silently supplying any read action a user's policy omitted; **an upgrading user must update their IAM policy first**.
- **`cpln-connector` was removed from the backup identity in 3.0.0 (maintainer, 2026-11-20).** It grants `iam:CreateRole` / `AttachRolePolicy` / `PutRolePolicy` on any role tagged with the org, so a backup workload could attach any policy to its own role. Proven unnecessary live: with only the bucket-scoped policy the identity is `usable: true`, logical backup (PG 17) and WAL-G (PG 18) both write to S3, and an upgrade from 2.8.1 drops the ref from the existing identity (backup still works after). The cloud account's own role still needs it; ~20 other templates still attach it to workload identities (follow-up).
- **18.2.0 dumps restore cleanly into 17 and 18 only** (local test 14-18): 15/16 restore the data with `transaction_timeout` errors, 14 fails at `CREATE DATABASE … LOCALE_PROVIDER`. This chart only runs 17/18.
- **`walLevel` (2.8.0) restores the knob 2.2.0 had and 2.3.0-2.7.0 lost** (they hardcoded `wal_level: replica`, which left `cdc-pipeline` unable to deliver a single change event). It is rendered into both the local `postgresql.parameters` and `bootstrap.dcs.postgresql.parameters`, but **only the DCS copy does anything**: Patroni 4.0.4 (the pinned image) treats `wal_level`, `max_connections`, `max_wal_senders`, `max_replication_slots` and friends as `CMDLINE_OPTIONS` and discards them from LOCAL config (`_process_postgresql_parameters(..., is_local=True)`, read from the image's own `patroni/config.py`). So changing `walLevel` on an existing release does nothing; the README's procedure is `patronictl edit-config --force -p wal_level=logical`, wait for "Pending restart", then `patronictl restart <scope> --pending --force` (scope = release name). Run live on a 2.8.0 cluster 2026-10-16 (PATCH → 3/3 pending in 21 s → `restart --pending` in place, leader unchanged): works.
- **Replication slot capacity:** Patroni defaults `max_replication_slots` and `max_wal_senders` to 10 when the DCS does not set them. A 3-member cluster uses 2 physical slots on the leader, so one Debezium connector (1 logical slot, 1 sender) fits with room to spare; the chart does not raise them. `max_slot_wal_keep_size` (a quarter of `volumeset.capacity`) also caps a logical slot, so a consumer offline long enough loses its slot and must re-snapshot.
- **Patroni DROPS replication slots it does not manage** — any inactive slot not in its desired set (members' physical slots + DCS `slots:`) on the next slot reload (Postgres start/restart, promotion), unless matched by `ignore_slots` (`patroni/postgresql/slots.py` `_drop_incorrect_slots`, read from the pinned image). A Debezium slot is exactly that, so with `walLevel: logical` 2.8.0 also writes `ignore_slots: [{type: logical}]` into `bootstrap.dcs` (only then, so the default render is unchanged). Existing clusters need it patched in with the wal_level change (the README's PATCH sets both). Proven live: with it the slot survives an in-place restart; with it PATCHed out Patroni dropped the slot. It must stay even with failover slots — `_drop_incorrect_slots` runs on replicas too and would try to drop the synchronized copies.
- **Logical slots follow a switchover through PostgreSQL 17 failover slots, not Patroni permanent slots.** With
  `walLevel: logical` the chart sets `hot_standby_feedback` and `sync_replication_slots` (local AND bootstrap DCS
  parameters; local alone is enough — measured with them removed from the DCS); Patroni 4.0.4 already puts
  `dbname=postgres` in `primary_conninfo` (`config.py`), and its `repl` user is enough for the slot-sync worker.
  The client must create the slot with failover (debezium-server 1.3.0 `slot.failover`). Permanent slots were
  rejected: Patroni would create the logical slot at bootstrap, before any publication exists — the same
  "slot older than its publication" wedge debezium-server 1.2.0 had. Measured locally (rendered start script,
  Patroni 4.0.4 + PG 17.5 from the pinned image, etcd, HAProxy, Debezium 3.0.8): 400 rows across switchover →
  switchover back onto the former leader → leader container stop: 0 missing, 2 duplicates; the same switchover
  with a non-failover slot lost 12 rows (≈6 s), which is what the live test saw. [UNPROVEN live]
- **A former leader's own logical slots are dropped once it is a replica.** PG 17 refuses to sync over a
  non-synchronized slot of the same name (`exiting from slot synchronization because same name slot … already
  exists on the standby`, measured), and the stale slot is what wedged Debezium in the 1.1.0 live test
  (`can no longer get changes from replication slot`). A background loop in the start script (30 s, only with
  `walLevel: logical`) drops `logical AND NOT synced AND NOT active` slots when `pg_is_in_recovery()`; a synced
  slot cannot be dropped on a standby anyway. A promoted synced copy keeps `synced = true`, so it simply resumes
  syncing after the next demotion.
- **`synchronized_standby_slots` is deliberately NOT set.** It would stop a failover slot from getting ahead of
  the standbys (the only guard for an UNPLANNED failover with replication lag, where the client may already have
  read changes the new leader never received), but PG 17 has no quorum form: the leader's logical walsenders
  wait for every listed standby, so any replica being down stalls CDC, and the list differs per member. Planned
  leader changes (switchover, rolling restart, the preStop switchover) lose nothing without it. Open decision.
- **2.8.0 stopped writing the password into `bootstrap.dcs.postgresql.authentication`.** Everything under `bootstrap.dcs` lands in etcd and is served by `GET :8008/config` with no authentication (no `restapi.authentication` is configured), so through 2.7.0 the superuser password was readable by anything that could reach port 8008. Patroni drops `authentication` from the dynamic config anyway (`_safe_copy_dynamic_configuration`), so removing it changes nothing functionally; the LOCAL `postgresql.authentication` (still rendered) is what Patroni uses. Existing clusters keep the stored copy until `PATCH /config {"postgresql":{"authentication":null}}` (README). The REST API was also unauthenticated for writes through 3.2.0; 4.0.0 closes it (below).
- **Pre-existing, not fixed in 2.8.0:** `pgbouncer.enabled: true` with `proxy.enabled: false` creates the HAProxy workload (its `if` is `proxy OR pgbouncer`) but the policy grants `reveal` on its startup secret only `if proxy.enabled`, so HAProxy never starts. The 2.8.0 wizard blocks that combination with a warning rule.
- **2.8.0 is the first version with a `wizard.yaml`.** It binds `etcd.*` as ordinary fields (no etcd import), so a parent such as `cdc-pipeline` can import it (nested imports are not supported).
- **2.8.1 is an image bump for pgvector CVE-2026-103484** (`patroni-postgres` 0.7 → 0.8: PGDG `postgresql-{13..17}-pgvector` 0.8.0 → 0.8.7, plus refreshed ca-certificates/curl; nothing else differs in the image). `pg-ha.validateImage` (mirrored in the wizard) refuses `controlplanecorporation/patroni-postgres` tags `0.1`-`0.7` (optional `docker.io/`, optional patch), because the wizard stores `image` in release values and an `upgrade -f` would keep the old one. Other registries, digests and non-version tags pass. `\dx` reports the old `vector` version until `ALTER EXTENSION vector UPDATE;` per database.
- **2.8.1 also fixed the chart-upgrade write outage (HAProxy startup).** Through 2.8.0 the proxy's start script waited for EVERY Patroni member to answer :8008 (600 s timeout) and the proxy had no readiness probe. Every chart upgrade redeploys the proxy (the tags change) while Patroni rolls, so the new proxies were counted ready, the old ones retired, and the new ones sat in the gate: **125.6 s of refused writes** with the leader untouched (measured 2026-10-23). 2.8.1 waits at most 60 s for ANY member, re-resolves server names at runtime (`resolvers mesh`, as pgedge), and has a readinessProbe on `/stats` :8405 (HAProxy listening). Measured 2026-10-26: 2.8.0 → 2.8.1 cost 3.2 s + 2.4 s (the planned switchover only), a proxy redeploy with a member hung cost 0 s, three hang failovers 70-75 s (Patroni's lease; the proxy adds < 1 s) with 0 proxy restarts. The `replica-N` names resolve to stable per-replica mesh VIPs (pod IPs change on reschedule, the VIPs do not); on a cold install the mesh can answer a placeholder for a few seconds, which runtime DNS heals (measured on timescaledb-highly-available).
  - **Readiness must NOT be `/healthz` :8404** (false whenever no leader is routable): tried first; in hang failovers the platform restarted proxy replicas after the leaderless window while clients were still routed to them (timescaledb-highly-available: 155 s instead of 70 s).
  - HAProxy (3.0) starts every server as UP until its first check (~1-3 s; `timeout check 5s` for a member whose :8008 hangs). The 5 s `initialDelaySeconds` covered it in every run — do not shorten it; `init-state down` needs HAProxy 3.1+.
- **3.0.0 moves new clusters to PostgreSQL 18; existing clusters keep 17.** Through 2.8.1 `bin_dir` was hard-coded to 17. The start script now picks the major: the data directory's `PG_VERSION`; else, when etcd has `/{release}/{release}/initialize`, the major a running peer reports at `:8008/patroni` (`server_version`; waits 24 x 5 s, then exits 1 so the container retries); else the newest bundled (18). A major missing from the image exits 1 naming the bundled majors. Proven live 2026-11-20: 2.8.1 → 3.0.0 kept all members on 17.12 with data, amcheck and pgvector KNN intact (one 4.6 s write gap when the leader moved); a 4th member with an empty volume joined on 17; fresh installs run 18.7; `:0.8` on an 18 cluster exits with the bundled-majors message. Every shipped version ran 17, so the dropped PG 13 binaries strand no one.
  - **Spilo's locale archives** (`/usr/lib/locale/locale-archive.18`/`.22`, used through `/run/locale-archive`) belong to no package, and the libc upgrade deletes them, which makes `initdb` fail on `en_US.utf8`. The Dockerfile restores them byte-for-byte; the start script does not run Spilo's `launch.sh`, so `.22` is always the archive in use, as in 0.8.
  - **17 → 18 for an existing cluster** is a documented dump/restore into a second release (`pg_dumpall | psql`, proven live). Spilo's `inplace_upgrade.py` was not adopted: it expects Spilo's own config layout, which this chart does not use.
  - `pg_dumpall` refuses newer servers, so a `17.x.x` logical backup image fails against an 18 cluster (`server version mismatch`, proven); 18.2.0 backs up both.
- **3.0.0 fixed the drift:** the six probe fields and the logical backup cron's `defaultOptions.timeoutSeconds: 5` are declared (drift-diff clean, 2026-11-20). The first no-op upgrade after an install still reports the identity and volumesets `Updated` once; later ones are `Unchanged`.
- **WAL-G restore (3.0.0):** `backup.walg.restore` creates a NEW release from another prefix in the same bucket via a Patroni custom bootstrap (`wal-g backup-fetch`, `restore_command` reading the source prefix, optional `targetTime`, promote); the major comes from the backup's `pg_version`. Proven live: PITR from PG 18 stopped between two write phases (timeline 2), full replay from a 2.8.1 PG 17 source came up on 17, replicas cloned, new backups under the new prefix, drift clean. Not in CI (needs a second release).
- **Open:** Patroni `quorum` synchronous mode is not offered.
- **3.1.0: volume snapshots are scheduled, daily at 03:00 UTC by default** (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`pg-ha.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. **The bundled etcd subchart's volume set (etcd 1.4.2) still has no schedule**; it follows when etcd's own fix ships and this chart bumps etcd.

- **etcd volume snapshots (3.2.0, work item 5219):** the etcd subchart moves 1.4.2 → 1.5.0, whose volume set renders `snapshots` with a daily `0 3 * * *` schedule, 7d retention and a final snapshot (through 1.4.2 none was ever taken). Exposed as `etcd.volumeset.snapshots.schedule` (`""` = off) + `retentionDuration` in values, README and the wizard (advanced; the subchart enforces at most hourly at render).
- **Adopt an existing data volume (3.3.0, work item 5877):** `adopt.volumeset` mounts an existing ext4/xfs volume set instead of creating one; `adopt.dataDirectory` is the data directory relative to the volume root (`""` = root). Replica 0 moves it to `pgdata` (rename, PG_VERSION last so a restart resumes), sets the secret's superuser and `repl` (single-user mode, before Patroni) and takes the data over (Patroni does so only with a `bootstrap` section present); replicas > 0 never initialize and wait, then basebackup. Patroni writes `postgresql.pg_hba` in this mode (initdb-equivalent rules). Proven live on PG 15 data from a standalone `postgres:15` workload (`PGDATA=.../pg_data`): same system identifier and row digest, two streaming replicas, switchover kept the data, proxy login with the secret's password. Also proven with the data at the volume ROOT (`dataDirectory: ""`) beside a root-owned `lost+found`: the data moved into `pgdata`, `lost+found` stayed at the root, all three members match the source's system identifier and digest. Wizard (test console): the adopt fields and both mirrored rules block Next; `dataDirectory` sits with `volumeset` in the Advanced group. Platform: after the old workload is deleted, the install waits on "storage resources awaiting cleanup under a different bindingId" until the platform releases the volume set, then continues on its own. The adopted volume set is not part of the release (uninstall leaves it); changing `adopt.volumeset` on upgrade is blocked in the wizard only.
- **Readiness during a replica copy (3.3.0):** the platform restarts a container that is never ready within ~initialDelaySeconds + 30 x periodSeconds (~160 s here). Measured on 3.3.0 before the fix with a copy throttled to ~11 min: replica 1 restarted every 2m45s and restarted pg_basebackup from zero (9 attempts in 30 min, never finished) — so any copy longer than that never completed, adopt or not (scale-up, replaced volume). The readiness probe is now an exec that passes on Patroni /readiness OR state `creating replica`/`starting`; with it both throttled copies (648 MB at 1 MB/s) finished with no restart. Clients use the proxy (Patroni-driven), so readiness only gates platform rollout. Settings passed as `-c` flags by the old workload are not in the data (pg_stat_statements preload checked).

- **4.0.0: Patroni REST auth + closed internals (security 5592 §3, MAJOR).**
  - `restapi.authentication` = user `patroni` + the credentials secret's `password` (written to `/tmp/patroni_config.yml`, no new prerequisite). Unsafe endpoints (PATCH/PUT `/config`, POST `/switchover`, `/failover`, `/restart`, `/reinitialize`, `/failsafe`, `/reload`) need it; GETs do not (probes, HAProxy check, `/config`, `/metrics`, wal-g `/primary`). In-chart callers (the preStop switchover and the synchronous `PATCH /config`) give the credentials to curl on stdin (`-K -`, escaped), never in argv; README examples use `patronictl edit-config`. Read from Patroni 4.1.0 source in `patroni-postgres:0.9`: `@check_access` guards `do_POST_failsafe`, and `PatroniRequest` sends `restapi.auth` on member-to-member calls, so failsafe keeps working (live row). `patronictl -c` uses the same file.
  - With HAProxy or PgBouncer on (default), the Patroni workload firewall is `workload-list` of the release's own workloads; with both off, the members are the entry point and keep `internal_access` (own workloads appended under `workload-list`; pml 3.0.0 shape). Own workloads = `pg-ha.patroniAllowLinks` (Patroni, HAProxy, PgBouncer, logical backup, each gated on its toggle, sorted). `internal_access` otherwise governs HAProxy and PgBouncer; under `workload-list` HAProxy also gets PgBouncer and the logical backup appended (`pg-ha.proxyAllowLinks`; 3.2.0 left that to the user and the wizard warned).
  - etcd (still the published 1.5.0) gets `workload-list` [etcd, Patroni] from a parent override of the subchart's `etcd.validateReplicas` (first line of its workload.yaml; parent defines win, independent of render order; pml 3.0.0 precedent). The override re-implements the replica check (mirrored by a wizard rule) and `set`s `.Values.internal_access`. FAILS CLOSED: `values.yaml` sets `etcd.internal_access` to `workload-list` with an empty list (`yamlOnly` in the wizard), so if a future etcd renames the helper, etcd admits nobody and CI goes red. Re-check the helper on every etcd bump.
  - **8008 stays READABLE GVC-wide (live 2026-12-08, test-gvc-3).** The platform lets any in-GVC workload reach a container's `metrics` port on the `replica-N` names whatever the firewall list says (throwaway repro: closed `replicaDirect` stateful, 8008 as metrics → 200 via `replica-0.…`; 8009 and the service name → 000). Patroni serves `/metrics` on its REST port, so `/config`, `/cluster`, `/patroni`, `/metrics` answer an outsider; writes get 401. 5432 and etcd are closed. timescaledb (no metrics block) is closed on 8008 too. Keeping both the platform metrics and a closed 8008 has no chart-level fix; the claim was narrowed instead. The E2E check probes 5432.
  - 3b: no DCS password since 2.8.0; the README's manual cleanup is now `patronictl -c /tmp/patroni_config.yml edit-config --force -s postgresql.authentication=null` (no password in argv; no auto-cleanup here, unlike timescaledb 2.0.0).
  - Breaks direct-to-member and direct-to-etcd clients (README "Upgrading from 3.x"); every bundling app uses the proxy. Open: etcd RBAC as a later opt-in; app templates pick 4.0.0 up at their next bump.
  - E2E: `rest-api-needs-auth`, `dcs-has-no-password`, `patroni-refuses-other-workloads` (from the etcd container), `etcd-refuses-other-workloads` (from HAProxy, perl), all `since: 4.0.0`; upgrade from 3.2.0 and 2.8.1; the `sync` variant and `synchronous-setting-applied` on the 2.8.1 upgrade prove the authenticated sync PATCH.

## 4.0.2 (2026-12-28, work item 5729)

Image-only patch from 4.0.1: PgBouncer `edoburu/pgbouncer:v1.25.2-p0` (CVE-2026-6665 in 1.25.1); HAProxy `haproxy:3.0.33` (3.0 LTS; 2.9 is end of life and carries CVE-2026-55203; same config, `haproxy -c` clean). No value or template changes; upgrades in place.

## 4.1.0 (2026-12-31, work item 6113)

Defaults render as 4.0.2. Logical backup image `postgres-backup:18.5.0` (was 18.2.0): bucket dumps are now verified and get a `.manifest.json`; the job reads the stored object back, which the documented policies already allow.

- **`backup.provider: volume`** (logical mode only; the chart refuses it with `wal-g`): dumps go to a shared volume set `{release}-postgres-ha-dumps`, folder `{release}-postgres-ha`. No bucket, credential or outbound access. The backup job prunes after each backup (`backup.retention.keepDaily` 7, `keepWeekly` 4, `maxAgeHours` 36; these apply to `volume` only, buckets still use lifecycle rules).
- **`backup.volume.capacity`** (10), **`keepOnUninstall`** (true), **`existingVolumeset`** (""). A kept volume set blocks a fresh install under the same release name unless `existingVolumeset` names it.
- **Restore job** `{release}-postgres-ha-restore` (suspended cron, logical mode, every destination): `cpln workload cron start ... --location L`, options by `--env`: `RESTORE_DUMP`, `RESTORE_FROM`, `RESTORE_ALLOW_UNVERIFIED`, `RESTORE_ALLOW_NONEMPTY`. It replays through HAProxy into the leader and leaves the superuser AND Patroni's `repl` role as the target has them (`RESTORE_KEEP_ROLES=repl`): both share the secret's password, so a dump from a release with another password would otherwise stop replication.
- **`capacityAI`** (false) on the Patroni workload. On, a floor past 4:1 is accepted (100m under 1 CPU); switching it restarts the members one at a time.

Troubleshooting: backup fails with `Disk quota exceeded` = volume full, `cpln volumeset expand {release}-postgres-ha-dumps --gvc G --location L --new-size N` (the value alone only sizes a new volume). `RESTORE FAILED: no verified backup in ...` on a release that adopted a volume set: pass `--env RESTORE_FROM={old release}-postgres-ha`.

Tested live (2026-12-31): volume backup; restore into a second release with another password through `existingVolumeset` (rows and checksum equal, both replicas streaming afterwards); rendered vs stored clean; Capacity AI on by upgrade with data. Not run live: restore from a bucket; multi-location (`global.locations`) with a volume set.

