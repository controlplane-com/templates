# Manticore — Maintainer Briefing

## What it is

- A **Galera-replicated Manticore Search cluster** plus a Control Plane-specific **orchestrator** (our own code, `controlplane-com/manticore-orchestrator`) that performs coordinated CSV imports from S3 into every replica using a dual-slot (A/B) swap, so searches keep serving during a reload.
- Manticore is GPL-2.0 and free to self-host; the orchestrator/agent/UI/backup images are ours. `appVersion` tracks the Manticore image (`25.0.0`), not the orchestrator (`v6.0.5`).
- **Not a general-purpose search service you point an app at and forget.** The value is the bulk-import pipeline: data arrives as CSV in a bucket, and the orchestrator turns it into a distributed table.

## Common use cases

- Full-text search over a large dataset that is regenerated periodically upstream (address books, catalogs, reference data) and republished as CSV.
- A read-heavy search tier that must stay up while data is reloaded.
- Multi-segment tables: one logical table fanned across several CSVs and queried as one distributed table.

## Architecture on cpln

| Resource | Purpose |
|---|---|
| `workload` (stateful) `{release}-manticore` | searchd + **agent sidecar**; `replicaDirect: true`, peers found as `{workload}-{i}.{workload}` |
| `workload` (standard) `{release}-orchestrator-api` | REST API; coordinates init/import/repair/backup, drives the cron job via the CPLN API |
| `workload` (cron) `{release}-orchestrator-job` | Does the actual work. **Ships suspended**; `orchestrator.action` selects init/import/health/repair |
| `workload` (standard) `{release}-ui` | Dashboard. Internal-only unless `orchestrator.ui.publicAccess.allowedCIDRs` lists ranges (3.0.0) |
| `workload` (cron) `{release}-manticore-backup` | Optional physical backups of the delta and main tables to S3 |
| `workload` ×2 (standard + cron) | Optional k6 load-test runner and the controller that scales it 0→N→0 |
| `volumeset` ×2 | Per-replica `ext4` data volume, plus a `shared` volume used to hand import artifacts between the job and the replicas |
| `identity` ×3–6 + `policy` ×3–5 | S3 via cloud account; `reveal` on exactly four secrets; `exec.runCronWorkload` so the API can trigger the job |
| `domain` | Optional; every path → UI (3.1.0; 3.0.0 and earlier also routed `/api/*` straight to the firewall-closed orchestrator API) |

## Key knobs (defaults as shipped in 3.1.0)

