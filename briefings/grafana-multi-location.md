# grafana-multi-location

## What it is

- Grafana OSS **13.1.3** in every location of an EXISTING multi-location GVC (since 2.0.0; 1.x created its
  own), behind one georouted `*.cpln.app` endpoint, with all app state in a **stretched Patroni cluster**
  (`postgres-multi-location` subchart, which consumes `etcd-multi-location` — three levels).
- **Two alerting shapes, one knob: `alerting.highAvailability.enabled`, default `false`.**
  - **OFF:** the UI tier scales freely with alert execution off; a separate **single-replica** workload in
    `alerting.location` evaluates. Exactly-once is a property of the topology — nothing is elected.
  - **ON:** no evaluator workload; every UI instance evaluates and a stretched Redis
    (`redis-multi-location` subchart) coordinates exactly-once *notification*. Survives losing a location.
    **Requires 3+ locations** (render `fail`).
- Grafana is **stateless** (no volumeset, no sticky sessions). AGPL-3.0, nothing enterprise-gated.

## Common use cases

- One dashboarding surface for teams in several regions, each served locally.
- Grafana that keeps serving when a region is lost, with the database failing over automatically.

## Architecture on cpln

| Resource | Purpose |
|---|---|
| `workload` (standard) `{release}-grafana` | UI/API tier, `replicas` per location, public by default |
| `workload` (standard) `{release}-grafana-alerting` | Dedicated evaluator: 1 replica in `alerting.location` (other locations scaled 0/0, which report `ready: false` — normal), never public. Absent with `alerting.enabled: false` or HA on |
| `policy` `{release}-grafana-gvc-policy` | `view` on the ONE install GVC (`targetLinks`, never `target: all`) for the boot location check |
| `identity` + `policy` | One identity for every Grafana workload; `reveal` on exactly the mounted secrets; byte-identical in both modes. No cloud bindings |
| `secret` `{release}-grafana-datasources` | Provisioning file; only when `datasources.definitions` is set |
| subchart `postgresML` (postgres-multi-location **3.0.0**) | HAProxy leader endpoint per location (Grafana's only path in); members admit only the database's own workloads, etcd only the members; Patroni REST writes need `patroni` + the secret's password |
| subchart `redisML` (redis-multi-location 4.0.0 since 3.1.0) | **Only with HA on:** Redis + Sentinel, one each per location |

Render: **19** documents HA off, **29** HA on at 3 locations; **no `kind: gvc`**.

## Key knobs

| Knob | Default | Meaning |
|---|---|---|
| `global.locations[]` | 3 AWS × 1 | ≥2, ≥3 with HA; `replicas` is DATABASE members per location only; every entry must exist in the GVC |
| `image` / `replicas` | `grafana/grafana:13.1.3` / `1` | Alpine image required (boot wrapper needs a shell); `replicas` = UI instances per location |
| `database.maxOpenConn` | `10` | Render-time budget `(replicas × locations + 1) × this` ≤ 80; the `+1` is dropped when no evaluator |
| `alerting.enabled` / `.highAvailability.enabled` / `.location` | `true` / `false` / `aws-us-east-1` | `enabled: false` + HA `true` fails; `location` and `alerting.resources` are ignored with HA on |
| `admin.passwordSecretName` / `.secretKeySecretName` | `my-grafana-admin-password` / `my-grafana-secret-key` | Required prerequisite opaque secrets; the secret key is permanent |
| `postgresML.postgres.credentialsSecretName` | `my-grafana-db-credentials` | Required dictionary: `username`, `password`, `database` |
| `postgresML.primaryLocation` | `aws-us-east-1` | Deviates from the subchart's `""` on purpose — no read/write splitting |
| `postgresML.etcd.tuning.*` | `periodic` / `1h` / `0` | Compaction must stay on or etcd fills its quota and goes read-only |
| `redisML.{redis,sentinel}.passwordSecretName` | `""` | Opt-in auth; a wrong name stops the UI tier too (Grafana mounts it) |
| `redisML.engine` | `redis` | `valkey` only at install time |
| `datasources.*`, `smtp.*`, `publicAccess`, `internalAccess` | off / `true` / `same-gvc` | Whichever instance evaluates is what sends mail |

## Invariants — do not break

- **`grafana-ml.postgres.host` duplicates the subchart's proxy name** (`{release}-postgres-proxy`) because a
  parent cannot call a subchart helper. Change one side only and Grafana never reaches a database. Same for
  `{release}-sentinel` and the master name `mymaster` against redis-multi-location.
- **The DB gate probes HAProxy `/healthz` (8404) for 3 consecutive passes, bounded at 300 s;**
  `livenessProbe.initialDelaySeconds: 360` is coupled to it. A TCP gate on 5432 passes with no primary.
- **The UI tier starts staggered** (15 s steps; evaluator first with HA off, the `primaryLocation` location
  first with HA on). The first offset is not zero on purpose. Grafana's migration lock
  (`pg_try_advisory_lock`, no retry) still makes a few instances exit once on a cold install — expected.
- **The HA peer name is `$(hostname)`** — uniqueness, not order; a standard workload has no index to use.
- **No port 9094 / `ha_advertise_address`:** gossip needs UDP, which the platform lacks; Redis needs no peer port.
- **The Sentinel address is the explicit per-location list, not the VIP** (service DNS is location-local).
- **The evaluator's endpoint-rewrite wrapper exists only on the HA-off path;** do not copy it onto the UI tier.
- **Subchart firewalls cannot receive the parent's workload names**, so `validateSubchartFirewall` refuses
  `workload-list` without the Grafana links. `postgresML.proxy.enabled: false` is refused (`validateDatabaseEntry`).
- **Boot check severity:** a replica outside `global.locations`, or an evaluator outside `alerting.location`,
  is FATAL; declared locations missing from the GVC is a WARNING (Grafana holds no data). Open ruling: a
  missing `alerting.location` is only a warning, though nothing ever evaluates.
- **1.x → 2.0.0:** render `fail` on `global.gvc` (the message usually names `etcd-multi-location`, the deepest
  chart). In-place path: README "Upgrading in place from 1.1.1" (`scripts/keep-gvc.py`).

## Troubleshooting traps

- A wedged install is almost always a missing prerequisite secret (three required).
- Never rotate the secret key: every stored datasource credential becomes unreadable; rules fail silently.
- Both workloads carry the admin bootstrap env: without it an evaluator winning the empty-database race
  would create `admin`/`admin` on a public UI.
- Every `helm upgrade` restarts all database members together (`maxUnavailableReplicas` is dropped on
  stateful) — a planned outage; with HA on it also gives a brief duplicate-notification window.
- An upgrade adding a secret reference pauses the rollout up to ~10 min while Helm reports success; it self-heals.
- If the Patroni primary bootstraps outside `primaryLocation` (90 s preference), migrations run cross-region
  and the install is slow and noisy; check the leader's log before calling it a defect.
- HA on: "every alert twice" = Redis unhealthy (never silent); the sender is unpinnable (sorted peer name);
  peer keys have a 5-minute TTL. HA off: restarting the evaluator re-notifies; silences must be created on the
  evaluator from inside `alerting.location`.
- Per-location hostnames load dashboards with empty panels (absolute `root_url`); no `csrf_trusted_origins` knob
  ships because the mechanism was never confirmed.
- `upstream connect error ... connection timeout` on a datasource = an unsubstituted `YOUR_GVC` placeholder.
- Never suspend a location: its endpoints vanish from other locations' discovery while status reads healthy.

## E2E

`grafana-multi-location/tests/`, baselines 3.0.0 (`upgradeFrom` 2.2.0) and 3.1.0 (`upgradeFrom` 3.0.0): `grafana-database-ok`, `admin-login`,
`dashboard-reaches-every-location`; since 3.0.0 `grafana-reaches-only-the-proxy`, `patroni-rest-needs-auth`,
`dcs-has-no-password`. Our test slots have no 2+-location GVC, so CI is the live multi-location proof. No baseline turns alerting HA on, so CI never installs redisML.

**3.1.0 (2026-12-11, dependency sweep, minor):** redis-multi-location 3.1.0 → 4.0.0, which refuses public access without a password; redisML is never public here (Grafana reaches Sentinel in-GVC), so only a values file passing `redisML.*.publicAccess` through itself is affected. Render identical to 3.0.0 apart from chart-version labels, HA on or off.

## 3.1.1 (2026-12-29, work item 6103)

Image-only patch from 3.1.0: backup image `postgres-backup 17.2.0`, rebuilt on current Debian packages (CVE-2026-111497, Brotli, on CISA's known-exploited list). Database image `postgresML.image` moves to `controlplanecorporation/patroni-postgres:0.8.1`: the published 0.8 plus the Brotli package update only (built FROM 0.8, because 0.8's pinned pgvector build has left PGDG; Dockerfile kept as images/patroni/dockerfile.0.8.1). Same backup script; the upgrade restarts the Patroni members (README upgrade section).

## 3.1.2 (2026-12-30, work item 6103)

Dependency-only patch from 3.1.1: the bundled HA database moves from `postgres-multi-location` 3.0.0 to 3.0.3 (HAProxy 2.9 → 3.0.33, CVE-2026-55203, 2.9 end of life; PgBouncer 1.25.1 → 1.25.2, CVE-2026-6665, off by default; CREATE DATABASE name quoting). No value changes; upgrades in place. E2E: baseline only (the CI shape runs with alerting HA off, so no database proxy renders).

## 3.2.0 (2027-01-01, work item 6103)

Image-only minor from 3.1.2: `grafana/grafana` 13.1.3 → 13.1.13, the newest patch of the 13.1 line, instead of the scanner's 13.4.1. 13.1.13 carries every CVE fix named in 13.2.x-13.4.1 except CVE-2026-103506 (13.2-only, experimental `kubernetesSsoSettingsApi` toggle); Go 1.26.12, Alpine 3.24.4. Fixes include CVE-2026-142621 (critical, SQL expressions race), -130388, -100105, -107561, -102589, -111024. Image config (USER 472, `/run.sh`, bash + curl the boot wrappers need) is unchanged, and `pkg/services/ngalert/notifier/redis_peer.go` (the Sentinel address parsing `grafana-ml.redis.sentinelAddrs` relies on) is byte-identical to v13.1.3. Default `redisML.valkeyImage` 8.1.9 → 8.1.13 (the scanner's Valkey finding; renders only with alerting HA on and `engine: valkey`), wizard example text updated. Subcharts unchanged (postgres-multi-location 3.0.3, redis-multi-location 4.0.0). The database render is identical to 3.1.2; README keeps the stop-edits precaution. E2E: baseline 3.2.0 (`upgradeFrom` 3.1.2, 3.0.0); `grafana-13-1-13` (`since: 3.2.0`) reads `/api/health` of both tiers from the evaluator's location.
