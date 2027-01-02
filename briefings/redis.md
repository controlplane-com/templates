# Redis — Maintainer Briefing

## What it is
- Runs **Redis (default) or Valkey** — one `engine` knob, chosen at install. Valkey is the BSD-3-Clause (permissive: use, modify, redistribute, no strings) fork of Redis 7.2 stewarded by the Linux Foundation; no paid edition exists, so nothing in it is feature-gated.
- Master-replica Redis with a Redis Sentinel quorum in front: automatic leader election, automatic failover, and Sentinel-based master discovery for clients. Optional persistence, metrics exporter, scheduled verified backups to S3, GCS or a shared volume set with a restore job (4.1.0), and public TCP exposure.
- **`mode: dev` (3.8.0)** is the other shape: one Redis node booting as a plain master, no Sentinel tier at all. It replaced the `redis-standalone` template (work item 5256), which was deleted in the same PR with no migration path: it was days old and had no users.
- License: the shipped Redis 8 image (`redis:8.12.2` from 4.0.2) is tri-licensed **RSALv2 / SSPLv1 / AGPLv3** — Redis 8 added the AGPLv3 option, which is why 3.5.0 moved the default off 7.4 (dual RSALv2/SSPL, neither OSI-approved). Free to self-host either way; no registration, no paid edition.
- Doubles as catalog infrastructure: seven other templates take this chart as a dependency, so a change here has blast radius beyond its own installs (see the dependent-pin note below).

