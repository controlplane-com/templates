# Docmost — Maintainer Briefing

## What it is
- Open-source knowledge base / wiki (Confluence/Notion alternative) with real-time collaborative editing, spaces, and permissions.
- License: AGPL-3.0 core (strong open source: anyone offering a modified version as a service must share their changes) — fine per catalog precedent (metabase, mimir); enterprise features (SSO, AI) are separately licensed and not shipped.

## Common use cases
- Internal team documentation / engineering wiki replacing Confluence.
- Product specs and meeting notes with live multi-user editing.
- Customer-facing docs via public page-sharing links.
- Self-hosted Notion replacement where data ownership matters.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-docmost` (stateful, :3000) | UI + API + realtime collab in one image; `docmost.replicas` knob; `filesystemGroupId: 1000` |
| `{release}-docmost-redis` | bundled single-node Redis (AOF, `noeviction`) — job queues + cross-replica realtime coordination |
| `{release}-postgres` (postgres subchart **4.1.0** since 2.0.0 — PostgreSQL 19 with a major-version boot guard; 3.4.1 in 1.1.0-1.2.0; creates no secret of its own, + volumeset) | all documents, users, spaces (one database; extensions `pg_trgm`, `unaccent`) |
| Volumesets ×2 | local attachments (`/app/data/storage`, only mounted when `storage.type: local`) + Redis AOF (`/data`) |
| Redis password secret (dictionary, **USER-created prerequisite**, 1.2.0+) | key `password`, named by `redis.credentialsSecretName`; Redis gets it as `--requirepass $(REDIS_PASSWORD)`, Docmost assembles `REDIS_URL` from `$(REDIS_PASSWORD)`. Up to 1.1.0 it was `redis.auth.password` in the chart-created `{release}-docmost-creds` (key `redisPassword`), which 1.2.0 no longer renders |
| DB credentials secret (dictionary, **USER-created prerequisite**, 1.2.0+) | `username`/`password`/`database`, named by `postgres.config.credentialsSecretName`; the postgres subchart initializes from it and the app reads it directly (`POSTGRES_USER`/`POSTGRES_PASSWORD`/`POSTGRES_DB` env, `DATABASE_URL` assembled from `$(VAR)` placeholders). 1.1.0 created it from `postgres.credentials.*` |
| identity + policy | `reveal` on exactly the mounted secrets (the user's APP_SECRET, DB credentials and Redis password secrets, + S3/SMTP secrets when set); AWS cloud-account link in keyless S3 mode, with only the user's bucket policy (`cpln-connector` dropped in 2.0.0). The postgres subchart's own identity/policy also cover the DB secret |

- The attachment volumeset resource is rendered in both storage modes (mode-switch-safe) but only mounted in `local`.

## Key knobs
| Knob | Default | Note |
|---|---|---|
| `docmost.image` | `docmost/docmost:0.95.0` | pin a released tag, never `latest` |
| `docmost.replicas` | `1` | `>1` REQUIRES `storage.type: s3` (render-validated) |
| `docmost.appUrl` | `""` | empty = derive from the canonical endpoint; set WITH `https://` for a custom domain |
| `docmost.resources.*` | 250m/1000m · 512Mi/2Gi | headroom for boot migrations and large imports |
| `secrets.name` | `my-docmost-app-secret` | REQUIRED prerequisite opaque secret (APP_SECRET) |
| `storage.type` | `local` | `local` \| `s3`; `storage.local.volumeset.capacity: 10` GiB |
| `storage.s3.{bucket,region,endpoint,forcePathStyle,cloudAccountName,policyName}` | `my-docmost-bucket` / `us-east-1` / `""` / `false` / placeholders | AWS = keyless via cloud account + scoped IAM policy |
| `storage.s3.auth.secretName` | `""` | static-key dictionary secret — **S3-compatible endpoints only** |
| `storage.fileUploadSizeLimit` | `50mb` | see truncation note below |
| `smtp.enabled` (+ `host/port/secure/fromAddress/fromName/auth.secretName`) | `false` | off = invites cannot be delivered |
| `publicAccess.enabled` / `internalAccess.type` | `true` / `same-gvc` | `none`, `workload-list`, public-off all verified live |
| `postgres.config.credentialsSecretName` | `my-docmost-db-credentials` | **1.2.0** — REQUIRED prerequisite dictionary secret (`username`, `password`, `database`); must exist before install. `postgres.credentials` is render-refused |
| `redis.credentialsSecretName` | `my-docmost-redis` | **1.2.0** — REQUIRED prerequisite dictionary secret (`password`, URL-safe); `redis.auth.password` is render-refused (`docmost.validateRedisSecret`) |
| `postgres.image` / `redis.image` | `postgres:19` / `redis:8` | **2.0.0:** a 1.x release must keep `postgres:18` (boot guard); `postgres.upgradeHint` names this chart's pin, wizard field (Upgrade > Database server > Postgres image) and README section in the guard's log |

