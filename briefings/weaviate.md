# Weaviate — Maintainer Briefing

## What it is
- Weaviate, the open-source (BSD-3) AI-native vector database: stores objects alongside their vector embeddings and serves hybrid (vector + keyword) search over them. Free to self-host, no registration, no key.
- Template ships `semitechnologies/weaviate:1.39.18` (appVersion `1.39.18`, from 1.4.0; 1.3.0 shipped 1.38.25, 1.2.0 and earlier 1.38.0) as a 3-replica raft cluster, one persistent volume per replica.
- Optional AI modules let Weaviate call a provider (OpenAI, Anthropic, Cohere, HuggingFace) to embed on insert and query, instead of the caller supplying vectors.

## Common use cases
- Semantic / hybrid search over a document corpus, with the app supplying its own embeddings (`defaultVectorizerModule: none`).
- RAG retrieval layer where Weaviate does the embedding itself via a `text2vec-*` module.
- Recommendation / similarity lookup on existing vectors.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| workload `{release}-weaviate` (stateful, `replicas: 3`) | Weaviate nodes, HTTP `8080` + gRPC; raft cluster |
| volumeset (20 GiB/replica, autoscaling to 200) | HNSW index + object store, one per replica; daily snapshots kept 7 d + a final snapshot on delete from 1.2.0 (no `snapshots` block through 1.1.1) |
| secret `{release}-weaviate-credentials` (dictionary) | Holds `api-user` only — NOT the key |
| secret `{release}-weaviate-start-script` | Boot script |
| workload `{release}-weaviate-backup` (cron, optional) | Scheduled backup to S3 or GCS |
| identity + policy | `reveal` on exactly: the two chart secrets, the user's API-key secret, and any provider secrets actually named |

- **No public endpoint, unconditionally.** `inboundAllowCIDR` is hardcoded empty — not gated on a knob — because Weaviate holds the user's embeddings and its only auth is a single bearer key. Reachability is `internalAccess.type` only (default `same-gvc`).

## Key knobs (shipped 1.4.0 defaults; unchanged from 1.3.0 apart from `image`)
`replicas` (3) | `image` (`semitechnologies/weaviate:1.38.25`) | `apiKeySecretName` (`my-weaviate-api-key`, **must exist before install**) | `apiUser` (`admin@example.com`) | `queryDefaultsLimit` (25) | `defaultVectorizerModule` (`none`) | `modules.enabled` (`[]`) | `modules.{openai,anthropic,cohere,huggingface}.apiKeySecretName` (`""` = off) | `cpu`/`memory` (2 / 4Gi) | `volumes.data.initialCapacity` (20) | `volumes.data.snapshots.schedule` (`"0 3 * * *"`, `""` = off; more often than hourly fails at render, mirrored in the wizard) / `.retentionDuration` (7d) | `multiZone.enabled` (false) | `internalAccess.type` (`same-gvc`) | `backup.enabled` (false)

## What 1.4.0 changed
- Image 1.38.25 → 1.39.18 (work item 6103; scanner: 1 critical + 3 high in 1.38.25, "fixed in 1.41.0"). 1.38 got no further patches after 1.38.25 and lacks the Go 1.26 / x/net / x/crypto / grpc, zlib (CVE-2026-85091), go-jose and eMudhra fixes; 1.39 received all of them as backports (1.39.11-1.39.18). 1.39, not 1.41: Weaviate's migration guide says upgrade one minor at a time, and 1.40 deprecates and ignores `DEFAULT_VECTORIZER_MODULE`, which this chart renders from `defaultVectorizerModule` (a 1.40+ version needs that knob reworked and a two-hop upgrade: a maintainer decision, not a security bump). 1.39 is inside Weaviate's "latest three minors" support window.
- 1.39 behaviour changes in the README "Upgrading from 1.3.0": auto-schema (1.39.1) creates a named vector `default` with vectorizer none and does not apply `DEFAULT_VECTORIZER_MODULE`; provider keys from env go only to the provider's default URL (1.39.18, `MODULES_ALLOWED_BASE_URLS`, which the chart does not expose). 1.39.0 dropped restores of pre-1.23 backup formats (irrelevant: every version of this chart ran 1.38).
- No values key changed; the render differs only in the image and chart-version tags. E2E: baseline `1.4.0` (upgrade from 1.3.0), new check `runs-weaviate-1-39-18`; `runs-weaviate-1-38-25` now ends at 1.3.0.

