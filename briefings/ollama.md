# Ollama — maintainer briefing

**What it is.** The Ollama model server with Open WebUI as a sidecar — a self-hosted chat UI over local
open-weight models, with GPU support where the location offers it.

**Common use cases.** Private inference on the user's own infrastructure, teams that cannot send prompts to a
hosted provider, and low-latency serving by deploying the same template to several regions.

## Architecture

| Resource | Notes |
|---|---|
| workload (stateful) | two containers — Open WebUI on `8080` (exposed) and Ollama on `11434` (internal) |
| volumeset | pulled models; these are large |
| secret | startup script: pulls `defaultModel` in the background if it is not on the volume, then `exec ollama serve` (2.1.0) |
| identity + policy | `reveal` on the startup secret and the two prerequisite secrets (2.0.0) |

Does not create a GVC.

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `admin.secretName` | `my-ollama-admin` | REQUIRED prerequisite dictionary (`email`, `password`): Open WebUI admin, seeded at first boot (2.0.0) |
| `auth.secretKeyName` | `my-ollama-secret-key` | REQUIRED prerequisite opaque secret: `WEBUI_SECRET_KEY` (2.0.0) |
| `defaultModel` | `llama3` | the model Open WebUI preselects; downloaded at startup when missing (2.1.0); `""` = none |
| UI image | `ghcr.io/open-webui/open-webui:v0.14.3` | pinned in 1.1.2 (`v0.11.0`), bumped in 1.2.0 (`v0.12.4`) and 2.2.0; was the moving `main` branch build. `ollama.validateImage` refuses official tags below `v0.14.3` |
| API image | `ollama/ollama:0.32.15` | pinned in 1.1.2; was **untagged**, so it resolved to `latest` |
| `volumeset` | — | size it for the models you intend to run |
| `firewall` / `internal_access` | — | the UI is the exposed surface |

## Troubleshooting traps

- **Open WebUI's admin comes from `admin.secretName` (2.0.0, ticket 5618).** Before 2.0.0 Open WebUI started with
  no account on a public endpoint, so the first visitor to sign up became its administrator. Now
  `WEBUI_ADMIN_EMAIL`/`WEBUI_ADMIN_PASSWORD` (cpln://secret env on the `ollama-ui` container, which has
  `inheritEnv: false`) seed the admin at startup before serving, and `ENABLE_SIGNUP=false`. Upstream
  `create_admin_user` (`utils/auth.py` at v0.12.4) returns early when `Users.has_users()`, so an upgraded install
  keeps its accounts and ignores the secret; the admin secret is first-boot only. `ENABLE_SIGNUP` is a persistent
  config: a value already stored in the database (the first sign-up stores `false`; an admin may have opened it)
  wins over the env, so the upgrade does not change the sign-up setting.
- **A missing prerequisite secret wedges silently** — empty `cpln logs`, only `secret-does-not-exist` in
  `get-deployments`; self-heals ~10 min after the secret exists. The 1.3.0 → 2.0.0 upgrade adds two reveal
  targets to the policy, so it can stall on the authorization edge cache; remedy: wait ~5 min, then
  `cpln workload force-redeployment`.
- **Before 2.0.0 every container restart signed users out:** with no `WEBUI_SECRET_KEY`, the image's `start.sh`
  generated a key into `/app/backend/.webui_secret_key`, which is not on the volume. 2.0.0 reads it from
  `auth.secretKeyName`, so the upgrade signs everyone out once and sessions then survive restarts.
- **Quotas are the usual first blocker.** CPU and memory beyond org defaults need an increase, and GPU access
  must be enabled explicitly by Control Plane support.
