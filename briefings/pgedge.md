# pgEdge — maintainer briefing

**What it is.** pgEdge Distributed PostgreSQL (PG 19 + Spock 5.0.15): multi-master replication across locations,
every node writable. Open source (PostgreSQL License; Spock and the pgEdge "standard" image are free). Deploys into
an existing GVC, creates none (2.0.0+). **5.0.0 is a hardening release:** the application user is no longer a
superuser, DDL replicates (Spock AutoDDL), new and rebuilt nodes copy the cluster (Z0DAN `add_node`), and a node
serves applications only while it is in sync. 4.x and older move to 5.0.0 by backup + restore into a new release.
**5.0.1:** user and database names accept letters, digits and `_` in any order (generated hex/alphanumeric values; 5.0.0
refused a leading digit or capitals), Spock 5.0.15, and a never-synced node logs "has not been in sync with a peer yet".

**Use cases.** Multi-region SaaS writing near users · low-latency regional reads · surviving a whole-region loss.

## Architecture (`app → PgBouncer → local HAProxy → pgEdge node`, one set per location)
| Resource | Notes |
|---|---|
| `-pgbouncer` (standard, 2–4/location) | The only client endpoint, `RELEASE-pgbouncer.GVC.cpln.local:5432`; follows `internal_access` |
| `-pgedge-proxy` (standard, 2/location) | HAProxy: local node-0 → local nodes → remote nodes; `shutdown-backup-sessions` on failback so a location writes to one node. Accepts only PgBouncer |
| `-pgedge` (stateful) | PG + Spock, full mesh, `replicaDirect`. Accepts only the release's own workloads. A start script does setup, then a 15 s monitor loop owns the app gate, joins, rebuilds and slot clean-up |
| `-pgedge-backup` (cron, optional) | Backup by default, restore with `--env PGEDGE_ACTION=restore`. Runs in `locations[0]` only |
| 3–4 identities + 4–5 policies | one identity per workload; only nodes + backup reveal the admin secret; nodes `view` the install GVC; only backup has cloud access |

## Key knobs (shipped defaults)
`locations` 3×3 · `image` `pgedge-postgres:19.0-spock5.0.15-standard-2` · `postgres.credentialsSecretName`
(username/password/database) · `postgres.adminCredentialsSecretName` (password, for `pgedge_admin`) ·
`postgres.maxSlotWalKeepSize` 4GB · `volumeset.autoscaling.enabled` true · snapshots daily 03:00 / 7d ·
`pgbouncer.poolMode` transaction, 20 × 2–4 · `proxy` 2/2 · `internal_access.type` same-gvc · `backup.enabled` false.

## How 5.0.0 works (the parts that bite)
- **Two roles.** App user: NOSUPERUSER, owns schema `public`, CONNECT/CREATE/TEMP on its database only; the database
  is owned by `pgedge_admin`. Admin sessions pin `search_path=pg_catalog,pgedge` via PGOPTIONS and the node DSNs
  (not a role setting: that reached Spock's apply workers). dblink lives in schema `pgedge`, no PUBLIC execute.
- **App gate.** `pg_hba` includes `pgedge_gate.conf`, rewritten closed at every boot; the monitor opens it only when
  the node is in sync with every reachable peer. Open = `host all <app>` (HAProxy's `pgsql-check` logs in to a
  database named after the user; restricting the line to the app database marked every node DOWN).
- **Joins.** One at a time cluster-wide (advisory lock 728374 on the first formed member), all members reachable
  first. A `pgedge-joining` marker makes a join cut short by a restart redo itself from a clean directory (found
  live: a rollout during a join left a node waiting forever). After `add_node`: sequences set to the source's
  positions, unpopulated matviews refreshed, the guard event trigger recreated (pg_dump of the source carries it).
- **Rebuilds.** `/pgvol/pgedge-reseed` moves the data to `/pgvol/pgdata.before-reseed` (kept until a join succeeds).
  Triggers: a slot the node depends on is gone/invalidated, a peer holds a newer in-sync epoch (unix time, 300 s
  slack: the volume was restored from a snapshot), an interrupted join, or an operator. Last resort when every node
  needs a rebuild: `ALL_NODES[0]` reopens after 5 min, only if every node is reachable.
- **Guard.** An event trigger refuses app DDL that puts a function in a CHECK, domain, index expression, partition
  key, generated column or ALWAYS/REPLICA trigger unless it is a plain built-in or an extension's (built-ins that run
  SQL text, e.g. `query_to_xml`, and ones the app cannot EXECUTE are refused too). Functions are read from the stored
  expression trees (pg_depend omits pinned built-ins). A join refuses to copy while any exist. `ALTER EXTENSION` and
  `CREATE/DROP INDEX CONCURRENTLY` (Spock does not replicate them) are refused for the app.
