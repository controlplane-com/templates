# Hindsight — Maintainer Briefing

## What it is
- Hindsight 1.2.1: long-term memory for AI agents. Agents *retain* text, an LLM pulls out facts and entities, and agents *recall* (hybrid search, reranked) or *reflect* (the LLM reasons over a bank) through REST or MCP (Model Context Protocol, the standard way AI tools call external tools).
- Licence: MIT (permissive, free, nothing gated; "Hindsight Cloud" is an optional paid provider we do not use). It answers the mem0 request: mem0 has no server image, and its free edition lost graph memory and MCP.

## Common use cases
- Agents and chatbots that remember users across sessions.
- Claude Code / Claude Desktop memory through the built-in MCP server (`/mcp/{bank}/`).
- One shared memory service for several agents in a GVC, one bank (separate memory store) per agent or user.
- Fully self-hosted memory with Ollama or vLLM, so data never leaves the org.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{rel}-hindsight` (standard, :8888, 1-10 replicas, default 1) | REST + MCP; in-process task worker unless `worker.enabled`; bundled `bge-small-en-v1.5` embeddings and `hs-rerank-1` reranker (full image) |
| `{rel}-hindsight-ui` (standard, :9999, default on) | web UI (upstream calls it "Control Plane"; we never do) behind its own access key; calls the API server-side with the API key |
| `{rel}-hindsight-worker` (stateful, :8889, optional, off) | dedicated task workers, `--worker-id $(hostname)` = `{rel}-hindsight-worker-{i}` (verified live) |
| `pgvector` 2.1.0 (default, PostgreSQL 19) or `postgresHA` 4.0.0 (new clusters PostgreSQL 18; an existing cluster keeps 17) | ALL data; the API runs migrations at boot under an advisory lock. HA is reached only through `{release}-postgres-ha-proxy`: the members and etcd admit only the release's own database workloads, and Patroni REST changes need user `patroni` + the DB password |
| identities + policies | `reveal` on exactly the named secrets; the chart creates none |

- The chart bypasses upstream's `start-all.sh`: an inline `bash -c` start script gates on a real PostgreSQL SSLRequest answer (240 s), then `exec`s `hindsight-api` / `hindsight-worker` as PID 1.
- Auth is upstream's `ApiKeyTenantExtension` with `HINDSIGHT_API_TENANT_API_KEY` from the secret, always on; MCP is forced stateless and uses the same key. `/health`, `/metrics`, `/docs` answer without a key.
- **2.0.0 = PostgreSQL 19 in single-instance mode** (pgvector 2.0.1, backup image `postgres-backup:19.1.0`). pgvector's boot guard refuses a data directory of another major (replica not ready, volume untouched, `[pg-guard] REFUSING TO START`); `pgvector.upgradeHint` makes its FIX lines name this chart's path (`--set pgvector.image=…`), wizard field (Upgrade > Database server > pgvector image) and README section. A 1.x release upgrades only with `pgvector.image: pgvector/pgvector:0.8.7-pg18`; the wizard's pgvector import carries the installed 18 image and warns on a cross-major change. Moving data to 19 = new release + `pg_dump --clean | psql` with the API stopped (README "Upgrading from 1.x"); no in-house upgrade image.
- **HA mode = postgres-highly-available 4.0.0** (`patroni-postgres:0.9`, logical backup `postgres-backup:18.2.0`): new clusters PostgreSQL 18; an upgraded 1.x cluster stays on 17 in place (the start script picks the data directory's major); moving to 18 is pgha's "Upgrading an existing cluster to PostgreSQL 18" copy into a new release. No identity in either mode attaches `cpln-connector` (pgha 3.0.0 dropped it).
- One location; private by default (API and UI); `internalAccess` defaults to `same-gvc`, and with `workload-list` the UI workload is appended automatically.
- Availability: `hindsight.replicas: 2` + `worker.enabled` + `postgresHA.enabled`. The default single replica upgrades with a surge.

## Key knobs
`auth.apiKeySecretName` · `llm.{provider,model,baseUrl,apiKeySecretName}` (default openai / gpt-5-mini) · `embeddings.{provider,model,baseUrl,apiKeySecretName}` (local) · `reranker.provider` (local | rrf) · `hindsight.image` (full vs `-slim`) · `hindsight.replicas` · `hindsight.requestTimeoutSeconds` (300) · `hindsight.dbPoolMaxSize` (20; total ≤ 90) · `hindsight.extraEnv` / `extraSecrets` · `worker.enabled/replicas` · `ui.enabled/accessKeySecretName` · `publicAccess.api/ui` · `internalAccess` · `pgvector` / `postgresHA`

## Troubleshooting / considerations
- **Waiting with no logs** → a prerequisite secret is missing (API key, DB, UI key, LLM key); read `status.versions[].message` from `cpln workload get-deployments`.
- **DB credentials must be letters and digits** (they go into the connection URL unescaped).
- **Image size:** full 1.05 GB compressed (3.8 GB unpacked), slim 0.48 GB; first install measured ~108 s to API ready. Slim needs `embeddings.provider: openai` + `reranker.provider: rrf` (render-time `fail` otherwise). Local models load offline (`HF_HUB_OFFLINE=1`); no Hugging Face download at boot.
- **Embedding model changes break recall** unless re-embedded. Proven live 11-12 (local bge → an OpenAI-compatible stub): `hindsight-admin reembed --all-schemas` with the new `HINDSIGHT_API_EMBEDDINGS_*` env while the release runs the old model (old servers then answer retain with 503; recall keeps working) → `helm upgrade` with the new `embeddings.*` → `reembed --all-schemas --finish`; old memories were found by semantic search afterwards. The wizard blocks the change on upgrade (error rule), so the switch goes through the CLI.
- **Small local models:** set `HINDSIGHT_API_RETAIN_MAX_COMPLETION_TOKENS` (e.g. 16000) via `extraEnv`; Hindsight asks for 65k-token outputs.
- **A bad LLM key does not stop startup** (upstream source: a warning only); retains then fail. Read the API logs.
- **Stuck tasks after a hard kill** (OOM, node loss): `hindsight-admin worker-status`, then `decommission-worker <id>`, via `cpln workload exec`. Workers do not run migrations (`run_migrations=False`); the API does.
- **One API key opens every bank**, and the UI access key gives the same power. Rotation needs `force-redeployment` of API, worker and UI.
- **Providers refused at render:** `llamacpp` (not in the image) and the interactive-OAuth ones (`claude-code`, `chatgpt`, `openai-codex`, `github-copilot`, `cursor`, `nous`, `xai-oauth`).
- **Env names refused at render** (compared upper-cased): everything the chart sets, every `HINDSIGHT_API_TENANT_*` setting and `HINDSIGHT_API_MCP_AUTH_TOKEN` (either could switch off the API-key check), `CPLN_*`, invalid names and duplicates.
- **Keyless self-hosted servers:** Hindsight refuses to start the `openai` embeddings provider, or any LLM provider other than ollama/lmstudio/mock/none, with no key (found live). With no key secret the chart renders the placeholder `unused`, so vLLM / LiteLLM / Ollama-embeddings URLs without auth work.
- **Drift:** default and worker shapes clean (`minReadySeconds: 0` declared on the stateful worker; `workload-list` entries rendered sorted).
- **CI:** 2.0.0 adds `fresh-is-19` (install only), `guard-holds` (`phase: refused`: upgrade from 1.0.0 held on 18 data, then pinned to -pg18, data survives) and an `ha` variant (fresh HA install, `ha-postgres-18` + the API checks writing/reading through HAProxy). Not in CI: a 1.0.0 HA release upgraded in place (17 kept). Upstream's `mock` LLM + bundled models, $0 and no network; checks prove auth, retain/recall isolation, the local reranker, MCP, extraEnv/extraSecrets, the DB pool size, the UI access key and data surviving.
- **Version bumps:** upstream ships every 1-3 weeks. Bump the API and UI image tags + `appVersion` together; migrations run automatically; check release notes for renamed `HINDSIGHT_API_*` vars.
- **Not in 2.0.0:** per-user API keys (StaticKeysTenantExtension is not in the official image), a read replica, S3/GCS file storage, multi-location, GPU embedding.

- **Volume snapshots (2.1.0, work item 5219):** subcharts move pgvector 2.0.1 → 2.1.0, postgres-highly-available 3.0.0 → 3.2.0, which snapshot the database volumes (and, in highly available mode, its etcd volumes) daily at 03:00 UTC with 7d retention (none was ever scheduled before). Turn off with `pgvector.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgresHA.etcd.volumeset.snapshots.schedule: ""`; README Important Notes carries the upgrade note.
- **Dependency sweep (3.0.0, 2026-12-11):** postgres-highly-available 3.2.0 → 4.0.0 (members and etcd closed to everything outside the release's database workloads; Patroni REST changes need a login; `postgresHA.internal_access` now governs only HAProxy); pgvector stays 2.1.0 (latest). MAJOR because the HA lockdown cuts off direct member/etcd clients on upgrade. `postgresHA.adopt` is yamlOnly. CI: `ha-patroni-rest-auth` and `ha-db-internals-closed` on the `ha` variant; upgrade from 2.1.0.
