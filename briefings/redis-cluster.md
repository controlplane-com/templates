# Redis Cluster — maintainer briefing

**What it is.** A Redis Cluster (sharded, with replicas) on persistent volumes, with optional backups.
Distinct from the `redis` template, which is a primary/replica set with Sentinel.
Since 1.9.0 the default image is **`redis:8.12.2`** (was `redis:7.2`). Redis 8 is tri-licensed **RSALv2 / SSPLv1 /
AGPLv3** (the user picks one); the AGPLv3 option makes it free, OSI-licensed software, which our license rule
accepts (free to self-host, no registration, nothing feature-gated). Redis 7.2 was the last BSD-3 release, so
this is a license change for users who care; Valkey (BSD-3) stays one knob away.
Since 1.6.0 it runs **Redis (default) or Valkey** — one `engine` knob, chosen at install.
Since 1.7.0 the password can come from a **user-created dictionary secret** (`redis.auth.fromSecret`,
recommended) as well as the inline `redis.password` (unchanged, stored in the release). Parity with `redis`. Valkey is the
BSD-3-Clause fork of Redis 7.2 stewarded by the Linux Foundation; no paid edition exists, so nothing in it
is feature-gated.

**Common use cases.** Caches and key/value workloads whose dataset or throughput exceeds one node, where the
client can speak the Redis Cluster protocol and follow `MOVED`/`ASK` redirects.

## Architecture

| Resource | Notes |
|---|---|
| workload (stateful) | `replicas` nodes forming the cluster |
| volumeset | per-node persistence (AOF on); daily snapshots kept 7 d + a final snapshot on delete from 1.8.0 (no `snapshots` block through 1.7.0) |
| secret `-config`, `-start-script` | cluster config and the startup/bootstrap script |
| secret auth *(optional)* | `REDIS_PASSWORD`, created **only** when an inline `redis.password` is set |
| user secret *(optional, prerequisite)* | dictionary, key `password` by default; read via `cpln://secret/` env, never rendered (1.7.0+) |
| workload backup (cron, optional) | backup to S3 or GCS |
| identity + policy | `reveal` on this release's secrets, plus exactly the user's password secret when `fromSecret` is on; bucket-scoped cloud binding when backups are on |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `engine` | `redis` | `redis` \| `valkey`; picks which image knob is read. **1.6.0+** |
| `valkeyImage` | `valkey/valkey:8.1.13` | used for every node when `engine: valkey`, at which point `image` is ignored entirely |
| `image` | `docker.io/redis:8.12.2` | used only when `engine: redis`; `docker.io/redis:7.2` through 1.8.2 |
| `replicas` | `6` | **minimum 6** — three shards each with one replica |
| `port` | `6379` | |
| `cpu` / `memory` | `200m` / `250Mi` | per node; the default is small for a cache |
| `redis.auth.fromSecret.enabled` / `.name` / `.passwordKey` | `false` / `""` / `password` | recommended auth; the chart `fail`s on both options at once, or on an empty name/key. **1.7.0+** |
| `redis.password` | unset (commented) | inline auth, less secure — **auth is off by default** |
| `internalAccess` | — | the only access control when no password is set |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | `""` = no scheduled snapshots; more often than hourly fails at render (`redis-cluster.validateSnapshots`, mirrored in the wizard). **1.8.0+** |
| `backup.enabled` | `false` | |

## What 1.8.0 changed

- The volume set gets a whole `snapshots` block for the first time (work item 5219): `createFinalSnapshot: true`, `volumeset.snapshots.schedule` (daily 03:00 UTC) and `retentionDuration` (7d). Through 1.7.0 no snapshot was ever taken, not even on uninstall. CI baseline 1.8.0 upgrades from 1.7.0 and 1.4.3.

## Troubleshooting traps

- **1.4.2 and older cannot start a node on today's `redis:7.2`.** They announce a hostname as `cluster-announce-ip`, which Redis 7.2.14+ refuses: exit 1 with zero log lines (reproduced 2026-10-26; fixed in 1.4.3). A customer on 1.1.0/1.2.0 crash-loops on the next restart, and 1.3.0 renamed every resource (`{release}` → `{release}-redis-cluster`), so upgrading in place does not carry the data. Maintainer ruling 2026-10-26: old versions are documented, not fixed; the README says to install a new release and move the data.