- **Sequences.** Not replicated. The monitor loop of every serving node raises sequences that feed an indexed integer
  column to the highest value present, so a failover/failback does not reissue ids (found live: minutes of duplicate
  keys before). Two nodes writing at once still collide → README pushes `uuid` or Snowflake ids.
- **Server settings (every start, SERVER_OPTS).** Preload `spock,snowflake,pg_stat_statements,pgaudit` (pg_cron not:
  jobs would run on every node; lolor not: Z0DAN refuses a database with it). `snowflake.node` = location index × 16
  + replica + 1 (so never reorder `locations`). `max_worker_processes=64`, `max_active_replication_origins=40`
  (PG18+ default 10 capped a node at 10 peers), `spock.save_resolutions=on`, `checkpoint_timeout=15min`. Render +
  wizard cap: 16 nodes in all locations.
- **Join (zodan.sql).** Spock 5.0.14's script with main's 9f982034 fix backported (issue #782): 5.0.x warned and went
  on after a 3-min wait for the initial copy, then moved peers' slots past rows the new node never got. Phases 6/7
  now wait for the copy with no overall limit and fail after `spock.sync_timeout` without visible progress; start.sh
  sets it to 1800 s in the join session (an index build or the source's schema dump shows none for minutes), and the
  backported reader uses `current_setting` (5.0.x does not define the GUC, so `pg_settings` never lists it).
  A failed copy (e.g. the mesh dropping the first connection after a restart) now stops the join → re-seed → retry.
- **Join traps.** add_node refuses a new database holding ANY table (so the chart keeps none: the restore window is a
  sequence), and its schema restore stops at the first object that exists: start.sh drops all three guard event
  triggers before add_node and recreates them after. CI `new-node-joins` (scenario `[join]`, 4 → 5 nodes) proves a join.
- **Egress.** Nodes have no internet egress; the GVC read via `$CPLN_ENDPOINT` and replica DNS still work.
- **Restore** runs as the app user except extensions (rebuilt from validated TOC names) and extension config rows
  (the job's own COPY); trigger/RLS toggles are generated by PostgreSQL. Part-way failure retry = per-node drop with
  DDL replication off (README).
- **Names (5.0.1).** `^[A-Za-z0-9_]{1,63}$`; pg_hba keywords (`all`, `sameuser`, `samerole`, `samegroup`, `replication`,
  any case) and `postgres`/`pgbouncer`/`pgedge_admin`/`template0`/`template1` refused at boot. SQL quotes them
  (`format('%I')`, psql vars); pg_hba.conf, HAProxy `pgsql-check user` and the PgBouncer `[databases]` key take them
  raw. Spock turns capitals in the database name into `_` in slot names (`MyApp_1` → `spk__y_pp_1_…`): consistent
  across nodes and joins.
- **Passwords** are set at every boot via `\getenv` (never argv); the first restarted node pushes the app password
  to peers. Order: rotate → force-redeploy pgedge → force-redeploy pgbouncer. `username`/`database` are recorded in
  `pgedge-v5` and a change refuses to start.

## Measured (5.0.0 rounds, test-gvc-2 1×3 + test-console-ml 2 locations)
- Backup → wipe → restore: identical fingerprint on all nodes (partitioned, capitalized, enum, function, matview,
  sequences, unlogged, no-PK, extension-member tables); a 4.0.0 dump restores into 5.0.0. ~55–80 s each.
- App → superuser attempts refused: `public.pg_read_file` shadowing (0 admin calls after the fix), ALTER DATABASE,
  dblink, template1, malicious dump (data loaded as the app, triggers off and restored).
- Snapshot rewind detected in 15 s and rebuilt; slot invalidation (64 MB cap) rebuilt; scale 3→4 joins with data,
  4→3 forgotten ~10 min later; location add cross-region ~1.5 min per node.
- Rolling upgrade under load (new connection per write + one long session): a few seconds of errors at node-0's
  restart, 0 duplicate keys; node 1/2 restarts and a rebuild under load: 0 errors. Partition (subscriptions
  disabled both ways, conflicting writes) healed and converged in ~13 s, last-update-wins. Whole-cluster stop/start:
  identical fingerprint, ~2 min to the first serving node.
- Blind README-only user run: CRUD/ORM patterns, failover, rebuild, rotation and scale 3→4→3 all kept data identical.

## Traps
- **No in-place upgrade from ≤ 4.x:** nodes hold on a data dir without `pgedge-v5` (nothing changed on disk); the
  wizard blocks it; render-time fails for 1.x–2.x keys point at "Upgrading from 4.x".
- **PostgreSQL major moves = backup + restore into a new release.** The major boot guard (CI `guard-holds`)
  holds a node whose data major differs from the image. pgEdge's own rolling path (Zodan add-node on the new
  major, retire old nodes) does not fit this chart: every node shares one `image`. A future major could add a
  per-location image override to allow it.
- **App DDL with `spock.enable_ddl_replication`/`include_ddl_repset`/`allow_ddl_from_functions` off is refused**
  (event trigger; CI `refuses-unreplicated-ddl`). The restore job opens an admin-only window
  (sequence `pgedge.unreplicated_ddl_until` = end epoch, not a table: add_node refuses a database holding any table; closed on exit, lapses at the job deadline) to apply the schema per node.
- Nodes run PostgreSQL under a bash PID 1: SIGTERM → fast shutdown (no crash recovery after a rollout); if the
  background daemon dies, PostgreSQL is stopped and the container restarts. `/dev/shm` is a scratch volume.
- Rotation: redeploy nodes and PgBouncer together; the old password works until PgBouncer restarts, then about a
  minute of mixed failures while old and new PgBouncer replicas overlap (sequential redeploys gave ~10 min).
- **No-PK tables are accepted** (AutoDDL puts them in `default_insert_only`): UPDATE/DELETE diverge silently. README only.
- **Non-PK UNIQUE** is per node: concurrent same-value inserts on two nodes diverge (exception_log). README only.
- **Never restore one node's snapshot;** it rebuilds over it. Bucket write access = database write access.
- `multiZone` is one-way (true → false strands nodes; wizard error rule). Start scripts stay inline args, not secrets.
- **Missing secret** wedges silently — read `status.versions[].message` from `get-deployments`.
- **`cpln workload stop`/`start` resets the per-location autoscaling** to platform defaults (min 1/max 5/concurrency);
  `helm upgrade` with the same values restores it. README says to change node counts only with helm.
- Changing `replicas`/`locations` restarts every node first (topology lives in the chart secret); removed nodes are
  forgotten ~10 min after each node's own restart.
- No PgBouncer admin console (no `admin_users`/`stats_users`) since 5.0.0.

## Known minor items (future versions)
- PgBouncer and HAProxy autoscale on `rps`, which TCP traffic may not drive; `maxReplicas` likely inert.
- `max_connections=300` is fixed; many locations × PgBouncer replicas × `defaultPoolSize` can exceed it on the
  node every location falls back to. No render-time check.
- `shared_buffers`/`effective_cache_size` are not sized from the memory limit; `minMemory` 1Gi vs 4Gi limit.
- Node startup window is ~310 s (readiness 10 + 30×10); a crash recovery longer than ~240 s can loop.
- No `idle_in_transaction_session_timeout` / PgBouncer `idle_transaction_timeout`.
- Restore downloads the whole archive to ephemeral `/tmp` with no space check.
- initdb locale comes from the image; pin a builtin locale in a future major.
- `spock.exception_log` is never pruned; `daemon.err` grows; wait-for-own-address loop is silent.
- cpu:minCpu default is exactly 4:1; raising `maxCpu` alone is rejected by the API at install.
- Backups dump from locations[0] node-0, the node serving that location.
- HAProxy can reveal the whole app secret (needs only `username`); the app can stall a join with table locks.
- Backups are daily `pg_dump`s; every pgEdge deployer uses pgBackRest (in the image) with WAL archiving for PITR.
- No divergence check after a node/location is lost for good (Spock's catastrophic-failure guide uses ACE diff/repair).
- Deferrable PRIMARY KEY/UNIQUE constraints are skipped by Spock's conflict detection; the guard does not refuse them.
- `wal_sender_timeout` is the 60 s default (Spock docs 5 min, pgEdge Helm 5 s); unmeasured.