## Common use cases
- Application cache / session store with automatic failover rather than a single-node cache.
- Job queues and pub/sub (BullMQ, Sidekiq, Celery) that need a stable master address.
- The HA Redis backing dependency for other catalog templates (litellm, infisical, glitchtip, grafana, tooljet, tyk, cpln-task-runner).
- Rate-limiting / leaderboard / ephemeral-state workloads that can tolerate async replication.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-redis` (stateful, 3 replicas, :6379) | `redis:8.12.2` (or `valkeyImage` under `engine: valkey`); boot script asks Sentinel who the master is, then boots as master or `--replicaof`; replication-aware readiness probe |
| `{release}-sentinel` (stateful, 3 replicas, :26379) | `redis:8.12.2` (or `valkeyImage`) in sentinel mode; quorum `(replicas/2)+1`; `down-after-milliseconds 5000`, `failover-timeout 10000` |
| `{release}-redis-config` / `{release}-sentinel-config` (opaque, `encoding: plain`) | file-mounted `redis.conf` / `sentinel.conf` |
| `{release}-redis-auth-password` / `{release}-sentinel-auth-password` (dictionary) | only when inline `auth.password.enabled` |
| `{release}-redis-vs` / `{release}-sentinel-vs` volumesets | opt-in; AOF+RDB data at `redis.dataDir`, sentinel `CONFIG REWRITE` state at `/etc/sentinel` |
| `{release}-redis-identity` / `-sentinel-identity` + matching policies | `reveal` on exactly the config + both tiers' password secrets; the redis identity is also the backup and restore jobs' identity and carries the Cloud Account binding when backups go to a bucket |
| `{release}-redis-backup` (cron, optional) | scheduled RDB dump + manifest to S3, GCS or the dump volume set via `redis-backup:8.12.0`; no secret or policy of its own from 4.1.0 |
| `{release}-redis-restore` (cron, suspended, with backups) | started on demand with `cpln workload cron start`; finds the master through Sentinel (production) or uses the single node (dev) |
| `{release}-redis-dumps` volumeset (shared, `backup.provider: volume`) | kept on uninstall by default |
| `kind: domain` ×2 + `{release}-redis-dashboard` | opt-in: public TCP exposure (one port per replica) and a `GrafanaDashboard` CRD |

- Both workloads carry `cpln/publishNotReadyAddresses: "true"` and `rolloutOptions.scalingPolicy: Parallel`. **3.9.1** also declares `rolloutOptions.minReadySeconds: 0` and `terminationGracePeriodSeconds: 90`, which the API backfills (drift-diff on a template bundling 3.9.0). Its policies build `targetLinks` de-duplicated and sorted (a shared Redis/Sentinel auth secret was listed twice), and volume sets declare `snapshots.createFinalSnapshot: true`. The tag is a no-op (the platform refuses inbound connections to a NotReady replica with or without it; measured on tidb 2026-10-02) and is kept only because removing it gains nothing. A cold parallel boot forms because replicas dial OUT to the master, which is ready once it answers PING (confirmed on every 3.9.0 install, 2026-10-19). Never make the sentinel readiness probe depend on peers or quorum: NotReady sentinels cannot reach each other and would deadlock.
- No GVC created, no chart dependencies beyond `cpln-common`. `redis.exporter` adds a `redis_exporter` sidecar on `:9121` scraped by the platform.

## Key knobs
| Knob | Default | Meaning |
|---|---|---|
| `mode` | `production` | `production` \| `dev`. dev = 1 Redis node, no Sentinel resources; validated at render with a named `fail` (`redis.validateMode`) |
| `engine` | `redis` | `redis` \| `valkey`. Selects the server image for **both** tiers at once; validated at render with a named `fail`. Install-time only |
| `valkeyImage` | `valkey/valkey:8.1.13` | used for BOTH tiers when `engine: valkey`, at which point `redis.image`/`sentinel.image` are ignored. Debian tags only — `-alpine` has no bash |
| `redis.image` / `sentinel.image` | `redis:8.12.2` (both) | exact patch from 4.0.2 (floating `redis:8` through 4.0.1); `redis:7.4` still renders if you must pin back |
| `redis.replicas` / `sentinel.replicas` | `3` / `3` | sentinel must be odd; `1`+`1` proven. Both ignored in `mode: dev` (always 1 Redis node) |
| `redis.resources.*` / `sentinel.resources.*` | `maxCpu: 200m` `minCpu: 80m` · `maxMemory: 256Mi` `minMemory: 128Mi` | **renamed in 3.6.0**: the limit is `maxCpu`/`maxMemory`. A values file still carrying bare `cpu`/`memory` is refused at render with a named `fail` |
| `redis.capacityAI` | `false` | **4.1.0.** Redis workload only (Sentinel and the cron jobs stay off); `true` also lifts the 4:1 limit of the stateful workload |
| `redis.auth.password.{enabled,value}` | `false` / `change-me-redis-password` | template-created secret; sentinel side is `change-me-sentinel-password` |
| `redis.auth.fromSecret.{enabled,name,passwordKey}` | `false` / `example-redis-auth-password` / `password` | user-supplied dictionary secret; only one auth method may be enabled per tier |
| `suspend` | `false` | **3.9.0.** One switch: `defaultOptions.suspend` on Redis, Sentinel (production) and the backup cron. Volume sets and secrets kept |
| `redis.persistence.enabled` / `sentinel.persistence.enabled` | `false` / `false` | redis = AOF+RDB durability at `redis.dataDir` (`/data`); sentinel = post-failover master survives restart (**recommended on in prod**) |
| `redis.replication.{backlogSize,timeout,slaveOutputBufferLimit}` | `1gb` / `300` / `"2gb 512mb 300"` | tuned well above Redis defaults so a brief disconnect does not escalate to a full resync |
| `redis.probes.readiness.*` / `.liveness.*` | failureThreshold `10`/`5`, initialDelay `10`/`30`, period `5`/`10`, timeout `4`/`5` | startup window = `initialDelaySeconds + 30 × periodSeconds` (160 s); raise `periodSeconds` for large AOF loads |
| `redis.exporter.enabled` / `.image` / `.dropMetrics` | `false` / `oliver006/redis_exporter:v1.67.0-alpine` / `[]` | 435 series, zero scrape errors against Redis 8, works through `requirepass` |
| `sentinel.quorumAutoCalculation` / `quorumOverride` | `true` / `null` | override only with auto-calculation off |
| `*.firewall.internal_inboundAllowType` | `same-gvc` | `same-org` / `workload-list` (+ `inboundAllowWorkload`) both proven |
| `*.publicAccess.enabled` / `.address` | `false` / `redis-test.example-cpln.com`, `redis-sentinel-test.example-cpln.com` | **4.0.0:** each public tier needs its own auth (`redis.validatePublicAccess`); render-verified only — see notes |
| `backup.enabled` / `.schedule` / `.provider` | `false` / `"0 2 * * *"` / `aws` | `aws`, `gcp` or `volume` (4.1.0) |
| `backup.volume.*` | `capacity: 10`, `keepOnUninstall: true`, `existingVolumeset: ""` | `existingVolumeset` mounts another release's dumps |
| `backup.retention.*` | `keepDaily: 7`, `keepWeekly: 4`, `maxAgeHours: 36` | volume provider only; buckets use lifecycle rules |
| `backup.restore.resources` | `cpu: 200m` `memory: 512Mi` | the restore job holds the whole dataset in memory; raise it before a restore |
| `backup.aws.*` / `backup.gcp.*` | `my-backup-bucket`, `us-east-1`, `my-backup-cloudaccount`, `my-backup-policy`, `redis/backups` | keyless via cloud account; every field render-validated with a named `fail` |
| `backup.image` / `backup.resources` | `…/backup-images/redis-backup:8.12.0` / `cpu: 100m` `memory: 128Mi` | built on `redis:8.12.2` with `valkey-server` 8.1.13; restores into Redis 8.12 and Valkey 8.1 |
| `grafana.dashboard.enabled` / `folder` / `datasource` | `false` / `Redis` / `metrics` | K8s + Grafana Operator only; not a cpln kind |

Optional prerequisite secret for `auth.fromSecret` (dictionary; the README's example name is `my-redis-password`, one secret per tier):
`cpln secret create-dictionary --name my-redis-password --entry password=$(openssl rand -hex 32)`
(the entry key must match `passwordKey`, default `password`)

## Availability posture
- The HA shape is **identical on both engines** — 3 data + 3 sentinels, quorum 2. Valkey gates nothing (BSD-3, no paid edition), and the Valkey render differs from the Redis render only in the image string.
- **HA is the default shape**: 3 data nodes + 3 sentinels, quorum 2. Clients discover the master via `SENTINEL get-master-addr-by-name mymaster`, never by pinning pod-0.
- **Measured failover (hung master):** `+sdown` at ~5.2 s (matches `down-after-milliseconds 5000`), `+switch-master` at 6.7 s, `+failover-end` at 7.7 s. On the pure-default no-auth cluster, ~8.4 s end to end. Old master rejoins cleanly as a replica; no split brain observed.
- A **fast crash** (container back in ~1 s) correctly does *not* trigger failover — sentinel logs `+reboot master`. That is what most "kill the master" attempts actually produce here.
- **Rolling replacement of all 3 data nodes: ~173 s** (~90 s/pod, dominated by volume detach/attach), with two automatic ~1.5 s failovers along the way and zero key loss. Cold start ~38 s (persistent/auth shape) to ~201 s (3+3 pure defaults).
- **Readiness checks the PING reply, not the exit code (3.9.0).** `redis-cli` exits 0 on an error reply, so until 3.9.0 a node or sentinel whose password did not match read ready (`NOAUTH`/`WRONGPASS` passed). Now an auth error is NotReady; `LOADING` still passes as before, because failing it would let the startup deadline kill a large AOF load. A consequence: a runtime `CONFIG SET requirepass` that diverges from the secret now drops that node NotReady, which the platform turns into refused connections.
- The replication-aware readiness probe holds a resyncing pod NotReady while the deliberately permissive TCP liveness probe leaves it alive — that split is the design and is why the roll never kills a mid-resync replica.

## Troubleshooting / considerations
- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **The 7.4 → 8 upgrade is ONE-WAY.** Redis 8 reads 7.4 AOF/RDB directly (proven: 206 mixed-type keys, identical keyset MD5, TTLs still counting down after a real `helm upgrade`), but once a node writes under 8 a 7.4 image can no longer load it. Snapshot the volumeset first if you want a rollback path.
- **Never rotate the password in place — it deadlocks the rollout.** The first restarted node cannot AUTH to the not-yet-restarted master (`Unable to AUTH to MASTER: -WRONGPASS`), readiness never passes, and the roll stalls indefinitely (observed stuck at 1 of 3 for 17+ minutes). **Recovery: `helm upgrade` back to the previous password** — full health restored in 282 s. Otherwise uninstall/reinstall. With `sentinel.persistence: true` sentinel also keeps the stale `auth-pass`, compounding it.
- **Passwords may contain any printable character (3.9.0).** Before 3.9.0 they were written unquoted with `echo "\n…"` under dash: a space or `"` made Redis refuse to start (`FATAL CONFIG FILE ERROR`), and `\c`/`\n` were silently rewritten by dash's `echo`, so the server ran with a different password than the secret (`WRONGPASS`). Now each is written as a quoted config string (`redis_quote`, escaping `\` and `"`), for `requirepass`, `masterauth`, Sentinel `requirepass` and `auth-pass`. Verified with space, quotes, backslash, `$`, `#`, leading/trailing spaces, through replication, a Sentinel CONFIG REWRITE + restart and a real failover. Line breaks and control characters are still refused (the wizard rule blocks them).
- **Switching `backup.provider` leaves a STALE cloud binding on the identity.** The rendered manifest is correct (gcp-only), but the platform deep-merges identity updates and never removes absent keys, so the live identity keeps both `aws:` and `gcp:` blocks — a least-privilege leak invisible to any render inspection. Reinstall, or hand-edit the identity, after a provider switch.
- **`backup.schedule` starting with `*` renders correctly as of 3.5.0.** On 3.4.3 and earlier `schedule: {{ .Values.backup.schedule }}` was unquoted, so YAML parsed `*/5 * * * *` as an alias node and the chart would not render at all. Anyone on ≤3.4.3 who "can't use `*/N` schedules" needs this version.
- **The seven dependent templates still pin redis 3.4.x** (`cpln-task-runner`/`tyk` on 3.4.2; glitchtip, grafana, infisical, litellm, tooljet on 3.4.3) — they are all still on Redis 7.4 until each is bumped individually. The default no-auth/no-persistence shape they consume was installed and failed over cleanly on Redis 8, so the bump is safe whenever they take it.
- **`publicAccess` is render-verified only** — a live test needs a maintainer-owned DNS zone (blocked at test time). It also requires a Dedicated Load Balancer on the GVC and the TXT + CNAME records created *before* first deploy, or the domain resource is rejected. Ports are one per replica: redis `6380+i`, sentinel `26380+i`.
- **Firewall changes take ~150 s to propagate** — an unlisted client kept getting `PONG` for five polls after a `workload-list` upgrade returned before flipping to denied. Wait ~2.5 min before concluding a rule doesn't work.
- `redis.exporter.dropMetrics`, `persistence.volumes.data.customEncryption`, and the whole `grafana.dashboard.*` block are config/render-verified only — no CLI path to the org metrics store, no KMS key in the test org, no Grafana Operator on the managed platform.
- Redis 8 refuses `DEBUG` subcommands unless `enable-debug-command` is set (same on 7.4.10) — affects operator muscle memory (`DEBUG SLEEP`), not the chart. Use `CLIENT PAUSE` to simulate a hung master.
- Benign cold-start noise, self-clearing within ~8 s: `delayed_connect_error:_Connection_refused` from `_accesslog`, `Failed to read response from the server: Success` on replicas' first handshake, `detected child with unmatched pid` during the initial AOF rewrite. Steady state logs zero error/warn lines.
- **`aws::ReadOnlyAccess` was removed from the backup identity in 3.5.1.** It granted read access to every bucket in the AWS account and contains no write actions, so it was never carrying the backup — what it did carry was account-wide read. The identity is now `cpln-connector` plus the user's bucket-scoped policy only. The documented IAM policy was widened to ten actions at the same time, because `ReadOnlyAccess` had been silently supplying any read action a user's policy omitted; **an upgrading user must update their IAM policy first**.
- **`cpln-connector` removed from the backup identity in 3.9.2** (work item 5619): it let a workload attach any policy to its own org-tagged AWS role. The identity carries only the user's bucket-scoped policy; an upgrade drops it from the existing identity with no action needed.