- **Authentication is OFF by default.** No `requirepass`, so anything `internalAccess` admits has full access.
  This is why the credential audit did not flag it — there is no weak default password because there is no
  password at all. An inline `redis.password` creates the auth secret and is written into the config secret
  (`requirepass`/`masterauth`) at RENDER time, so it lands in the release. The 1.7.0 secret option does not:
  `REDIS_PASSWORD` is a `cpln://secret/{name}.{key}` env var and `scripts/redis-start.sh` appends
  `requirepass`/`masterauth` to the container-local `redis.conf` at START, only when the copied config has no
  `requirepass` line (so inline mode is untouched). The script stays a mounted secret rather than going inline:
  that secret already exists and is already granted in 1.6.0, so the upgrade needs no new reveal grant for it.
  The start script rejects a password with whitespace or quotes (`FATAL` in the logs) — a config value is one
  unquoted token; the inline path has the same limit, enforced only by the wizard.
- **Rotating the password secret needs `cpln workload force-redeployment`** (a `cpln://` reference never
  re-resolves on its own). Nodes then restart one at a time and replication between old- and new-password nodes
  can fail until the rollout completes — expected from `masterauth`, not yet measured on a live cluster.
- **A missing password secret wedges silently**: zero log lines; the reason is only in
  `status.versions[].message` from `get-deployments`.
- **1.6.0 → 1.7.0 inline render is identical except the start-script secret** (the new no-op block) and the
  chart-version tags.
- **`replicas` is effectively pinned at 6.** Three masters for quorum, each paired with a replica. Raising it fails too: a built-in org quota caps replica-direct workloads at 6, and `replicas: 8` is rejected at apply (`quota: replicas-per-replica-direct-workload`). Measured 2026-08-26.
- **Clients must speak the cluster protocol.** A plain Redis client pointed at one node gets `MOVED`
  redirects it does not follow. This is the most common "it does not work" report, and it is a client
  problem, not a deployment one.
- **Not interchangeable with the `redis` template.** That one is primary/replica with Sentinel and a single
  write endpoint; this one shards the keyspace. Migrating between them is a data migration, not a values
  change.
- **The engine is an install-time choice.** On `redis:7.2` (1.8.2 and older) a live switch to Valkey carried all 48 keys across; from 1.9.0 the default `redis:8.12.2` writes RDB 17 and a Valkey 8.1.9 node exits with `Can't handle RDB format version 17` (measured locally 2026-12-30). **The failure is nearly invisible: the start script discards server output, so `cpln logs` returns zero lines and the deployment message is empty.**
- **The block is asymmetric, and both directions are UNTESTED on-platform.** The sibling `redis` build
  measured valkey→redis loading cleanly (a Valkey-written AOF read by `redis:8`), and redis→valkey failing.
  Neither direction has been exercised on Control Plane, and this chart adds cluster state (`nodes.conf`,
  slot ownership) on top of the key data, so do not treat either as a migration path without a test round.
- **`INFO` reports `redis_version:7.2.4` under Valkey** for client compatibility. To tell what is actually
  running read `server_name:valkey` and `valkey_version`. Anything that version-gates on `redis_version`
  will believe it is talking to Redis 7.2.
- **Only the Debian-based Valkey tags work.** `scripts/redis-start.sh` is `#!/bin/bash` with `[[ ]]` tests and
  the readiness probe execs `/bin/bash` — the `-alpine` tags have no bash. The pinned Debian tag ships bash
  5.2.37.