## What 1.3.0 changed
- Image 1.38.0 → 1.38.25 (work item 5872), the newest 1.38 patch on 2026-12-14. Every 1.38.x release lists "Breaking Changes: none"; the patches carry Go-dependency CVE fixes, SSRF validation of module base-URL headers, and Raft/reindex/backup fixes. Stayed on 1.38: 1.39-1.41 are new minors with their own migration notes, not needed for the listing. No chart change beyond the image. New E2E check `runs-weaviate-1-38-25` (every node reports 1.38.25 in `/v1/nodes`). Live round 2026-12-14 in `test-gvc` (3 nodes, 1 CPU / 2Gi): 1.2.0 installed and written to, `helm upgrade` to 1.3.0 rolled the nodes one at a time (2 → 1 → 0) over ~9.5 min, the cluster stayed at ≥2 of 3 HEALTHY throughout and ended 3/3 on 1.38.25 with the 1.2.0 object readable and the wrong key still refused; drift-diff clean ✓; both no-op upgrades all `Unchanged`. Local E2E 22/22.
- Wizard lint shows 4 `PREREQUISITES_SPLIT` warnings (also on 1.2.0): the optional provider-key refs use `mustExist: error` with no `when`, which the newer lint counts as always-required. Not changed in an image bump.

## What 1.2.0 changed
- The volume set gets a whole `snapshots` block for the first time (work item 5219): `createFinalSnapshot: true`, `volumes.data.snapshots.schedule` (daily 03:00 UTC) and `retentionDuration` (7d). Through 1.1.1 no snapshot was ever taken, not even on uninstall. The workload spec is unchanged.
- E2E tests onboarded (`cluster-formed`, `write-read`, `rejects-wrong-api-key`, `data-survives-upgrade`; 3 nodes at 1 CPU / 2Gi; upgrade from 1.1.1). The checks run on replica 0, so the rolling-restart rejoin defect below would show as a failure there if an upgrade restarts the nodes.

## Troubleshooting / considerations
- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **Security history — 1.0.1 and earlier are dangerous.** They shipped `apiKey: 21203583df…` as a values default: one live 64-hex credential, published in our public repo, shared by every install that did not override it. It is the *only* auth Weaviate has, so it grants read and write on every collection. Tier 2 of the 2026-08-14 catalog secrets audit. Anyone on ≤1.0.1 should treat their key as compromised and rotate it, not merely upgrade.
- **The API key is a REQUIRED prerequisite secret with a placeholder default**, so a bare render passes but installing without creating the secret **wedges** the deployment waiting on a nonexistent secret — and it looks broken rather than misconfigured. This has embarrassed us in a live demo before. Recovery: once the secret exists the deployment heals on its own in roughly 5-10 minutes (measured catalog-wide, CLAUDE.md), or at once with `cpln workload force-redeployment`; the reason while wedged is under `get-deployments` → `status.versions[].message`.
- **Provider keys were also values, and are now OPTIONAL prerequisite secrets.** Empty means genuinely off — no env var, no `reveal` grant, no dangling policy target (verified on a bare render). Anyone enabling a vectorizer module on ≤1.0.1 put their own OpenAI/Anthropic **billing** key into the Helm release in plaintext.
- **Naming a provider secret is what makes the module live (and billable).** Weaviate loads the API-based modules regardless of `modules.enabled`; the key is the only gate. Supply a key only for a provider you intend to use.
- **`apiUser` is deliberately not a secret.** It is the admin-list identity, not a credential; it lands in a chart dictionary secret purely so the workload can reference it as an env var.
- **Memory is the sizing constraint, not CPU.** HNSW indexes are RAM-resident; the values comment carries the rule of thumb (`vectors × dimensions × 4 bytes × 1.5`). Under-provisioning shows up as OOM, not as slow queries.
- **Resource block is limit-only, so bare `cpu`/`memory` is correct** per the 2026-08-05 naming ruling — do not "fix" these to `maxCpu`/`maxMemory`.
- **`aws::ReadOnlyAccess` is on the identity.** A broad managed policy CLAUDE.md forbids, but it is a catalog-wide pattern across 22 templates and is pending a maintainer ruling — deliberately left alone in 1.1.0.