- **`defaultModel` is pulled at startup (2.1.0; never worked through 2.0.0, #5212).** The ollama container now gets `DEFAULT_MODELS`; the script waits for the server, compares `ollama list` against the name (an untagged name means `:latest`) and runs `ollama pull` only when it is missing, so a restart re-pulls nothing and changing the model keeps the old one. Proven live 2026-12-29 (CPU, test-gvc): `smollm:135m` on a fresh volume, `all-minilm` after an upgrade, `is already on the volume` after a forced redeploy. The pull needs egress (default `0.0.0.0/0`); a failure logs `ERROR: could not pull model` and the server keeps running. Users who customized `entrypoint.payload` keep their own script.
- **Never expose `11434`.** The Ollama API has no authentication; the WebUI on `8080` is the intended surface.
  Exposing the API directly hands anyone an unauthenticated model server.
- **Models live on the volumeset, and uninstall deletes it** — every model is re-downloaded on the next
  install. A default-sized volume fills quickly once a second model is pulled.
- **Both images floated until 1.1.2.** `open-webui:main` is a branch build, and the Ollama image carried no
  tag at all. An install from before 1.1.2 is not reproducible. Moving such a release to the pins can DOWNGRADE it: measured 2026-10-26, a default 1.1.1 release ran Open WebUI 0.12.4 from `main`, and the pinned v0.11.0 then failed its DB migrations (`Can't locate revision`). The 1.1.2 wizard therefore carries the running image tags on upgrade, and the README tells users to pin a tag at least as new as the running one.
- **1.2.0 refuses an Open WebUI tag below `v0.12.4`** (`ollama.validateImage`, mirrored by a wizard rule on the
  image field). It matches `ghcr.io/open-webui/open-webui` and the Docker Hub mirror `openwebui/open-webui`
  (with or without `docker.io/`); a minor-only tag (`0.11`) counts as that minor's latest patch; digests, other
  registries and non-version tags (`main`, `latest`) pass. A release still pinning `v0.11.0` in stored values
  fails the upgrade render with a message naming the tag to use.

- **Open WebUI v0.12.4 needs 2Gi, not 1Gi** (measured 2026-10-27). At 1Gi the UI container sat at its limit
  (`memory.events max` > 5000, ~900 MB resident vs ~737 MB on v0.11.0) and 8 of 11 navigation runs hit an
  intermittent 503 (`upstream connect error or disconnect/reset before headers`) on a random API call. 1.2.0 raises
  the default to 2Gi (`tw carry` moves a stored 1Gi). At 2Gi it still happened in 1 of 6 runs, and a fresh 1Gi
  container below its limit saw it too, so memory is not the whole cause — suspected upstream (uvicorn 0.54 /
  `--ws-per-message-deflate`). User impact: a sidebar item fails to load until a reload; no crash.
- **The 1.1.2 → 1.2.0 upgrade signs every user out once** (old session tokens get 401).

## Version history

- **1.1.2** — pinned both images (`open-webui:v0.11.0`, `ollama/ollama:0.32.15`); wizard keeps the moving tags
  of pre-1.1.2 releases, since `main` had already migrated past `v0.11.0`.
- **1.2.0** (2026-10-27, work item 5376) — Open WebUI `v0.11.0` → `v0.12.4` for Critical CVEs (Trivy
  Critical/High: 32/599 → 10/131; fixed pillow, nltk and more; still open upstream: unstructured, chromadb,
  PyJWT, sentence-transformers). Ollama stays `0.32.15` (the v0.12 notes require no newer Ollama). Image
  contract unchanged (root, `bash start.sh`, `8080`, `/health`, data in `/app/backend/data`); the image moves
  to Python 3.12 / Debian 13. Upstream changes a user must act on: the database migrates on first start
  (v0.11.1, v0.12.1 schema changes — no rollback to 1.1.2), tool servers saved in personal Integrations stop
  being used until Direct Integrations is turned on (v0.12.4), pip-installing custom functions need Python
  3.12 builds. `ENABLE_REALTIME_CHAT_SAVE` is now a no-op (the chart does not set it).

- **1.3.0 (2026-11-25, work item 5219):** `volumeset.snapshots.schedule` added, default `"0 3 * * *"` (`""` = off). 1.2.0 and earlier rendered `retentionDuration` with no schedule, so no snapshot was ever taken. The volume holds Open WebUI users/chats as well as models, hence daily. A schedule more frequent than hourly fails at render (`ollama.validateSnapshots`, mirrored in the wizard).
- **2.0.0 (2026-12-03, security ticket 5618):** MAJOR — two new REQUIRED prerequisite secrets: `admin.secretName`
  (dictionary `email`/`password`, seeds the Open WebUI admin) and `auth.secretKeyName` (opaque, `WEBUI_SECRET_KEY`),
  copying open-webui 1.4.0; `ENABLE_SIGNUP=false`, `WEBUI_AUTH=true`; policy reveals both; render-time `fail`
  on either name empty (`ollama.validateAuth`, mirrored in the wizard's new Open WebUI sign-in step). README
  restructured to the seven sections with "Upgrading from 1.3.0". Onboarded to e2e CI (`tests/`, T4 baselines
  for 1.3.0 and 2.0.0, upgrade with `values: new`): sign-up refused (403), seeded admin signs in, and an admin
  created on 1.3.0 survives the upgrade while the secret creates no second account.
- **2.1.0 (2026-12-29, #5212):** `defaultModel` is downloaded at startup (env on the ollama container, `ollama pull` instead of the single-quoted curl body, tag-aware presence check, `exec ollama serve` so the server is the main process). README and wizard notes no longer tell users to pull by hand. E2E: check `default-model-pulled` (baseline `smollm:135m`), upgrades from 2.0.0 and 1.3.0 with the new values.
- **2.2.0 (2027-01-01, work item 6103):** Open WebUI `v0.12.4` → `v0.14.3` for security fixes (17 published
  advisories affect v0.12.4: 15 medium, 2 low; plus undisclosed fixes in v0.14.2/v0.14.3). Ollama stays `0.32.15`.
  `ollama.validateImage` and the wizard rule refuse tags below `v0.14.3` (minor-only `0.13` counts as refused).
  No values change. Image contract unchanged (root, `bash start.sh`, 8080, `/health`, `/app/backend/data`, every
  env var the chart sets). Upstream changes users must act on, in README "Upgrading from 2.1.0": one-way migrations
  (v0.13.5 converts chat history to one row per message at first start; snapshot first), cookie-only browser
  sign-in from v0.14.2 (everyone signs in again; header-less clients still get a bearer token), Direct
  Connections/Integrations removed, External Tool Servers renamed Connectors, `async def` hooks, API keys shown
  once, folder memories shared, RAG top-k 3 → 10. Memory guidance (2Gi) kept. The stale 1.1.2 "turn on Direct
  Integrations" advice is replaced in the 2.2.0 README and wizard. New e2e checks: `/api/version` = 0.14.3, bearer
  sign-in authenticates as admin, browser (Origin) sign-in returns no token and sets an HTTP-only cookie, and a chat
  saved on 2.1.0 reads back after the upgrade; baseline 2.2.0 adds `upgradeFrom: 2.1.0`.