- **No script, config or probe changes were needed for Valkey**, because the image ships `redis-server` /
  `redis-cli` / `redis-sentinel` compatibility symlinks (Valkey's own `make install` default). That is an
  upstream *default* that a future major could flip, which is why `valkeyImage` is pinned to an exact tag —
  re-run the symlink and bash probes before bumping it.
- **The marketplace card shows the Redis version even for a Valkey install.** `appVersion` is a chart
  constant (`"8.12.2"` from 1.9.0) and cannot follow a values knob.
- **The default `250Mi` per node is a floor, not a recommendation.** A cache sized at the default will start
  evicting almost immediately under real load.
- **`POD_NAME` is injected by the platform**, equal to the replica name (measured: `POD_NAME=test-rcv-redis-cluster-0`), despite `inheritEnv: false` and it being undocumented. `scripts/redis-start.sh` derives its ordinal from it, so the cluster forms only because of this undocumented behaviour. `CPLN_NAME`, `CPLN_MAIN` and `KUBERNETES_*` are injected too.
- **`port` was broken in every version up to 1.5.0 and is fixed in 1.6.0.** Any non-default value crash-looped every node forever: the readiness probe ran a bare `redis-cli ping` (always 127.0.0.1:6379) and six local calls in `redis-start.sh` had the same defect, while the cluster bus was hardcoded to `16379` instead of `port + 10000`, leaving gossip undeclared. All seven sites now pass the configured port and the bus is derived. At the default 6379 the render is unchanged, so existing installs are unaffected.
- **The readiness probe now requires an actual `PONG`.** `redis-cli ping` exits 0 even on `NOAUTH Authentication required`, because it treats an error *reply* as a successful round trip — so before 1.6.0 a password-protected cluster reported ready even with the wrong password. The probe proved "a Redis is listening", not "this node is usable". Piping to `grep -q PONG` fixes it; verified with three controls (no auth → 0, correct password → 0, wrong password → 1, and the old form → 0 on NOAUTH).
- **Bootstrap DNS race, fixed in 1.6.0.** `--cluster create` re-resolves every peer hostname after the ping loop has already passed; a name that briefly stops resolving produced `Invalid IP address or hostname specified`, which `set -e` turned into a container exit. Measured swinging from 1-2 restarts to 7 with a ~20 min recovery and a transient `cluster_state:fail`, on DEFAULT installs — the failure most likely to be mistaken for a broken template. Now a bounded in-process retry (12 × 5 s) that still exits non-zero when genuinely exhausted, so a real misconfiguration stays loud.
- **Server output reaches `cpln logs` from 1.9.0** (1.8.2 and older ran `redis-server … > /dev/null 2>&1`, so a node that could not start left no log line). See 1.9.0 below.
- **`ready: true` does not mean the cluster exists**, and the create-retry widens that window to about a minute. The probe only asks the local server for a PONG. It CANNOT be tightened to require `cluster_state:ok`: the cluster is not created until all six nodes are up, and the workload uses `scalingPolicy: OrderedReady`, so a probe waiting on cluster state would deadlock the rollout. Diagnose with `CLUSTER INFO`, never the ready flag.
- **A rolling restart makes each node's own name unresolvable for ~2 min** (measured 1.8.2 and 1.9.0, 2026-12-30): the platform withdraws the per-replica name, sends SIGTERM ~36 s later, and the replacement container starts ~70 s after the old one exits (stateful pod replacement); then ~15 s to ready and DNS. This part is platform-side and the same on both versions. What 1.9.0 changed is the shard: see below.
- **Known drift, pre-existing since 1.6.0 (deferred):** `rolloutOptions.maxUnavailableReplicas` is dropped by the
  API on this stateful workload and `terminationGracePeriodSeconds: 90` is backfilled.
- **The start script runs `set -f`**: `$AUTH_PARAMS` is unquoted, so without it a password such as `/e*/..` globs
  to a path and the node never passes its health wait (proven locally 10-22).
- **1.8.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.

## What 1.8.1 changed

- `backup.schedule` renders quoted (work item 5588). Through 1.8.0 it rendered unquoted, so a schedule starting with `*` (`*/5 * * * *`) failed at render with a YAML error; the default and digit-leading schedules always worked.
- Drift fix found in the 1.8.1 live round: the workload no longer sends `rolloutOptions.maxUnavailableReplicas` (the API drops it on `stateful`) and declares `terminationGracePeriodSeconds: 90` (the API backfills it). Stored spec unchanged; drift-diff clean.

## 1.8.2 (2026-12-29, work item 6103)

Image-only patch from 1.8.1: backup image `redis-backup 1.0.1`, rebuilt on current Debian packages (CVE-2026-111497, Brotli, on CISA's known-exploited list). Same backup script; no value or template changes; upgrades in place.

## 1.9.0 (2026-12-30) — Redis 8.12.2

- **What changed:** `image` `docker.io/redis:7.2` → `docker.io/redis:8.12.2` (newest Redis 8 GA, a security release), `appVersion` `8.12.2`; `valkeyImage` 8.1.9 → 8.1.13; start script and workload command (below). No values key added, removed or renamed.
- **Why minor, not major:** no key changes and the upgrade rolls in place with no user action (precedent: `redis` 3.5.0 moved 7.4 → 8 as a minor). The one-way data format and the BSD-3 → tri-license change are README upgrade notes.
- **Redis 8.12 refuses to start a cluster node without TLS on the bus** (`*** FATAL CONFIG FILE ERROR`: `cluster-bus-port-protected-mode is enabled but tls-cluster is disabled`), a default not in the 8.12 release notes (8.10.5 defaults it off with a warning). Found live: the first node restarted onto 8.12.2 crash-looped with zero log lines and the OrderedReady roll held on it. `scripts/redis-start.sh` now appends `cluster-bus-port-protected-mode no` **only when the server binary contains the directive** (`grep -qF` on `$(command -v redis-server)`: 7.2/7.4/Valkey 8.1.9 no, 8.10.5/8.12.2 yes), because Redis 7.x and Valkey refuse an unknown directive. The bus was never authenticated without TLS; README Important Notes now says a password protects clients only and `internalAccess` is what limits who can join. TLS on the bus is a possible follow-up.
- **Live 1.8.2 → 1.9.0 (2026-12-30, test-gvc-3):** 1151 keys of five types, background writer. After the fix every node rolled one at a time (~2 min each), each master restart failed over to its replica that was already on 8.12.2, so no 7.2 replica ever needed a full sync from an 8 master. All 6 on 8.12.2, links up, `cluster_state:ok`, 1000/1000 strings, 50/50 hashes/lists/zsets, TTL still counting. Writer failures were only connections to a restarting node's name (the pre-existing ~2 min window above) plus 5 `CLUSTERDOWN` replies within one second at a failover. drift-diff clean; no-op #2 all `Unchanged`. A SIGSTOP'd master was failed over in <17 s after the upgrade and rejoined as a replica.
- **Mixed-version trap (local Docker):** a 7.2/7.4 replica that needs a FULL sync from an 8.12 master flushes its data and loops on `Can't handle RDB format version 17` until it restarts on 8; a partial resync works. The roll order above avoids it; a hand-made topology could still hit it briefly.
- **Rollback is not a way back:** once a node rewrote its AOF under 8.12, 7.2 refuses it (RDB 17). Snapshot first.
- **Modules not loaded:** the image's JSON/Search/TimeSeries/Bloom load only via its entrypoint, which the start script bypasses; `JSON.SET` → `ERR unknown command` live. README says so.
- **E2E:** baseline `1.9.0.yaml` (`upgradeFrom` 1.8.2, 1.4.3 with `values: new`); new check `redis-8-every-node` (6/6 on 8.12.2, 3/3 replica links up, each replica's key count equals its master's).
- **Valkey 8.1.9 → 8.1.13** (`valkeyImage`, newest 8.1.x GA 2026-12-09; security + bug fixes only, no breaking change in the 8.1.10-8.1.13 notes). 8.1.13 does not carry `cluster-bus-port-protected-mode`, so the conditional stays off. Image contents identical for what the chart uses (trixie, bash, uid 999, redis-* symlinks). Live: 1.8.2 `engine: valkey` (8.1.9) → 1.9.0 (8.1.13), 1000 strings + 50 hashes + 50 lists intact, all 6 nodes `valkey_version:8.1.13`, `cluster_state:ok`.
- **Start script (2026-12-30, after review):** (1) `redis-server` output goes to the container log, not `/dev/null`; (2) the health wait checks the server is still alive and exits with ITS status and `[redis-start] FATAL: redis-server exited with status N before accepting connections` (was: `set -e` killed the script silently at the first refused ping); (3) the `sleep 10` before the first ping is gone (1 s polls) and readiness `initialDelaySeconds` 20 → 5; (4) only node 0 of a NEW cluster (`cluster_known_nodes` 1) runs the peer-ping/create loop; a restarted node rejoins over the bus by itself (logged), and nodes other than 0 no longer sit in that loop forever (they did on 1.8.2 whenever `cluster_state` was not yet `ok` at boot).
- **SIGTERM never reached the server on 1.8.2 and older.** The workload ran `command: /bin/sh, args: [-c, /scripts/redis-start.sh]`; dash stayed PID 1 with no TERM handler (`SigCgt 0x10002`), so a `kill -TERM 1` did nothing and every stop ended in SIGKILL at the grace deadline (no AOF fsync on the way out). 1.9.0 runs `command: /bin/bash, args: [/scripts/redis-start.sh]`, and the trap now `exit`s (it used to return into whatever loop it interrupted). Live on 1.9.0: `Received SIGTERM scheduling shutdown` → `1 of 1 replicas are in sync` → `Calling fsync() on the AOF file` → `ready to exit` in 60 ms; the new container was `cluster_state:ok` 1 s after start.
- **Effect on availability (writer every 0.5 s through rotating entry nodes, 6-node roll each):** a restarting MASTER's slots failed for 76-96 s on 1.8.2 (it kept its slots, unreachable by name, until SIGKILL forced a failover: `CLUSTERDOWN` at the end of each window) vs 32-43 s on 1.9.0 (the gap between name withdrawal and SIGTERM plus the 5 s node timeout, then the promoted replica serves). Connections through the restarting node's own name fail for its whole ~2 min either way (platform). Roll 14 min → 12.5 min. A `preStop` hook that runs `CLUSTER FAILOVER` on a stopping master's replica could close the remaining gap (open decision, not built).
- **A no-op `helm upgrade` right after `cpln workload force-redeployment` starts another roll** (it reports the workload `Updated`, bumps the workload version, spec identical). Seen twice; a second no-op is all `Unchanged`. CLI/platform interaction, not chart drift.
- **E2E (1.9.0):** variant `valkey` (`engine: valkey`) with check `valkey-every-node` (6/6 on 8.1.13, links up, replica key counts match); `redis-8-every-node` scoped off it; check `start-script-pid1-logs` (PID 1 is `/bin/bash /scripts/redis-start.sh` with SIGTERM caught, server stdout is the container log; fails on 1.8.2: `/bin/sh -c`, TERM ignored, stdout `/dev/null`).