## Status — deploy-tested 2026-08-18: 8 PASS, 2 FAIL

The **security change is fully proven**: the key is enforced (401 unauthenticated, 401 wrong key, 200 correct, a real object written and returned by a `nearVector` search), absent from computed values, manifest, stored specs, secret reveals and 288 KB of logs, with no dangling policy targets and no egress opened when providers are unused.

Two **pre-existing** defects were found — neither introduced by 1.1.0, both now confirmed rather than suspected:

- **A ROLLING RESTART PERMANENTLY SPLITS A REPLICA OUT OF THE CLUSTER.** One `force-redeployment` left `test-wv-weaviate-0` a leaderless `Candidate` (`leaderId=''`, `lastContact=never`, `commitIndex=0` against `lastLogIndex=8` — raft log on disk, nothing applied). Replicas 1 and 2 elected a leader without it and it **never rejoined**: still broken 31 minutes later, with a 60-sample probe measuring `200: 42 (70%) / 404: 18 (30%)` — exactly one node in three. **Control Plane reports all three replicas `ready`, so the broken node stays in service-DNS rotation.** Cause: the start script sets `CLUSTER_JOIN` (gossip) but never `RAFT_JOIN`/`RAFT_BOOTSTRAP_EXPECT`, and treats replica-0 as bootstrap on *every* boot. Note the restart of replicas 1 and 2 was seamless (270/270 OK) — the rollout pacing is fine; **rejoin** is what is broken. So the shipped `replicas: 3` default is not safe across an upgrade, and `helm upgrade` is how every user will hit it.
- **`modules.enabled` does not gate anything.** With `modules.enabled: []`, `text2vec-openai` still loads and a vector-less insert generated a real embedding through a stub. The risk is the inverse of what the values comment claims: supplying a provider key "just to configure it" yields a **live, billable** integration. An `ENABLE_MODULES` allow-list was proposed and then **disproven** — with it genuinely in force, `/v1/meta` still reports all 41 modules.

Also unverified: **backup was NOT tested** (needs an S3 bucket and IAM policy outside the test blast radius) — renders and validation negatives pass, and the cron job's URL derivation was live-checked, but `status.aws.usable` is exactly the surface CLAUDE.md warns can report false success. And with `internalAccess.type: workload-list` the backup cron is not on the allow-list, so its calls would be denied.
- **`aws::ReadOnlyAccess` was removed from the backup identity in 1.1.1.** It granted read access to every bucket in the AWS account and contains no write actions, so it was never carrying the backup — what it did carry was account-wide read. The identity is now `cpln-connector` plus the user's bucket-scoped policy only. The documented IAM policy was widened to ten actions at the same time, because `ReadOnlyAccess` had been silently supplying any read action a user's policy omitted; **an upgrading user must update their IAM policy first**.
- **1.2.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.
- **1.2.0: replica 0 rejoins after a restart.** 1.1.1 and earlier set `CLUSTER_JOIN` only on replicas 1+, so replica 0 bootstrapped alone whenever it restarted after the others: a rolling upgrade left a permanent split (reproduced 2026-11-30: 0 alone, 1+2 together, still split after 15 min; caught by the new E2E upgrade row). 1.2.0 gives every replica `CLUSTER_JOIN` = all peers, `RAFT_JOIN` = every node, `RAFT_BOOTSTRAP_EXPECT` = replicas (upstream chart shape).
