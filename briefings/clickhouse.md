# ClickHouse — maintainer briefing

**What it is.** ClickHouse, the column-oriented analytical database (Apache-2.0 — fully free to self-host,
no paid edition), backed by object storage as its primary data store with a local volume for metadata and
read cache — or, **from 3.1.0, `provider: local`: all data on the server volumeset, no bucket**.
**From 3.0.0 it deploys into an existing GVC and creates none.**

**Common use cases.**
- Real-time analytics and product metrics over large append-mostly datasets
- Event / clickstream warehousing where reads dominate writes
- A cheap warehouse tier: table data sits in S3/GCS/Azure/Hetzner, not on expensive block storage
- Multi-region sharding when query volume outgrows one node

## Architecture on cpln

| Resource | Purpose |
|---|---|
| workload `-clickhouse-server` (stateful, replicaDirect) | the database; replicas per location |
| workload `-clickhouse-keeper` (stateful, replicaDirect) | Raft coordination; **cluster modes only**, replica-0 of the first 3 locations |
| volumesets (server, keeper) | metadata, `store/`, Keeper state — NOT the table data (except `provider: local`, where the server volume IS the table data) |
| secrets | server + keeper startup scripts, one storage-config XML per bucket provider (none for `local`) |
| identity + `-policy` | `reveal` on this release's secrets and the user's prerequisite secrets; AWS cloud binding for the bucket |
| **`-gvc-policy` (new in 3.0.0)** | `view` on **only** the install GVC, so containers can read their own location list at boot |

- **Mode is derived from `locations`, not a knob:** 1 location × 1 replica = single-node (no Keeper);
  1 location × N = one shard, N replicas; 3+ locations = one shard per location. **2 locations is refused.**
- **Three-layer defence against a GVC/values mismatch:** `defaultOptions` scale 0/0 (an undeclared GVC
  location runs nothing), a `SHARD_INDEX` sentinel that exits rather than inventing a shard number, and a
  boot-time GVC read that hard-fails a fresh node and only warns an initialised one.
- Neither image ships `curl`, so the GVC read uses the `wget` options GNU **and** BusyBox both accept
  (`-q -O - -T <sec> --header=…`), retried in shell. Verified byte-identical in both images.

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `locations` | `[{name: aws-us-east-1, replicas: 1}]` | **must already exist in your GVC**; sets the mode |
| `provider` | `aws` | `aws` (keyless, Cloud Account) / `gcp` / `azure` / `hetzner` / `local` (3.1.0: no bucket, no storage.xml, implicit `default` policy on `/var/lib/clickhouse`; size `volumeset.server.capacity` for all data) |
| `database.credentialsSecretName` | `my-clickhouse-credentials` | **prerequisite** `dictionary` secret: `password` + `database`, **no `username`** |
| `clusterName` | `my_cluster` | bare identifier only — becomes an XML tag and unquoted `ON CLUSTER` DDL; validated at render |
| `server.image` / `keeper.image` | `clickhouse/clickhouse-{server,keeper}:26.8.80.15` | 3.3.0; official images, exact tag (3.2.1 and earlier used the moving `25.10` tag). Server is Ubuntu 22.04 + GNU wget, Keeper is Alpine + BusyBox wget, both run as root; same tools the scripts need as 25.10 |
| `server.resources` / `keeper.resources` | `cpu: 2`, `memory: 2Gi` | limit only, so bare names |
| `volumeset.{server,keeper}.capacity` | `10` | GiB |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | 3.2.0; one knob for the server and Keeper volumesets; `""` = off |
| `server.internalAccess.type` | `same-gvc` | renamed from `internal_access` in 3.0.0; the `workloads` list is now actually applied — in 2.x it was hardcoded to `[]`, so `workload-list` silently blocked everything |

