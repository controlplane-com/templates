# LibreChat — Maintainer Briefing

Chart 2.0.0 (2026-11-23): document search's bundled pgvector moves to PostgreSQL 19 (pgvector 2.0.1); MAJOR because a 1.x release with `rag.enabled` is refused by pgvector's boot guard until pinned back to 18.

## What it is
- LibreChat 0.8.9 (from 2.3.0): an open-source ChatGPT-style chat UI over many AI providers at once (OpenAI, Anthropic, Google, and any OpenAI-compatible server such as ollama, vllm, litellm). MIT (permissive: free to use, modify and host).
- Official image `ghcr.io/librechat-ai/librechat:v0.8.9` (USER `node`, uid 1000); rag-api `ghcr.io/librechat-ai/librechat-rag-api-dev-lite:v0.9.0`.

## Common use cases
- One chat UI for a team over hosted and self-hosted models.
- Agents, presets and shared prompts with per-user accounts; users can bring their own API keys.
- Search across past conversations; optional chat over uploaded files (RAG — retrieval-augmented generation: the model answers from your documents).

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-librechat` (standard, :3080, 1-4 replicas, default 1) | UI + API, public by default |
| `{release}-librechat-files` (shared volume set, 10 GiB) | uploads, images, avatars at `/app/storage`, seen by every replica; no snapshots |
| `{release}-mongo` (`mongodb` 1.4.2, always) | chats, users, presets, settings |
| `{release}-meilisearch` (`meilisearch` 1.0.0, default on) | conversation search index |
| `{release}-librechat-rag` + `{release}-pgvector` (`pgvector` 2.0.1 on PostgreSQL 19, opt-in `rag.enabled`) | file search: embeddings + vector store; rag-api internal only |
| `{release}-redis` (`redis` 4.0.0 since 2.2.0, `mode: dev`, opt-in) | shared cache, sessions, resumable streams; required for 2+ replicas |
| identities + policies | `reveal` on exactly the named secrets; the chart creates no secrets of its own |

- The start script (inline in `args`) writes `/tmp/librechat.yaml` from values (`CONFIG_PATH`), links `/app/uploads` and `/app/client/public/images` into the shared volume, waits up to 180 s for MongoDB, creates the admin with `config/create-user.js` when the user collection is empty, then `npm run backend`.
- Custom endpoints become `endpoints.custom` entries with `apiKey: ${LIBRECHAT_CUSTOM_KEY_i}` (the key comes from a secret env var, never the file). LibreChat 0.8.8's SSRF guard (`endpoints.allowedAddresses`) covers only USER-supplied URLs (per-user base URLs, actions, MCP, OAuth); an admin-set custom endpoint on a private host works regardless (proven live). The chart still adds each private custom endpoint's `host:port`, merged with the user's own list, so user-supplied URLs to the same host:port pass; another port on that host is refused ("targets a restricted address").
- One location only (single-instance datastores; the shared volume is per location). Availability: a rolling restart showed no failed requests even at 1 replica; `replicas: 2-4` + `redis.enabled` adds CRASH tolerance (one of 2 hard-killed: 4/100 requests failed). With Redis, a reloaded browser resumes a streaming answer on another replica; an answer whose replica is killed is lost. The datastores stay single.

## Key knobs
`keys.secretName` · `admin.secretName` · `auth.allowRegistration` (off) · `providers.{openai,anthropic,google}.apiKeySecretName` · `providers.userProvidedKeys` · `customEndpoints` · `config` · `search.enabled` (on) · `rag.enabled` (off) + `rag.embeddings.*` · `replicas` · `redis.enabled` · `publicAccess.enabled` (on) · `customDomain` · `internalAccess`

## Troubleshooting / considerations
- **4 prerequisite secrets on a default install** (keys, admin, MongoDB credentials, Meilisearch key); a missing one wedges silently: `cpln workload get-deployments … -o yaml` → `status.versions[].message`.
- `CREDS_KEY`/`CREDS_IV` encrypt every key users save: never change them; changing `JWT_*` signs everyone out.
- **Admin is created on first boot only** (first user = ADMIN); changing the admin secret later does nothing. Password reset by email is off (no mailer).
- MongoDB and Redis passwords must be URL-safe (hex): they go into connection strings.
- **Uploaded files are not backed up** (shared volumes take no snapshots, ruling Q4); MongoDB backs up with its own `mongodb.backup` block.
- Never put an API key in `config:`: the generated `librechat.yaml` is visible in the workload spec; use `${VAR}`.
- Answers longer than 10 minutes hit the 600 s request cap (`timeoutSeconds`).
- Changing `rag.embeddings.model` after indexing breaks search over already-indexed files.
- **PostgreSQL 19 / upgrading from 1.x:** no HA mode (single pgvector only); a release with `rag.enabled: false` upgrades with nothing to do. With RAG on, the 1.x data directory is PostgreSQL 18 and pgvector's guard holds `{release}-pgvector` not ready (`[pg-guard] REFUSING TO START`, volume untouched) until `pgvector.image=pgvector/pgvector:0.8.7-pg18` is pinned (keep it in values every upgrade). The guard's FIX lines name `pgvector.image` and the wizard field (pgvector 2.0.1 `upgradeHint`, set in values). The wizard carries the installed 18 image (pgvector's own migration) and warns on a major change. Move to 19 = re-index (ruled): upgrade with `rag.enabled=false` (drops the 18 volume and its embeddings; MongoDB untouched), then `rag.enabled=true` on the default 19 image, then users re-upload files. NOTES.txt prints the pin warning on every install/upgrade with RAG on. No identity in this chart ever carried `cpln-connector`.
- rag-api `/health` answers 200 even when its database is down, so its readiness probe cannot detect a lost pgvector.
- **Refused at render:** replicas outside 1-4 or >1 without Redis; `redis.mode` other than `dev`; a plaintext `redis.redis.auth.password`; Redis public access; a custom endpoint named after a built-in one, duplicate names, a non-http(s) `baseURL` or no models; `customDomain` with a path; RAG without an embeddings key or base URL.
- **Wizard:** imports mongodb, meilisearch, pgvector and redis; their credential secrets are redeclared on the parent's steps; root rules keep the subcharts' firewalls open to the LibreChat workloads.
- **Status:** live-tested 2026-11-10 in test-gvc-3 (test-report-librechat.md): admin bootstrap, registration, providers, custom endpoints, RAG, shared-volume uploads, port-forward sign-in, Redis resume, availability, validation and uninstall pass. Open: none (subcharts drift-free: redis 3.9.1, mongodb 1.4.2, pgvector 1.0.2). 2.0.0 is not yet tested live.
- **MCP (maintainer-tested 2026-11-11):** `config.mcpServers` with the Control Plane MCP server (streamable-http, `requiresOAuth: true`) connects per user via OAuth against auth.cpln.io. `toolsets=full` (~95 tools) can exceed the context budget; maintainer ruled: don't restrict the toolset, document raising Max Context Tokens. README section added; docs must carry it.
- **2.1.0 (2026-12-02): mongodb 1.4.2 → 1.5.0, pgvector 2.0.1 → 2.1.0, redis 3.9.1 → 3.9.2.** MongoDB and pgvector volumes now take daily snapshots (work item 5219); the MongoDB and Redis backup identities no longer carry `cpln-connector` (work item 5619). Baseline upgrades from 2.0.0.
- **2.2.0 (2026-12-11, dependency sweep, minor): redis 3.9.2 → 4.0.0.** Redis 4.0.0 refuses public access without a password; LibreChat already refuses Redis public access, so no values file is affected. Render identical to 2.1.0 apart from chart-version labels (also with `redis.enabled`). Baseline upgrades from 2.1.0; it does not enable Redis, so CI does not exercise the bundled Redis.
- **2.3.0 (2027-01-01, security update, work item 6103): LibreChat v0.8.8 → v0.8.9, mongodb 1.5.0 → 1.6.1 (MongoDB 8.2.3 → 8.3.18).** Scanner: 5 high in v0.8.8 (fixed in v0.8.9: Node 24.22.3 and dependency updates), and critical CVE-2026-13072 in MongoDB 8.2.3 (compute mode on a standalone mongod, fixed in 8.2.12 / 8.3.7; compute mode is off in the chart, so not exploitable here, but the scanner flags the version). 8.2 is end of life, so the fix is mongodb 1.6.1 (8.3.18) rather than an 8.2 patch; 8.3 starts on 8.2 data, FCV stays 8.2 until the user raises it (README points at the mongodb README steps), and 2.2.0 still starts on it until then. v0.9.0 (2026-12-29) was 4 days old and a minor with its own config bump; not needed for the fixes. Generated `librechat.yaml` version 1.3.17 → 1.3.19 (the schema v0.8.9 ships; all 1.3.19 additions are optional). Upstream's v0.8.9 upgrade page describes an MCP name-reservation index migration (`npm run migrate:mcp-reservations`) without saying which deployments need it; existing reservations stay valid as global tombstones, so the README does not ask for it. UNVERIFIED on a release that has MCP servers saved. No values key changed. E2E: baseline `2.3.0` (upgrade from 2.2.0, so `data-survives` proves MongoDB 8.2 → 8.3 on existing data), new checks `runs-librechat-0-8-9` and `mongodb-8-3` (binary + server 8.3.18, admin user present). Wizard imports mongodb 1.6.1; 3 PREREQUISITES_SPLIT lint warnings carried from 2.2.0 (optional provider keys).