Prerequisite secrets (create BEFORE install; both commands executed verbatim):
`printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-docmost-app-secret --encoding plain -f -`
`cpln secret create-dictionary --name my-docmost-db-credentials --entry username=docmost --entry password="$(openssl rand -hex 24)" --entry database=docmost`
`cpln secret create-dictionary --name my-docmost-redis --entry password="$(openssl rand -hex 24)"`
(SMTP / static-S3 secrets use `cpln secret create-dictionary --name X --entry K=V`.)

## Availability posture
- **Multi-replica is supported in the free edition** — replicas coordinate through Redis (socket.io Redis adapter + Yjs redis-sync), websocket-only so no sticky sessions needed. `replicas > 1` requires S3 attachment storage; default is the proven single-replica shape.
- Measured at 2 replicas: cross-replica Yjs collab sync 6/6 runs (marker propagated between clients landing on different replicas and persisted to Postgres), rolling restart **211/211 HTTP 200**, hard replica kill **283/284** (one 503 in the kill second, automatic recovery).

## Troubleshooting / considerations
- **`filesystemGroupId: 1000` is required and is why local attachments work.** The image runs as non-root `node` (uid/gid 1000) while cpln volumesets mount root-owned; without it every upload fails with HTTP 400 `Error processing file upload` (the round-1 shipping blocker). Never remove it from `workload-docmost.yaml`.
- **AWS S3 is keyless-only.** Static keys are render-rejected unless `storage.s3.endpoint` is set: "static keys … are only for S3-compatible servers". MinIO / other S3-compatibles need `auth.secretName` + `endpoint` + `forcePathStyle: true` (proven live against the in-catalog MinIO template).
- **`aws::ReadOnlyAccess` was removed after a live spike** — keyless S3 worked with only `cpln-connector` + the bucket-scoped policy (same shape as mimir); 2.0.0 drops `cpln-connector` too (ruling 11-20), leaving only the bucket policy. Do not re-add either.
- **Switching keyless → static leaves a stale `aws:` block on the LIVE identity** (helm apply deep-merges and does not remove absent keys). Harmless (explicit keys win) and fresh installs render correctly; uninstall/reinstall clears it.
- **Deployment wedged at start** → the APP_SECRET prerequisite secret does not exist. Verbatim symptom: `The secret … no longer exists. Workload updates are paused…` (install itself reports success).
- **Never rotate APP_SECRET** casually: rotation logs out every user and kills outstanding invite/share links (documents are safe — they live in Postgres). Sessions survive a restart under the same secret.
- **With SMTP off, member invites CANNOT be delivered.** There is no log fallback — the upstream `LogDriver` no-ops under `NODE_ENV=production`, which the shipped image always sets, and v0.95.0 has no copy-invite-link API. (An earlier "invite links appear in the logs" claim was disproven in testing.) The invite token is only retrievable from the `workspace_invitations` table. Enable SMTP for any multi-user workspace.
- **`fileUploadSizeLimit` TRUNCATES rather than rejecting** — a 60 MiB upload at the `50mb` default is stored as exactly 50 MiB with a 200 response (upstream fastify-multipart behavior; no template fix possible). Raise the limit for large attachments.
- **`replicas > 1` with local storage is blocked by validation** on purpose: each replica has its own volume, so attachments would 404 depending on which replica serves. Move to S3 first.
- **Redis is required, not a cache nicety** — readiness (`/api/health`) pings Postgres AND Redis, so a Redis restart makes the app briefly unready (drops from the LB) and then recovers; liveness is process-only, so the app container does **not** restart (measured: 0 app restarts during a Redis redeploy). Docmost has no Sentinel support, hence the bundled single-node Redis rather than the HA redis template.
- **First boot runs DB migrations** (kysely) but is fast in practice — full stack ready in ~60–85 s (pg ~40 s, redis ~40 s, docmost ~60–83 s). One benign `read ECONNRESET` + retry while Postgres is still booting is expected.
- **First user to open the UI creates the admin account + workspace** (`POST /api/auth/setup`) — tell users to do this right after install; the endpoint is public by default.
- **1.2.0 (work item 5284): the DB credentials became a user-created prerequisite secret.** Maintainer ruling 2026-10-14: when a dependency takes only a credentials-secret NAME, the parent requires the user to create that same secret — no plaintext `postgres.credentials.*` that the parent turns into a secret. This reverses 1.1.0, which absorbed postgres 3.4.0's break by rendering the secret itself (`secret-db.yaml`, now deleted) and kept a duplicate copy in `{release}-docmost-creds` ; the Redis password followed on 2026-10-16 (maintainer: each datastore gets its own dictionary secret), so `{release}-docmost-creds` is no longer rendered at all.
- **Upgrading 1.1.0 → 1.2.0 deletes the chart-created DB secret.** The user must create a NEW-name secret holding the CURRENT values (`cpln secret reveal <old-name>`), point `credentialsSecretName` at it and drop `postgres.credentials`. Reusing the old name fails: Helm deletes the secret it owned. The wizard enforces the new name (rule keyed on `context.fromVersion < 1.2.0`). The upgrade also restarts the bundled postgres (its env now points at the new secret), and a workload's new version can wait ~10 min on `is not allowed to reveal the secret` while the new grant propagates (old version keeps serving).
- **`DATABASE_URL` embeds the three secret values unencoded** (`postgresql://$(POSTGRES_USER):$(POSTGRES_PASSWORD)@…/$(POSTGRES_DB)`), so they must be URL-safe — README says letters, digits, `-`, `_`. No render-time check is possible any more (the values never reach Helm). `$(VAR)` expansion of `cpln://` env vars is proven on plane/langfuse/fusionauth; on docmost 1.2.0 it was **[UNPROVEN] until the 1.2.0 test round**.
- **Password rotation** = `ALTER ROLE` → `cpln secret edit` → right away force-redeploy `{release}-docmost` (not postgres). (Single-instance; measured on umami 2026-10-16: skipping the postgres redeploy cut the outage from ~135 s to a few seconds. Postgres reads the secret only at first init; open app connections survive `ALTER ROLE`, only new ones fail.) A secret edit alone redeploys nothing.
- **Redis password (1.2.0):** upgrading from 1.1.0 deletes `{release}-docmost-creds`, so the user creates a NEW-name secret holding the current `redisPassword` (wizard rule refuses the old name). Redis keeps no password on disk, so rotation = `cpln secret edit` → force-redeploy `{release}-docmost-redis` then `{release}-docmost` (short interruption in between). The upgrade itself restarts Redis and Docmost onto the new secret and adds a new reveal grant, so the ~10 min reveal-propagation wait can apply. **[UNPROVEN] until the test round:** upgrade 1.1.0 → 1.2.0 carrying the password over keeps queues/sessions working, and the rotation order.
- **A stale values file: 1.0.0 keys (`postgres.config.username/…`) fail with the SUBCHART's message** (Helm renders `charts/…` first); **1.1.0's `postgres.credentials` fails with docmost's own `docmost.validateDatabaseSecret` message** (the subchart does not check that key), naming the replacement and the README upgrade section. An empty `credentialsSecretName` is refused by the subchart.
- Transient 503s on the public endpoint are expected when flipping `publicAccess` (LB config change), not during normal rolling upgrades.

