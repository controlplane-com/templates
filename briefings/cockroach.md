# CockroachDB — maintainer briefing

**What it is.** CockroachDB — distributed SQL with PostgreSQL wire compatibility — spanning one or more
locations, with a PgBouncer pooler in front and optional backups to S3/GCS. **From 2.0.0 it deploys into
an existing GVC and creates none of its own. From 3.0.0 PgBouncer is a password gate (ticket 5632).**

**Common use cases.** Applications that want PostgreSQL semantics but must survive the loss of a whole
region, and multi-region deployments needing a single logical database rather than per-region shards.

## Architecture

| Resource | Notes |
|---|---|
| workload `-cockroach` (stateful) | nodes per location, `replicaDirect`, drain hook on shutdown |
| workload `-cockroach-pgbouncer` (standard) | connection pooler, autoscales on RPS **per location**; from 3.0.0 `auth_type = scram-sha-256`, userlist built at boot from the users secret, never `root`/`node`/`admin` |
| volumeset | `ext4`, one per node; daily snapshots kept 7 d from 2.1.0 (none were ever taken through 2.0.0) |
| secrets | cockroach startup script, pgbouncer startup script, a `dictionary` db-config secret; **prerequisite** users secret (3.0.0) |
| workload `-cockroach-backup` (cron, optional) | `BACKUP INTO` S3/GCS; **carries no identity** — the nodes do the upload; from 3.0.0 always connects to the nodes on 26257 (PgBouncer refuses its passwordless root) |
| identity + policy | `reveal` on this release's secrets |
| **policy `-cockroach-gvc-policy`** | **new in 2.0.0** — `view` scoped to the ONE install GVC, for the boot-time location check |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `locations` | `[{aws-us-east-1, replicas: 3}]` | top-level from 2.0.0 (was `gvc.locations`); **single-location default**, was 3×3 |
| `image` | `cockroachdb/cockroach:v25.4.0` | `appVersion` `25.4.0`, bare — correct |
| `resources` | `cpu: 2`, `memory: 4Gi` | limit-only block, so bare names are right |
| `multiZone` | `false` | **confirm the GVC's locations support multi-zone first** — an unsupported location accepts it and wedges with no error. Isolated 2026-08-27 to *stateful + block volumeset* in `aws-us-west-2`; standard workloads and volume-less stateful ones are fine there, and east-1/east-2 are unaffected |
| `pgbouncer.enabled` | `true` | 2–4 replicas **per location** |
| `pgbouncer.usersSecretName` | `my-cockroach-users` | **3.0.0, required while PgBouncer is on** (render `fail` when empty). Dictionary: key = SQL user, value = password, mounted whole as a directory; must hold a key for `database.user`, else PgBouncer exits 1 with a FATAL line |
| `internal_access.type` / `.workloads` | `workload-list` (was `same-gvc`) / `[]` | only read with PgBouncer off; there 3.0.0 admits only the listed workloads and refuses at render anything but `workload-list` AND an empty list (`cockroach.validateAuth`), because the nodes trust every user. A 2.x PgBouncer-off release that relied on the old `same-gvc` default has no `internal_access` in its values, so its upgrade is refused until it lists its clients |
| `pgbouncer.internal_access.type` | `same-gvc` | `same-org` kept: every client now needs a password |
| `backup.enabled` / `.location` | `false` / `aws-us-east-1` | `.location` must be one of `locations` — **enforced at render** |

## What 2.0.0 changed

- **No `kind: gvc`.** `gvc.name`/`gvc.locations` removed; a render-time `fail` refuses any values file still carrying a `gvc:` key, because a `helm upgrade` across that boundary deletes the GVC and everything in it.
- **In-place 1.5.0 → 2.0.0, keeping the GVC (5434):** README "Upgrading in place from 1.5.0" — `scripts/keep-gvc.py`, `--gvc` = the 1.x GVC, `gvc.locations` → `locations` unchanged. Same resource names, `--cluster-name`, `--locality` and join hosts. Render-verified only, not live-proven.
- **`defaultOptions.minScale/maxScale: 0`** on both the cockroach and pgbouncer workloads, with `localOptions` supplying the real counts. Closes "the GVC has a location the values do not list" by construction. Previously `defaultOptions.minScale` was `locations[0].replicas`, so an unlisted GVC location silently started **three more CockroachDB nodes** that joined the cluster.
- **PgBouncer's backend list moved out of Helm** into its own startup script, deriving from the same `CRDB_*` env the nodes use for `--join`. The two tiers can no longer disagree.
- **Boot-time GVC read** (`$CPLN_ENDPOINT/org/$CPLN_ORG/gvc/$CPLN_GVC`) — hard-fails on a node with no data, warns on one that already has data.
- **Render-time check that `backup.location` is one of `locations`.**
- **`replicas: 0` is now refused** — it used to suspend a location while still counting it as a region.

## What 2.1.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`cockroach.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply.
- E2E tests onboarded (`nodes-live`, `write-read-via-pgbouncer`, `data-survives-upgrade`; upgrade from 2.0.0).

## What 3.0.0 changed (ticket 5632, security)

