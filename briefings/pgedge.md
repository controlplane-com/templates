# pgEdge — maintainer briefing

**What it is.** pgEdge Distributed PostgreSQL (PG 19 + Spock 5.0.14): multi-master replication across locations,
every node writable. Open source (PostgreSQL License; Spock and the pgEdge "standard" image are free). Deploys into
an existing GVC, creates none (2.0.0+). **5.0.0 is a hardening release:** the application user is no longer a
superuser, DDL replicates (Spock AutoDDL), new and rebuilt nodes copy the cluster (Z0DAN `add_node`), and a node
serves applications only while it is in sync. 4.x and older move to 5.0.0 by backup + restore into a new release.

**Use cases.** Multi-region SaaS writing near users · low-latency regional reads · surviving a whole-region loss.

## Architecture (`app → PgBouncer → local HAProxy → pgEdge node`, one set per location)
| Resource | Notes |
|---|---|
| `-pgbouncer` (standard, 2–4/location) | The only client endpoint, `RELEASE-pgbouncer.GVC.cpln.local:5432`; follows `internal_access` |
| `-pgedge-proxy` (standard, 2/location) | HAProxy: local node-0 → local nodes → remote nodes. Accepts only PgBouncer |
| `-pgedge` (stateful) | PG + Spock, full mesh, `replicaDirect`. Accepts only the release's own workloads. A start script does setup, then a 15 s monitor loop owns the app gate, joins, rebuilds and slot clean-up |
| `-pgedge-backup` (cron, optional) | Backup by default, restore with `--env PGEDGE_ACTION=restore`. Runs in `locations[0]` only |
| identity + 2 policies | reveal on chart secrets + both credentials secrets; `view` on the install GVC |

## Key knobs (shipped defaults)
`locations` 3×3 · `image` `pgedge-postgres:19.0-spock5.0.14-standard-1` · `postgres.credentialsSecretName`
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
- **Guard (S5).** Spock's join COPY runs as the superuser and evaluates CHECKs, domains, index expressions,
  partition keys, generated columns and ALWAYS/REPLICA triggers. An event trigger refuses app DDL that puts a
  non-extension, non-catalog function there; a join refuses to copy while any exist. Upstream issue drafted
  (not sent): the sync COPY should run as the table owner, as apply does.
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
- Resilience from 4.x still holds: node upgrades roll one replica at a time per location; node-0 loss ≈ 3 s of
  connect failures; 1 node per location = ~1 min write stop on upgrade.

## Traps
- **No in-place upgrade from ≤ 4.x:** nodes hold on a data dir without `pgedge-v5` (nothing changed on disk); the
  wizard blocks it; render-time fails for 1.x–2.x keys point at "Upgrading from 4.x".
- **No-PK tables are accepted** (AutoDDL puts them in `default_insert_only`): UPDATE/DELETE diverge silently. README only.
- **Non-PK UNIQUE** is per node: concurrent same-value inserts on two nodes diverge (exception_log). README only.
- **Never restore one node's snapshot;** it rebuilds over it. Bucket write access = database write access.
- `multiZone` is one-way (true → false strands nodes; wizard error rule). Start scripts stay inline args, not secrets.
- **Missing secret** wedges silently — read `status.versions[].message` from `get-deployments`.