## 2.0.0 — PostgreSQL 19 (work item 5605)
- **`postgres` 4.1.0 with `postgres.image: postgres:19`** (the subchart snapshots the database volume daily at 03:00 UTC, kept 7 d (`postgres.volumeset.snapshots.schedule`, `""` = off; work item 5219 — postgres ≤ 4.0.2 never scheduled one)); backups use the subchart's default `postgres-backup:19.1.0` (also backs up a server pinned to 18). No HA path (Docmost never had one; single-instance default per the 08-06 ruling — a wiki is not a cascade-downtime service).
- **Upstream support:** Docmost's compose ships `postgres:18`; 19 is not listed. Probed locally (Docker) on `postgres:19` with `docmost/docmost:0.95.0`: all boot migrations, workspace setup, sign-in (wrong password 401), page create/read, full-text search, attachment upload — clean, no warnings. Ships 19 with no upstream-support claim (temporal precedent).
- **A plain upgrade of a 1.x release is REFUSED** by the boot guard (data PG 18, volume untouched, log names `--set postgres.image=postgres:18`). Fix = pin 18 and keep it in values; the wizard keeps the installed image by migration (`>=1.0.0 <2.0.0`, falling back to `postgres:18`, every 1.x default). NOTES.txt prints the pin on every install/upgrade.
- **Move to 19 = side by side** (README "Upgrading from 1.x"): new release with the same `secrets.name` (APP_SECRET signs sessions and share/invite links), DB secret and `storage` settings; local attachments copied in checksummed 8 MB pieces from `/app/data/storage`, excluding the root-owned `lost+found`, unpacked with `--strip-components=1` (GNU tar 1.34 in this image still tries to chmod the volume's root-owned root dir with `--no-overwrite-dir` and exits 2 — measured in Docker; stripping the `./` member avoids it); stop both apps; `pg_dump --clean --if-exists | psql` inside the new postgres container (recreates `pg_trgm`/`unaccent`); `FLUSHALL` the new Redis; start. The DB step and the pack/unpack were run against Docker equivalents (PG 18 → 19: old account signs in, old page found, probe workspace gone); not yet on the platform.
- **Attachment volume snapshots (5219):** `storage.local.volumeset.snapshots.schedule` (default `0 3 * * *`, `""` = off) + `retentionDuration` 7d on `{release}-docmost-storage` (ext4), which rendered no `snapshots` block before; guard `docmost.validateSnapshots` (at most hourly) mirrored by a wizard rule in the Attachments step. The Redis AOF volume gets none (ruling: cache/queue volumes stay unsnapshotted).
- **Wizard:** postgres 4.1.0 import excludes `image`/`resources` (parent "Database server" step with the cross-major warning) and `config.credentialsSecretName` (now on the Docmost step with the app and Redis secrets, so all prerequisite secrets sit together); lint 0/0/83.
- **E2E onboarded in 2.0.0** (`docmost/tests/`): app checks in the Docmost container on 127.0.0.1 (health db+redis up, setup/sign-in/page write+read, wrong password 401, attachment on the volume), Redis NOAUTH without the password, data survives upgrade, plus `since: 2.0.0` fresh-is-19, guard-passes, pages-in-19, and the refused-then-pinned upgrade from a 1.2.0 baseline (guard-holds / pinned-stays-18). Docmost throttles auth to 10 calls/min per address (Redis-backed), so the auth checks retry 30 s apart.