- **3.1.0 `provider: local`** (work item 4912, built for plausible's bundled ClickHouse): the only render change is
  `validateStorage` accepting `local`; every provider-specific block was already gated, so aws/gcp/azure/hetzner
  render byte-identically to 3.0.0 apart from version labels (proved per provider × single/one-shard/multi-shard).
  It also onboards `clickhouse/tests/` (the baseline uses `local`, so CI needs no bucket).
  `local` is for a single node only (cluster modes render but are not a supported shape), and the server volume is the only copy: through 3.1.0 it had **no scheduled snapshot or backup**
  (uninstall kept one final snapshot for 7 days); from 3.2.0 the daily volume snapshots are its only backup. `upgradeFrom: []` in the 3.1.0 baseline (3.0.0 needs a bucket) is pending a maintainer ruling.

## Troubleshooting / considerations

- **Never `helm upgrade` a 2.x release onto 3.0.0.** The upgrade drops `kind: gvc` and Helm prunes what a
  chart no longer declares — that deletes the GVC and everything in it, in seconds, while printing
  "upgraded successfully". The chart refuses at render if the old `gvc` key is present, but an upgrade run
  with **no values at all** slips past the guard. Migration is: existing GVC → new release → reload data →
  uninstall the old release **against the GVC you originally installed it into**.
- **In-place 2.8.0 → 3.0.0, keeping the GVC (5434):** README "Upgrading in place from 2.8.0" — `scripts/keep-gvc.py`,
  `--gvc` = the 2.x GVC, `locations` in the SAME order (shard numbers, Keeper ids), `internal_access` → `internalAccess`.
  Render-verified only (same resource names, same macros/Keeper config), not live-proven.
- **Prerequisite secret missing = silent wedge.** `cpln logs` returns **zero lines** (the container never
  starts). The only honest diagnostic is `status.versions[].message` from
  `cpln workload get-deployments {rel}-clickhouse-server` — note `get-deployments`, not `get`. Self-heals in
  ~5.5–10.5 min once the secret exists, or `force-redeployment` to skip the wait.
- **A location in the values that the GVC lacks fails on FRESH nodes only.** An already-initialised node
  warns and keeps serving — deliberate, so a control-plane hiccup or a deliberate GVC shrink can never
  crash a live cluster. Freshness marker is `/var/lib/clickhouse/metadata` (absent on a new volume, created
  on first successful start, survives a clean shutdown — `status` does not, which is why it is not used).
- **If EVERY declared location is absent from the GVC, nothing starts and nothing complains** — no container
  boots, so no guard can fire. Symptom: zero replicas, `desiredScale: 0`, empty logs. Check
  `cpln gvc get NAME -o json` → `spec.staticPlacement.locationLinks` **before** installing.
- **Keeper quorum is checked arithmetically before Keeper starts.** Below a majority of the first-3
  locations the container exits with a named error instead of waiting for an election that can never
  complete. On the server the same arithmetic runs **before** the location check, so "quorum is
  unreachable" — the more specific diagnosis — is what the user sees when both are true.
- **The bootstrap DDL runs on `locations[0]`/replica-0 only**, is skipped entirely once the database
  exists, and otherwise waits up to **300 s** for Keeper before exiting with a named failure that prints the
  configured Keeper members and the GVC's real locations. 2.8.0 looped forever printing
  `Keeper not ready yet, waiting...` and never created the database.
- **Use `ReplicatedMergeTree` + a `Distributed` table.** A plain `MergeTree` in a multi-shard cluster is
  single-copy; the cluster's availability story does not cover it.
- **A `helm upgrade` restarts every replica in every location at once.** `maxUnavailableReplicas` is
  silently dropped on stateful workloads, so there is no way to serialize it — expect a measured outage on
  upgrade rather than a rolling one. The chart renders no `rolloutOptions`, so no availability claim rests
  on that field.
- **The credentials secret has no `username`** — ClickHouse authenticates as its built-in `default` user.
  To rotate: update the secret's value, `cpln workload force-redeployment` the server workload, then update
  clients. The startup script regenerates `users.xml` with `<password>${CLICKHOUSE_PASSWORD}</password>` on
  **every** start, so the new value applies at the redeploy; `ALTER USER` cannot change a user defined in
  `users.xml` (a `cpln://` secret rotation does **not** redeploy by itself).
- **3.2.1: the database name is quoted.** 3.2.0 and earlier put `database` unquoted into `CREATE DATABASE` (both modes), into the `system.databases` lookup and into `<default_database>` in the cluster XML, so a name starting with a digit failed. From 3.2.1 the start script quotes it as an identifier (backticks), as a string and as XML (`ch_ident`/`ch_str`/`xml_esc`): letters, digits and `_` in any order, kept as written. CI's baseline uses `9Db_e2e` (check `database-name-exact`).
- **An identity's cloud binding is never removed once set** (the API merges on update), so switching
  `provider` on an existing release leaves the old cloud-account binding attached. Switch providers with a
  fresh install.
- **Keep locations and the bucket in one region family.** Distributed queries fan out cross-region and every
  cache miss pulls from object storage — both are billed.
- **The boot-time GVC read is bounded with `timeout`, and that bound is load-bearing.** `-T` is a per-operation timeout, not a retry cap: GNU wget (the server image) defaults to `--tries=20` and retries connect and DNS failures, so an unreachable API could consume ~200 s per invocation and ~600 s across the three-attempt loop — past the platform's readiness budget, in exactly the transient failure the guard exists to tolerate. BusyBox wget (keeper) has no `--tries`, so the bound cannot come from wget itself. `timeout` is present in both images. Measured: server 15 s / rc=124 (vs 33 s for only three retries); keeper stops at its own `-T 10`. Worst case is now 45 s. Do not remove the `timeout` prefix.

## What 3.2.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). 3.1.0 and earlier rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`clickhouse.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. One knob covers both volumesets (server and, in cluster modes, Keeper): with a bucket provider the server volume holds the object-storage disk metadata, without which the bucket's objects are unreadable, so it is real data, not cache.
- E2E baseline `3.2.0` added (upgrade from 3.1.0, `provider: local`).
- **3.2.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.

## What 3.3.0 changed

- **ClickHouse 25.10 → 26.8 LTS** (`26.8.80.15`, server and Keeper). 26.8 is the newest LTS line (LTS ships as `.3` and `.8`; 26.9-26.12 are short-lived stable releases). Values are unchanged; the render differs from 3.2.1 only in the images, version labels and the removal of config elements 26.8 rejects (below), so the bump is a minor version and upgrades in place (live-proven 3.2.1 → 3.3.0 on a 2-replica Keeper cluster, rows and checksums identical).
- **26.8 refuses to start on config elements it does not know** (`UNKNOWN_ELEMENT_IN_CONFIG`), and 3.2.1's config had four that 25.10 silently ignored: top-level `max_bytes_to_merge_at_max_space_in_pool` / `_min_space_in_pool` (MergeTree settings, only read under `<merge_tree>`; measured on 25.10: still at defaults 150 GiB / 1 MiB, `changed=0`), a `<system_logs>` wrapper around `filesystem_cache_log` (not a ClickHouse section), and `<filesystem_cache><base_path>` in every bucket provider's `storage.xml` (not a known element; the cache disk's relative `path` resolves under the default `filesystem_caches_path`, `/var/lib/clickhouse/caches/`). 3.3.0 removes all four, so the effective configuration is exactly 3.2.1's. Found live: the first 3.2.1 → 3.3.0 upgrade left the server dead. Validated on the 26.8 binary for all four bucket providers (they reach the bucket; the unfixed aws XML fails with the error), live for `local`.
- **The server failure was invisible in 3.3.0 and earlier:** the start script waited for `SELECT 1` forever without checking the server was alive, there was no probe, and the server logged nowhere (no log file, console off), so a server that exited at boot left the workload `ready: true` with empty logs. Fixed in 3.3.1 (below). The `/var/lib/clickhouse_cache` scratch mount is unused for the same reason as `filesystem_cache` above (ruled: leave it).
- **No downgrade.** 26.x writes parts 25.10 cannot read (string serialization propagated to nested types in 26.3, JSON shared data in 25.12). Rolling back to 3.2.1 after the upgrade is not a supported path; README says back up first.
- **Removed upstream, server will not load them:** `LIVE VIEW` (25.11), the old `Object` type (25.11), `Lazy` databases (26.1), `DEFLATE_QPL`/`ZSTD_QAT` codecs (26.1), `hypothesis` indexes (26.3). README lists them as a pre-upgrade check.
- **Default changes users may notice:** async inserts on by default (26.3), deduplication on for all inserts (26.2), `max_insert_threads` = CPU count (26.8), `date_time_input_format` = `best_effort` (26.5). `SET compatibility = '25.10'` restores them per session; the chart's `users.xml` profile does not pin `compatibility`.
- **26.7: SQL-originated S3 access no longer uses the server's cloud credentials** (`s3()` / `S3` tables need explicit credentials). The chart's `aws` disk is configured in `storage.xml` (operator config), which upstream states is unaffected. Not live-tested against a real bucket on 3.3.0 (no bucket in the test slot's region); the four storage XMLs were loaded by the 26.8 binary and reached their endpoints.
- **26.6: x86 builds need AVX2.** Cloud instance types all have it; README notes it for older self-managed hardware.
- `insert_deduplication_version` default moved to `new_unified_hash` (26.6). Only matters for an insert retried across the upgrade within the dedup window; the chart never sets it.
- E2E: baseline 3.3.0 (upgrade from 3.2.1 and 3.2.0), plus a `cluster` variant (one location, 2 replicas, provider local) because CI otherwise never runs Keeper. New checks: `server-version-26-8`, `pre-upgrade-rows-survive` (the starting version's row predates the running server process), `keeper-version-26-8` (`clickhouse keeper-client … flwc srvr`), `replicated-write-read` (replica 0 → replica 1 through Keeper).

## What 3.3.1 changed

- **A dead server is visible.** The start script exits with the server's status when `clickhouse-server` dies before accepting connections (`[clickhouse] FATAL: clickhouse-server exited with status N …`), so the container restarts and the workload is not ready. Server and Keeper log to stderr (`<logger><console>1`), so ClickHouse's own error is in `cpln logs`.
- **Server probes:** readiness and liveness `GET /ping` on 8123 (no credentials, no Keeper dependency, so a replica is never held not-ready by a quorum it belongs to). Readiness 10 s delay / 20 s period gives a ~610 s startup window; liveness 60 s / 30 s × 5. Full blocks rendered (no drift).
- **Keeper probes, quorum-independent** (added after review: the earlier no-probe position was that any readiness probe on a Raft member strands a not-yet-quorate member, since a not-ready `replicaDirect` replica has all inbound reset). Keeper keeps its client port 9181 CLOSED for up to 180 s (`startup_timeout`) while Raft has not initialised (`Failed to wait for RAFT initialization in 180000ms, will continue in background`), then opens it and answers `ruok` → `imok` with no quorum; the Raft port 9234 is open from the start (measured on 26.8 in Docker with two unreachable peers). So readiness = 9181 open → `ruok` must answer `imok` within 3 s, else the loopback 9234 listener must be open (10 s / 10 s × 3; startup window ~310 s). Liveness = strict `ruok`, 60 s + 10 × 30 s, well past the 180 s window. `ruok` is in the default `four_letter_word_white_list` (not overridden; the exact `imok` match fails closed). Single-member Keeper opens 9181 ~50 s after start (its election timeout), ready throughout via 9234. Live (single-location, 2 replicas): 3.3.0 → 3.3.1 upgrade, 1000 ReplicatedMergeTree rows identical, post-upgrade replication works; SIGTERM'd Keeper restarted, not-ready → ready in ~20 s; a SIGSTOPped Keeper (throwaway workload, same probes, Keeper not PID 1 since PID 1 ignores STOP) went not-ready in ~1 min and was restarted by liveness after ~7 min (budget + ~90 s platform lag). Known gap: a Keeper that hangs INSIDE the 180 s no-quorum window passes readiness (kernel accepts on 9234) until liveness kills it. Multi-location concurrent restart not live-tested (one-location slot); the quorum-independence rests on the Docker measurement.
- E2E: baseline 3.3.1 (upgrade from 3.3.0 and 3.2.1); check `server-logs-to-container` (logger console on and the server's stderr is the container's log pipe). Check `keeper-ruok-probe` (`[cluster]`): `ruok` → `imok` on 9181 and the same exchange fails on a dead port.