- **PgBouncer password gate.** 2.x wrote `"root" ""` and `"myuser" ""` with `auth_type = trust`: any workload that reached 5432 (same-gvc default, or the whole org) was root. 3.0.0 builds the userlist from the prerequisite users secret, `scram-sha-256` with plaintext passwords in `auth_file`; PgBouncer still logs in to the insecure nodes without a password.
- **`root`, `node`, `admin` refused case-insensitively** (CockroachDB folds user names to lower case), and empty passwords refused; each logged. The e2e baseline's users secret carries `root` and `Admin` keys so the refusal is exercised. Admin = `cpln workload exec` into a node, `cockroach sql --insecure --host=localhost:26257`.
- **PgBouncer off requires a non-empty `workload-list`** (render fail + wizard error rules + `<3.0.0` carry migration to `workload-list`). Every listed workload is root. An empty list is refused rather than rendered, because it would silently cut every client off.
- **`database.user` of root/node/admin (any case) is refused at render while PgBouncer is on** (wizard rule mirrors it); the start script also exits with its own FATAL line.
- **The userlist loop skips the platform's `___cpln___*` file** present in every dictionary mount, and refuses (logs + skips) a password containing a line break.
- **Readiness probe** runs `/tmp/ready.sh`, written at boot: `SELECT 1` through PgBouncer as `database.user` with a boot-time copy of its password.
- **Backup** goes direct to the nodes (backup.sh's `--insecure` root would be refused by PgBouncer); no image change.
- **Upgrade 2.x → 3.0.0:** no data migration; the node spec changes only in its version tags, but that still rolls the nodes one at a time (as on every version bump), and PgBouncer and the backup cron redeploy. Clients must add passwords; clients that used `root` must move to a named user.
- **Not in 3.0.0:** certificate-based secure mode (an insecure cluster cannot be converted by a rolling restart; would need a new release + restore). Remaining risk, documented: exec/port-forward permission on the nodes, PgBouncer or the backup job = root.
- E2E: new checks `pooled-login-password-gate` (right password works; wrong, missing and root refused) and `write-read-direct`; `write-read-via-pgbouncer` capped at 2.1.0; upgrade from 2.1.0 with `values: new`.

## Troubleshooting traps

- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **The startup guards are the first thing to read in `cpln logs`.** Every one prints a `[cockroach]`-prefixed line naming exactly what is wrong. A node in an undeclared location exits 1; a node whose GVC lacks a declared location exits 1 only if it has no data yet.
- **`SURVIVE REGION FAILURE` used to fail silently.** It ran bare under `set -e` inside a backgrounded subshell, so a failure killed the subshell without printing an error *or* the completion line, while the install reported success and the database sat at the default zone survival goal. 2.0.0 wraps it and prints `SHOW REGIONS FROM CLUSTER` on failure. If you are debugging a 1.x cluster, check the survival goal directly — do not trust the log's silence.
- **The documented restore in 1.x could not work.** `backup.sh` runs `BACKUP INTO` with no target, i.e. a **full-cluster** backup, and 1.x told users to restore it with a bare `RESTORE FROM LATEST IN`. CockroachDB refuses a full-cluster restore on any cluster that has user databases, and this template always creates `mydb` + `myuser` on first deploy — so the documented command fails with `full cluster restore can only be run on a cluster with no tables or databases`. Measured locally. 2.0.0 documents `RESTORE DATABASE mydb ... WITH new_db_name` for a live cluster, and drop-then-restore for a full-cluster restore.
- **The cluster runs in insecure mode** — the drain hook calls `cockroach node drain --insecure`. The nodes trust any user; from 3.0.0 the only password check is PgBouncer's, and the nodes' firewall admits this release's own workloads only (with PgBouncer off, the listed workloads).
- **PgBouncer not ready after 3.0.0 upgrade:** read its log for `[pgbouncer] FATAL` (users secret lacks a `database.user` key) or a wedge with no logs at all (users secret missing, or not revealable). It reads the secret at boot: after editing it, `force-redeployment` PgBouncer.
- **Survivability comes from location count.** Fewer than three locations cannot survive a region loss no matter what CockroachDB is configured to do, and 2.0.0's default is one location.
- **Env vars are `CRDB_`, not `COCKROACH_`.** The cockroach binary maps `COCKROACH_<FLAG>` onto its own flag defaults, so that namespace belongs to it. (Measured: unknown `COCKROACH_*` names are currently ignored without complaint — but the collision risk is free to avoid.) `CPLN_*` is rejected outright by the API at apply time.
- **The GVC read is bounded with `timeout`, not curl's `--retry`.** Measured in this image against an unroutable address: `--max-time 10 --retry 3 --retry-delay 2` cost **46 s per call**, because `--max-time` is per attempt. The shipped form (3 shell retries of `timeout 8 curl --max-time 6`) completes the whole guard in ~22 s worst case and still starts the node with a warning.
- **2.1.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.

## 3.0.1 (2026-12-28, work item 5729)

Image-only patch from 3.0.0: PgBouncer `edoburu/pgbouncer:v1.25.2-p0` (CVE-2026-6665 in 1.25.1). No value or template changes; upgrades in place.