| Knob | Default | Meaning |
|---|---|---|
| `orchestrator.agent.tokenSecretName` | `my-manticore-agent-token` | **REQUIRED prerequisite opaque secret** — must exist before install |
| `orchestrator.ui.publicAccess.allowedCIDRs` | `[]` | 3.0.0; replaces the 2.1.0-2.3.0 boolean `publicAccess.enabled` (which opened `0.0.0.0/0`). Empty = internal-only; `/0`, IPv4 broader than `/8`, IPv6 broader than `/32` and malformed entries `fail` at render |
| `orchestrator.ui.internalAccess.type` | `same-gvc` | New in 2.1.0; was hardcoded |
| `orchestrator.agent.resources.maxCpu` / `.maxMemory` | `250m` / `512Mi` | Renamed from `cpu` / `memory` in 2.2.0 (the block also has `minCpu`/`minMemory`); the old names `fail` |
| `manticore.autoscaling.minScale` / `maxScale` | `3` / `4` | `minScale` is also the replica count the orchestrator coordinates across |
| `manticore.resources.cpu` / `.memory` | `4` / `8Gi` | Limits only — bare names are correct per the 2026-08-06 ruling |
| `manticore.volumeset.capacity` / `sharedVolumeset.capacity` | `200` / `100` (GB) | Sized for real datasets; shrink for a trial install |
| `manticore.volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | 2.3.0; per-replica volume only |
| `buckets.sourceBucket` / `cloudAccountName` / `awsPolicyRefs` | `my-manticore-*` | AWS only. **Read-only is sufficient** (see below). `buckets.awsRegion` is not read by any template |
| `orchestrator.action` / `schedule` / `suspend` | `import` / hourly / `true` | The cron ships suspended; the schedule only matters once un-suspended |
| `tables[]` | one `addresses` example | `segmentCount` must equal `len(csvPath)` — enforced by a render-time `fail` |
| `orchestrator.backup.*` | disabled | Separate bucket, cloud account and policy — the only one needing S3 write |
| `loadTest.*` | disabled | k6; `loadTest.controller.schedule: ""` means manual trigger only. Results (thresholds included) are read from the runner's own `cpln logs` |

## Troubleshooting / considerations

- **The agent token is a prerequisite secret as of 2.1.0.** 2.0.1 and earlier shipped a **real working token as a values default**, so every install that did not override it shared one credential published in a public repo. Installing 2.1.0 without creating the secret first leaves the deployment waiting on a secret that does not exist — which looks like a platform fault, not a missing prerequisite. The README carries the `cpln secret create-opaque` one-liner.
- **The UI has no login of its own, and never did.** It holds `ORCHESTRATOR_AUTH_TOKEN` server-side and injects it on every `/api/*` request it proxies, so reaching the UI *is* holding the admin token — imports, restores and repairs included. 2.0.x defaulted it to public; 2.1.0-2.3.0 had a `publicAccess.enabled` switch to `0.0.0.0/0`; 3.0.0 (work item 5622) replaced it with an IP allowlist (`allowedCIDRs`, the temporal 3.1.0 pattern) and refuses whole-internet ranges. No login was added to our UI image (maintainer ruling).
- **Every other port stays closed to the internet in every version:** Manticore 9306/9308/9312 (no auth) and the orchestrator API (bearer token) render `inboundAllowCIDR: []` unconditionally; only the UI has an external knob.
- **A public 2.x release fails its 3.0.0 `helm upgrade` at render** (`publicAccess.enabled: true` → `manticore.validateUiAccess` names the replacement). `enabled: false` is accepted and ignored. The wizard upgrade instead drops the key with a note in the carry-over report and a note on the Access step (lint requires a migration for a removed key). `domain.enabled` now also needs a non-empty list: the domain routes only to the UI and the API, both firewall-gated (3.1.0: the UI only).
- **2.1.0 is a clean break with render-time guards.** Carrying 2.0.x values forward fails fast: `orchestrator.agent.token` and `orchestrator.ui.allowExternalAccess` each `fail` with the replacement named. This is deliberate — silently ignoring the old UI key would have re-exposed the console.
- **`targetQuery: {match: all, terms: []}` grants the policy over EVERY secret in the org.** It sat next to `targetLinks` in manticore 1.x–2.0.1, making those links decorative and handing four identities `reveal` on unrelated org secrets — dynamically, including secrets created later. Measured 2026-08-17 with `cpln secret access-report`: an identity bound through that shape had `reveal` on a secret it was never linked to, while a `targetLinks`-only control identity did not. Removed in 2.1.0. **`opensearch` 1.0.0/1.0.1 still carries the same block** (gated behind `demoLogs.enabled`) — not fixed here, flagged for the maintainer.
- **The source bucket needs READ ONLY — this was documented backwards until 2026-08-18.** The chart set `INDEXER_WORK_DIR=/mnt/s3/indexer-temp`, and everyone (including the briefing) concluded imports write scratch into the user's data bucket, so the README mandated `PutObject`/`DeleteObject` on it. The env var is dead: the string appears in **neither** the v6.0.5 orchestrator nor the agent binary. The indexer's real `workDir` is `/mnt/shared/indexer-output/...` on the shared volumeset, and S3 appears only as `source=`. Proven by running real imports under a strictly read-only policy on two separate releases — 500 rows, counts cross-checked against the source CSV, bucket byte-identical afterwards — and `repair` likewise never touches it. The var is now removed and the README policy is read-only. **Only the optional backup bucket needs write**, and it has its own bucket, identity and policy.
- **`orchestrator.backup.*` never worked before 2026-08-18, for a one-line reason.** The startup script wrote the generated searchd config to `/tmp`, but the agent runs `manticore-backup --config=/var/lib/manticore/manticore-runtime.conf` with that path **compiled into the binary** — and `/tmp` is per-container, so the agent could never see it. Every backup died on `Failed to find passed config[0]`. The config now lives on the data volume (both containers mount it), and delta + main backups and a restore are all verified end to end against a real bucket. If a backup ever fails on a config path again, this is the file to look at.
- **`maxUnavailableReplicas` is dropped by the API on a stateful workload**, so 2.0.x rendered permanent drift and implied a serialized rolling restart that was never in force. 2.1.0 stops sending it and declares what the API backfills instead; a rendered-vs-stored diff over all four core workloads is now clean apart from the catalog-wide `identityLink` qualification.
- **Every `helm upgrade` costs a full serial rolling restart — a no-op one included.** Measured 542 s at the default 3 replicas (`scalingPolicy: OrderedReady`, one replica at a time); the earlier round measured 388 s. Data survived intact both times and searches keep serving from the replicas still up, but anything that changes a mounted secret (a `tables[]` edit changes the schema secret) pays it too. Now stated in the README.
- **Multi-segment and `clusterMain: true` are NOT proven, and the failures are noisy — treat this as open.** Under a deliberately under-resourced cluster (1 CPU / 4 Gi vs the shipped 4 / 8 Gi), a 2-segment import completed once out of three attempts; `clusterMain: true` failed twice with `replication timeout: table addresses_main_a_1 not replicated to all nodes after 30 attempts`, and the other failure was replicas taking a platform SIGTERM mid-import ("agent did not recover within 5m"). The one success still left one replica with an empty segment, so per-replica counts disagreed (500 / 502 / 252). **None of it was S3-related** — every segment reads from the mount and writes to `/mnt/shared` — so it does not change the read-only conclusion above. Needs a dedicated round at default resources before either is claimed to work; the orchestrator's own 3→4→3 scale cycle during an import is the first thing to rule out.
- **The API stores `containers[].env` alphabetically sorted** (measured 2026-08-17). Charts render env in logical order, so rendered-vs-stored always differs by ordering. Benign and catalog-wide, but it will show up in any drift investigation.
- **An install alone indexes nothing.** Tables exist but are empty until an `init` then an `import` is triggered. A "search returns no results" report is almost always this.
- **`manticore.firewall.internalAccess.type` must stay `same-gvc`** — Galera replication between replicas depends on it. Manticore's own 9306/9308 ports are unauthenticated and rely entirely on that firewall.
- **Uninstall deletes both volumesets**, so indexed data does not survive a reinstall.

## Status

- 2.1.0 is a security fix (token secret, UI default, org-wide policy grant), drift pre-emption, and — after two test rounds — the first version in which `orchestrator.backup.*` has ever worked.
- Live-tested end to end on `test-gvc-3`: cluster bootstrap, import from S3 under a read-only policy, delta + main backup to a real bucket, restore, `repair`, the k6 load test, both access knobs, and a no-op-upgrade drift gate (all `Updated` resources proved spec-identical; only the release tag moved).
- **Open for the maintainer:** multi-segment / `clusterMain: true` (above), and a restore that lands on the cluster unevenly — after a restore plus a rolling restart, one replica had the restored rows and another did not while every node reported `synced`. Verify per-replica counts after a restore rather than trusting the cluster status.
- **In-place validation fix, 2026-09-28 (versions 1.0.0–1.2.0).** These shipped versions failed marketplace/CI validation: `.Values.cpln.gvc` (missing `global`) is a nil-pointer at render (the orchestrator-API hostname), and their `manticore.tags` emitted too few marketplace tags (1.0.0/1.1.0 none; 1.2.0 missing `cpln/marketplace-gvc`). 1.0.0's description was also a 20-word block scalar (card clips past 15). Fixed **in place** (maintainer ruling: patch immutable old versions so every version validates) — gvc reference corrected, `manticore.tags` delegated to `cpln-common.tags` (+ the `cpln-common` dependency), 1.0.0 description trimmed to the 7-word line the later versions use. **1.3.0 and 2.x were already clean and were not touched.** This edits `templates/`, so it is not byte-identical — but no new version, by explicit ruling, since these versions are already broken and unusable as shipped.

## What 3.1.0 changed

- Work item 5622 follow-up, custom domain only (`domain.enabled`; default installs render the same apart from the version tags). One route, `/` → `{release}-ui:3000`: the UI's Express server proxies `/api/*` to the orchestrator API with the token (`ui/server.ts` in manticore-orchestrator v6.0.5), and the SPA calls `/api` on its own origin (`baseURL: '/api'`). The old `/api/` route sent the browser's token-less calls straight to the orchestrator API, whose external firewall is `inboundAllowCIDR: []`, so domain mode's dashboard could not load its data.
- The domain's CORS block (`allowOrigins: '*'` + `allowCredentials: true`) is gone: the UI is same-origin and neither the UI nor the API sets CORS headers itself, so no origin is granted. With it, any site an allowlisted admin opened could read the admin API's answers through the domain.
- `gvcLink` is gone too: path routing needs none, and with it every workload in the GVC was served at `<workload>.<domain>` (each still behind its own firewall).
- Live-tested on a data-test.uk subdomain. Two fixes came out of it: the UI container declares `ports: [{number: 3000, protocol: http}]` (with the `port: 3000` shorthand the domain route answered 502 "protocol error"; the canonical endpoint was fine either way), and the domain declares the `acceptAllSubdomains: false` and default `tls` block the API stores (otherwise every upgrade reported the domain `Updated`). CI cannot catch a return to the shorthand: no identity may view the UI workload, and the domain needs DNS.
- For maintainers: 3.0.0 and earlier could never create the domain; the API rejects `gvcLink` together with `ports.routes` ("Only one of gvcLink or ports.routes may be configured").

## What 3.0.0 changed

- Work item 5622 (security): `orchestrator.ui.publicAccess.enabled` (0.0.0.0/0, no login) became `orchestrator.ui.publicAccess.allowedCIDRs` with render-time refusals for `/0`, too-broad and malformed ranges, the legacy key when true, and a custom domain with an empty list; every refusal mirrored in the wizard.
- First E2E tests (`manticore/tests/`): the default install plus an `[allowlist]` variant at 1 CPU / 4Gi and 10 GB volumes, upgrade from 2.3.0. Checks: the UI proxies the API with the token while a token-less call gets 401; the UI answers internally and its public endpoint returns 403 to an unlisted address. No import: CI has no bucket or cloud account, so the baseline names a cloud account that does not exist.
- Open (fixed in 3.1.0): the domain's CORS block allowed any origin with credentials.

## What 2.3.0 changed

- A volume snapshot schedule knob for the per-replica volume (`manticore.volumeset.snapshots.schedule`, `retentionDuration` 7d), **daily by default** (03:00 UTC; maintainer ruling 2026-11-25: snapshot the data volume, never the import scratch volume). 2.2.0 and earlier rendered `retentionDuration` with no schedule, so none were ever taken (work item 5219). A schedule more frequent than hourly fails at render (`manticore.validateSnapshots`, mirrored in the wizard).
- The `shared` volumeset (import scratch under `/mnt/shared`) still has no snapshots block: scratch, rebuilt by the next import.
- No E2E tests in 2.3.0 (onboarded in 3.0.0, without imports).