### Valkey engine (3.7.0)
- **The engine cannot be changed on an existing install.** Measured locally at the pinned tags: `redis:8` (8.10.1) writes **RDB 15**, and Valkey 8 refuses anything in its foreign range — the container exits 1 with `# Can't handle RDB format version 15` / `# Error reading the RDB base file appendonly.aof.1.base.rdb, AOF loading aborted`, i.e. a crash loop. With persistence off it silently starts empty instead, which is worse. Migrate by dump/restore or replication, never by flipping the knob.
- **The reverse direction happens to work but is still unsupported here:** Valkey 8 writes RDB 11, and `redis:8` loaded a Valkey-written AOF cleanly (20/20 keys) in the same local probe. Untested on the platform, so do not document it as a migration path.
- **`redis-server` / `redis-cli` / `redis-sentinel` work unchanged under Valkey** because the image ships compatibility symlinks (Valkey's own `make install` default, `USE_REDIS_SYMLINKS?=yes`). All six were confirmed present at `valkey/valkey:8.1.9`. That is why no script, probe or config directive changed — and why `valkeyImage` is pinned to an exact tag rather than a floating one: the symlinks are an upstream default a future release could flip.
- **`masterauth` and `client-output-buffer-limit slave` are still accepted at 8.1.9** — verified by starting `valkey-server`/`valkey-sentinel` on this chart's real rendered config payloads (zero `Bad directive` lines, `Ready to accept connections`, `CONFIG GET` echoes both back). Valkey's docs prefer `primaryauth`/`replica`; the aliases are retained.
- **Valkey reports `redis_version:7.2.4`** in `INFO` for client compatibility. To tell what is actually running read `server_name:valkey` and `valkey_version`. Anything that version-gates on `redis_version` will believe it is talking to Redis 7.2.
- **`appVersion` still shows the Redis version** on the marketplace card even for a Valkey install — a chart's appVersion is a constant and cannot follow a values knob. Deliberate: it describes what a default install runs.
- **Only the Debian-based Valkey tags work here.** `valkey/valkey:8.1.9` has `bash 5.2.37` (confirmed), which the readiness probe and the `publicAccess` liveness probe (`exec 3<>/dev/tcp/...`) both require; the `-alpine` tags do not.
- **Do not set `dual-channel-replication-enabled yes` via `extraArgs` on Valkey** — [valkey-io/valkey#2338](https://github.com/valkey-io/valkey/issues/2338) makes Sentinel see duplicate replicas. It defaults to `no` and the chart never sets it.
- The image runs as **root** with the entrypoint bypassed (`uid=0`, confirmed), same as `redis:*`, so the volumesets need no `securityOptions.filesystemGroupId`. `io-threads` defaults to `1`, so the 200m CPU floor is unchanged.
- Backups work the same on both engines (`redis-cli --rdb` against either server). Restores are engine-specific from 4.1.0: see the 4.1.0 section.
- **Adding persistence to a running release needs a suspend (3.9.0).** On its own the upgrade stalls indefinitely: replicas sit on `Replica N will be restarted shortly`, the volumes stay `unbound` (27 min observed 2026-08-26; reproduced 2026-10-16, still stuck at 10 min). Neither a forced redeployment nor `cpln workload replica stop` clears it — a stopped replica was simply not recreated for 5+ min. **A full stop does:** `suspend: true` in the same upgrade as `persistence.enabled: true`, then `suspend: false` → both volume sets `bound`, all nodes on their volumes ~2 min after resume (2026-10-16, verified as one combined upgrade and as persistence-then-suspend). Cost: every node stops with nothing on disk, so the in-memory dataset is lost (500 → 0 keys). There is no rolling path that keeps the data; the wizard's error rule now passes only when `suspend` is set in that upgrade.
- **A hung exec readiness probe does not show up in per-replica `ready`.** Reproduced on both engines (2:15 Valkey, 2:30 Redis) while the pod refused every command. The chart's probe body is correct — it exits 0 on a healthy master and a synced replica and hangs on a paused one — so do not read `ready` as proof a Redis node is serving; ask the node.

### Dev mode (3.8.0)
- **What renders:** `mode: dev` renders one stateful `{release}-redis` (min = max = 1) plus its identity, policy and config secret, and the usual optional pieces (redis volume set, password secret, exporter, backup cron, redis domain). No Sentinel workload, identity, policy, config/password secret, volume set or domain. The boot script skips Sentinel discovery and `exec`s the same `redis-server` line as the production master branch, so the node is **always** a master on boot.
- **The production render matched 3.7.0 byte for byte until two bug fixes landed late in 3.8.0** (five value sets diffed with only the chart-version tags normalised: the defaults; persistence + `fromSecret` on both tiers + exporter + backup; public access on both tiers + 5 replicas + valkey + `replicaDirect` + GCS backup; `mode=production`; and inline passwords on both tiers + `sentinel.replicaDirect` + `workload-list` + Grafana dashboard + 1+1 replicas + Redis public access), so the seven dependents pinned to 3.4.x are unaffected even after a bump. A parent that passes no `mode` gets production (`redis.mode` defaults it).
- **Two pre-existing bugs fixed in 3.8.0 (both live-found 2026-10-12):** (1) the persistence `postStart` hook `rm -f /data/temp-*.rdb /data/temp-rewriteaof-*.aof` raced the server: on a fresh volume it deleted a temp file Redis was renaming (`Error moving temp append only file`, exit 1; and a replica's first full sync aborted with `Failed trying to rename the temp DB`). The cleanup now runs in the start script before `exec`; `preStop` is only `sleep 45`. (2) Unquoted resources: `--set redis.resources.maxCpu=1` rendered `cpu: 1` (a number) and the API rejected the workload. All Redis, exporter and Sentinel resource fields are now `| quote`d. So the 3.8.0 production render differs from 3.7.0 in exactly those lines; the deployed topology is unchanged.
- **Ignored vs refused.** In dev, `redis.replicas` and all `sentinel.*` sizing are **ignored**, because they have non-empty defaults Helm cannot tell from explicit values (refusing them would make `--set mode=dev` alone fail). `sentinel.publicAccess.enabled`, `sentinel.persistence.enabled` and `sentinel.auth.{password,fromSecret}.enabled` are **refused** with named `fail`s in `redis.validateMode`, because silently dropping them on an upgrade would delete a domain, volume set or credential. The wizard's Dev option switches all four off and mirrors each `fail`.
- **Availability:** production unchanged (~8 s hung-master failover). Dev has no failover: any restart is downtime until the node returns.
- **Persistence is still off by default**; adding it later needs the suspend path above. A dev release without it loses its data on every restart and on every upgrade that restarts the node, including a switch from production to dev. (Dev → production keeps the data either way: the new replicas sync from the running node before it restarts.)
- **Clients that use Sentinel discovery break in dev**; they must address `{release}-redis.{gvc}.cpln.local:6379` directly.
- **Mode switching by `helm upgrade`** is allowed in both directions (the chart cannot see the installed mode). Measured 2026-10-12:
  - **Production → dev:** Sentinel resources deleted, all three nodes stop together after the 45 s preStop, node 0 comes back as master. Full client outage **~90 s**. Node 0 was a synced replica (not the master) and still kept 1200/1200 keys with 0 acknowledged writes lost, but only node 0's copy survives, so stop writes first. Nodes 1–2's volumes are **retained** as `unused` (still billed, `desiredVolumeCount: 1`), reattached and fully resynced on a later switch back (a key deleted in dev did not resurrect), and deleted with the volume set on uninstall.
  - **Dev → production (3/3 runs):** the platform scales up the new replicas first; they boot as replicas of node 0 and full-sync while the old dev process keeps serving. Node 0 then restarts (~60 s down, far past `down-after-milliseconds 5000`), so Sentinel **always fails over** and the master ends on node 1 or 2. Data intact in every run, including with persistence OFF (100/100 kept). Sentinel-aware writers see **~7–8 s**; service-name PINGs had 0 failures. Sentinel tier ready **30–60 s** after the upgrade, release fully settled **~3–4 min**. **No reveal-grant stall** despite the new sentinel secret + grant; force-redeployment never needed.
  - **Untested risk (large datasets):** if node 0 were stopped before the new replicas finished their full sync, Sentinel could promote an incomplete replica. Mitigated by design: replica readiness requires `master_link_status:up` and `master_sync_in_progress:0`, and the platform restarted node 0 only after the replicas were ready in every run.
- **The dev boot line says "(no Sentinel)"**, so a log filter on the bare word `Sentinel` returns exactly that one line in dev (the spec's T3 check `|= "Sentinel"` = 0 is unsatisfiable). Filter on `Sentinel says`, `Sentinel at` or `Booting as` instead (0 lines in dev; positive control on any production release).
- **Measured numbers (3.8.0 cycle):**

  | What | Value |
  |---|---|
  | dev install → ready (no persistence / persistence) | ~25 s / ~35 s |
  | dev restart with persistence, no-Redis window | 62–77 s after SIGTERM (the old process serves through the 45 s preStop first) |
  | production hung-master failover (`CLIENT PAUSE`) | 8 s, 9 s |
  | production → dev, full outage | ~90 s, 0 acknowledged writes lost |
  | dev → production, Sentinel ready / write gap / settled | 30–60 s / ~7–8 s / ~3–4 min |
  | 3.7.0 → 3.8.0 (production, persistence) | every pod restarts (the chart-version tags bump the workload version), rolling, ~6 min, one Sentinel failover (master ends on node 1), 1000/1000 keys |
- **The byte-identity loop must run in bash.** zsh does not word-split `$set`, so helm errors, both renders are empty, and `diff` prints IDENTICAL on 0 lines. Print the line counts.
- **Open item (D3):** `redis.auth.password.value` (a plaintext credential in the release values) is still offered, against the standalone-datastore ruling. Tracked as a redis 4.0.0 follow-up.

### Suspend (3.9.0)
- One top-level `suspend` value drives `defaultOptions.suspend` on every workload the release renders: Redis, Sentinel (production only) and the backup cron. Default render is byte-identical to 3.8.0 apart from version tags.
- Measured 2026-10-16 in test-gvc-2 (aws-us-east-1): suspend reaches `deactivated because suspend is set to true` on both tiers in ~12-23 s; resume to all nodes answering ~1.5-2 min. **Do not trust `ready: true` right after resume** — it is the stale pre-suspend status; `exec` returns `container not found` until the replicas really start.
- Data: with persistence on, 500/500 keys on every node after a suspend cycle, node 0 still master; dev mode 200/200. Without persistence a suspend is a full data loss — the wizard's info rule says so.
- Drift: no-op #1 after the suspend cycles re-applied only the two volume sets (the known first-upgrade re-apply), no-op #2 all `Unchanged`; workloads unchanged on both.
- **Suspend + resume with `sentinel.persistence: true` used to split the cluster permanently; fixed in 3.9.0 (2026-10-20).** Before the fix: 4 of 11 runs split (0 of 5 with Sentinel persistence off). Mechanism (Sentinel log timeline): on resume redis-0's DNS lags ~5 s while a replica is already up; restored Sentinels know that replica, so one wins an election and promotes it; a booting replica's `SENTINEL RESET` then reaches that leader mid-failover (reconf-slaves) and silently aborts it (no abort event, only `+reset-master`), leaving it on the old master at the same epoch, which Sentinel never revisits because it only adopts a strictly higher epoch.
  - **The fix (replica boot script):** skip the reset when `SENTINEL REPLICAS mymaster` already lists this replica (`name` = `replica-announce-ip:port`, which equals `SELF_HOST:SELF_PORT` in default, replicaDirect and public-access modes); otherwise wait while that Sentinel's flags contain `failover_in_progress`, up to 60 s, then reset; past 60 s, skip it. The reset's original purpose (re-registering a replica Sentinel lost) is unchanged, and the check never cancels or delays a failover.
  - **Verified:** a forced-race A/B (4 nodes, failover held in reconf-slaves by `CLIENT PAUSE` on a replica, boot script run 4 s after `SENTINEL FAILOVER`): old script split 3/3 (two masters), fixed script clean 3/3. 10/10 suspend cycles (persistence on both tiers) and 3/3 (Sentinel persistence off) clean; the normal operations matrix clean on both persistence shapes (replica/master restarts, hang failovers, redeploys of each tier and both, single Sentinel restarts, 3→4→3 scaling with failovers, two no-op upgrades); 3.8.0 → 3.9.0 upgrade + failover clean; replicaDirect install, replica restart (the guard matched `replica-N…` names) and failover clean. Locally (redis:8): listed → no reset; not listed → reset; mid-failover → reset ~0.1 s after it ends; stuck failover → gives up at ~63 s.
  - **Scale-up 3→4 restarts both tiers** (master included, so Sentinel fails over) and takes >2 min to settle; checking sooner reads as unhealthy. Not related to the fix.
  - Install-suspended → resume was always safe (a fresh Sentinel config lists no replicas). Tracked in GitLab work item 5355.
- Backup cron suspends too (2026-10-16, real S3 bucket, `*/2` schedule): runs at 13:02 (failed, Redis not ready yet) and 13:04 (ok), then suspend at 13:05 → the 13:06, 13:08 and 13:10 runs did not run (job history and bucket both show the gap). Resume at 13:10 → successful runs every 2 min from 13:12. All six Redis/Sentinel processes restarted at resume (uptime from `INFO server`; the image has no `ps`).
- **The 3.9.0 README was also rewritten to the 2026-10-16 "how it works / how to set it up" rule**: test narrative removed, upgrade notes collected under one Upgrading section, the start-time temp-file cleanup corrected (it was described as start+stop lifecycle hooks; `preStop` is only `sleep 45`).

### Public access requires a password (4.0.0, work item 5622)
- **What changed:** `redis.publicAccess.enabled` without `redis.auth`, or `sentinel.publicAccess.enabled` without `sentinel.auth`, is refused at render by `redis.validatePublicAccess` (called from `workload-redis.yaml`, so it fires in both modes). An auth method counts only when it is complete: `fromSecret` needs `name` and `passwordKey`; `password` needs a value that is not one of the shipped examples (`change-me-redis-password`, `change-me-sentinel-password`, or `your-password`, the 3.0.0-3.4.3 default). Each tier is judged on its own auth block. Two wizard error rules mirror it.
- **Why:** before 4.0.0 a public tier could run with no AUTH, so anyone could read and write data, `CONFIG SET`, or drive Sentinel failovers. The README public-access example used `0.0.0.0/0` with auth off; it now shows `auth.fromSecret` on both tiers and a client CIDR.
- **Not in this version (maintainer ruling 2026-12-07):** TLS on the public hop. Public traffic, the password included, is still plain TCP; README Important Notes says so. TLS is a later follow-up.
- **Default render** is byte-identical to 3.9.2 apart from the chart-version tags; installs without public access, or with a password on every public tier, upgrade with no change.
- **Upgrade of a public, password-less production release:** refused at render. Turning auth on in a running production release deadlocks the rollout (see the password-rotation note above), so the README says to copy the data with `redis-cli --rdb` over a public port (the backup job cannot run while Redis public access is on: it dials 6379), reinstall, and load it, or stay on the installed version with a narrow CIDR; a wizard upgrade note points there. Dev mode adds the password in the same upgrade.
- **E2E:** baseline `4.0.0.yaml` (copy of 3.9.2, `upgradeFrom` 3.9.2 / 3.4.1 / 3.0.2); check `auth-required` (since 4.0.0) proves PING with the password returns PONG and without it NOAUTH, on the master and on Sentinel. CI cannot exercise public access (it needs a DNS zone), so the public path is a live test row.


## 4.0.1 (2026-12-29, work item 6103)

Image-only patch from 4.0.0: backup image `redis-backup 1.0.1`, rebuilt on current Debian packages (CVE-2026-111497, Brotli, on CISA's known-exploited list). Same backup script; no value or template changes; upgrades in place.

## 4.0.2 (2026-12-30)

- `redis.image` / `sentinel.image` pinned to `redis:8.12.2` instead of the floating `redis:8` (same digest the `redis:8` tag carried on 2026-12-30), `appVersion` `8.12.2`. 8.12.2 is a security release (Sentinel hello-message config injection, Lua debugger cross-ACL use-after-free, ACL revoked-user commands). No other value or template change; the sentinel chart is not affected by the 8.12 cluster-bus default that broke `redis-cluster` (no cluster mode here).
- A node that last started on an older 8.x (8.10 writes RDB 15, 8.12 writes RDB 17) moves to 8.12.2 on the upgrade, and the older 8.x cannot load data 8.12 has rewritten: README + wizard upgrade note.
- The Redis 8 modules are not loaded (the chart bypasses the image entrypoint that adds `--loadmodule`); README Important Notes now says so.
- E2E: baseline `4.0.2.yaml` (`upgradeFrom` 4.0.1, 3.4.1, 3.0.2 knownIssue); new check `server-version-pinned` (every Redis node and the Sentinel report 8.12.2, every node holds the starting version's key).
- **Valkey 8.1.9 → 8.1.13** (`valkeyImage`; newest 8.1.x GA, 2026-12-09). 8.1.10-8.1.13 are security and bug-fix releases, no breaking change in the notes; 8.1.13 fixes Sentinel hello-message password disclosure and config injection (CVE-2026-125944/125945) and announces the dual-channel RDB channel at `replica-announce-ip` (valkey#2846, the stale-replica symptom behind the `dual-channel-replication-enabled` warning below; the warning stays, untested). `sanitize-dump-payload` became a no-op (the chart never sets it). Image contents identical for what the chart uses (trixie, bash 5.2.37, perl, timeout, redis-* symlinks, uid 999). Default render byte-identical.
- E2E: variant `valkey` (`engine: valkey`) with check `valkey-pinned` (every node and the Sentinel report `valkey_version` 8.1.13, every node holds the starting key); `server-version-pinned` scoped off it.

## 4.1.0 (2027-01-01, work item 6113)

- **Volume backups + restore job + Capacity AI**, same design as postgres/mysql/mongodb: `backup.provider: volume`
  writes to the shared volume set `{release}-redis-dumps` (folder `{release}-redis`), retention runs in the
  backup job, the jobs' outbound firewall is closed on `volume`, and render refuses bad capacity, retention or
  `redis.capacityAI`. Default render is byte-identical to 4.0.2 apart from the chart-version tags.
- **Backup image `redis-backup:1.0.1` → `8.12.0`** (shared backup library): every backup is verified and gets a
  manifest, on buckets too; same file names (`redis-<UTC stamp>.rdb.gz`), same bucket and prefix.
- **Restore job `{release}-redis-restore`** (suspended cron, `backup.restore.resources`). It loads the dump
  into a temporary server inside the job and copies every key (with its expiry) and the function libraries to
  the master with DUMP/RESTORE; the release stays up and replicas get the keys by replication. Production:
  `REDIS_SENTINEL_HOST` = the Sentinel service address, master name `mymaster`; dev: `REDIS_HOST` only.
- **Restore limits:** empty server only unless `RESTORE_ALLOW_NONEMPTY=true` (same-named keys replaced, others
  kept); refuses a replica target and a Redis Cluster node; target must read Redis 8.12's format (a release
  on `redis:7.4` is refused with a message; a Redis 8.12 dump is refused by a Valkey target; a Valkey dump
  restores into Redis 8.12 and Valkey 8.1); search indexes, configuration, ACL users and passwords are not
  copied; dumps from `redis-backup:1.0.x` (no manifest) restore only with `RESTORE_DUMP` +
  `RESTORE_ALLOW_UNVERIFIED=true`; the job needs memory for the whole dataset (default 512Mi).
- **Removed on upgrade:** secret `{release}-redis-backup-config` (bucket and region are plain env values now)
  and policy `{release}-redis-backup-policy` (`{release}-redis-policy` already grants the redis identity
  `reveal` on the Redis and Sentinel password secrets, so the jobs need no new grant).
- **Still true:** the backup job, and now the restore job, cannot run while Redis public access is on (they dial
  6379; Redis then listens on 6380+). The restore job also cannot run with Sentinel public access on (26380+).
  The wizard warns on the first and informs on the second.
- **Firewall:** with `workload-list`, `-redis-backup` and `-redis-restore` go in the Redis list and `-redis-restore`
  in the Sentinel list; the chart adds neither.
- **Values file that pins `backup.image`** to `1.0.x` keeps the old image: backups still run, the restore job
  and the volume provider do not (wizard info / warning).
- **The kept dump volume set blocks a same-name reinstall** unless `backup.volume.existingVolumeset` names it,
  and it is billed until deleted.
- E2E: baseline `4.1.0` (`upgradeFrom` 4.0.2, 4.0.1, 3.4.1, 3.0.2 knownIssue), variant `volume` (volume
  backups, `redis.capacityAI: true` at `minCpu: 25m`, `keepOnUninstall: false`). Running the jobs is a live
  test row: the harness cannot start a cron.
- **Live-tested 2027-01-01 (image build `pr-24`):** production with both passwords: volume backup, restore refused on a non-empty master, flush + restore through Sentinel (20,007 keys, two databases, TTL, fingerprint equal, both replicas synced; the cron resolves the short master name Sentinel returns). Dev mode: backup, flush, restore, and `RESTORE_ALLOW_NONEMPTY` (same-named key replaced, other key kept). `minCpu: 25m` is rejected by the API without Capacity AI and accepted with it. 4.0.2 → 4.1.0 with aws backups: the config secret and backup policy are deleted, nodes stay ready, data kept. Uninstall keeps the dump volume set. drift-diff clean; third no-op upgrade all `Unchanged` (the first two re-apply a few resources). Not tested live: a real bucket with the new image, `existingVolumeset` + `RESTORE_FROM` (same chart logic as mongodb 2.0.0, proven there), a restore of a `1.0.x` dump, a dataset near the restore job's memory limit.
