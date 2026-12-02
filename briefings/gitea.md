# Gitea — Maintainer Briefing

## What it is
- Lightweight self-hosted Git service (repos, pull requests, issues, built-in package registry) — the "lean self-hosted GitHub." Fills the previously-empty developer-tooling category.
- License: **MIT** (free for any use, including commercial and managed hosting, no obligations).

## Common use cases
- Internal/team Git hosting with a web UI and code review.
- Git-over-HTTPS and Git-over-SSH for clone/push.
- Private container/package registry (works on the same HTTP port, no extra config).
- Self-hosted alternative to GitHub/GitLab for small-to-medium teams.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-gitea` (stateful, 1 replica) | Gitea server: http 3000 (UI + Git-over-HTTPS + registry), tcp 2222 (SSH) |
| volumeset `/var/lib/gitea` (20 GiB) | Repos, LFS, attachments, built-in SSH host keys; daily snapshots kept 7 d from 1.4.0 (none were ever taken through 1.3.0) |
| auth secret (dictionary, **user-created**) | `adminUsername/Password/Email`, `secretKey`, `internalToken`, `jwtSecret` — named by `gitea.auth.secretName`, NOT created by the chart |
| `{release}-gitea-bootstrap` (opaque secret) | Admin-bootstrap wrapper script |
| identity + policy | `reveal` scoped to the bootstrap script and the user's two secrets by name |
| DB credentials secret (dictionary, **user-created** since 1.3.0) | `username`/`password`/`database` — named by `postgres.config.credentialsSecretName`; the postgres subchart and Gitea both read it |
| `{release}-postgres` (postgres subchart, **4.0.2** since 2.0.0) | Backing database, **PostgreSQL 19** for new installs (1.x ran 18), with the subchart's major-version boot guard — reused template, not bundled |

- Shape: single stateful Gitea replica + one Postgres (via the `postgres` dependency). `createsGvc: false`.
- Uses the **rootless** image (`gitea/gitea:1.27.1-rootless`): runs as UID 1000, built-in SSH server on 2222 — deliberately avoids the default image's root + OpenSSH-on-port-22.
- Public HTTPS UI via the auto `*.cpln.app` canonical endpoint. **Git-over-SSH is OFF by default** (`ssh.enabled: false`); when enabled it exposes SSH via `loadBalancer.direct` (externalPort 22 → containerPort 2222, `TCP`/`tcp`) — but see the endpoint trade-off below.

## Key knobs
| Knob | Effect |
|---|---|
| `gitea.auth.secretName` (default `my-gitea-auth`) | REQUIRED prerequisite dictionary secret: admin login + the three signing keys. Must exist BEFORE install |
| `gitea.disableRegistration` | `true` = admin-invite only; `false` = open sign-ups |
| `publicAccess.enabled` | Public HTTPS web UI + Git-over-HTTPS on the canonical endpoint |
| `ssh.enabled` (default **false**) / `ssh.externalPort` / `ssh.domain` | Opt-in public Git-over-SSH (raw-TCP LB) + advertised port/domain — takes over the endpoint (see below) |
| `postgres.config.credentialsSecretName` (default `my-gitea-db-credentials`) | REQUIRED prerequisite dictionary secret (`username`, `password`, `database`), **1.3.0+**. Must exist BEFORE install |
| `postgres.image` (default **`postgres:19`**) | A 1.x release must pin `postgres:18` (its data's major) or the boot guard refuses to start the database, data untouched |
| `postgres.*` (resources, volumeset, backup) | Pass-through to the backing `postgres` template; `postgres.upgradeHint` (yamlOnly) makes the guard name `postgres.image`, the wizard field and the README section |

## What 1.4.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`gitea.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply.
- E2E tests onboarded (`admin-auth`, `repo-push-clone`, `data-survives-upgrade`; upgrade from 1.3.0). The bundled postgres volume set is the subchart's and is unchanged until the next dependency bump.

## Troubleshooting / considerations
- **Since 1.1.0 the admin login and all three signing keys live in a PREREQUISITE dictionary secret** named by `gitea.auth.secretName` — the chart creates no credential secret at all. `gitea.admin.*` and `gitea.security.*` were removed with `fail` guards naming each replacement; there are no compatibility shims.
- **A missing prerequisite secret wedges the deploy SILENTLY.** `cpln logs` returns zero lines (the container never starts). The only diagnostic is `status.versions[].message` from `cpln workload get-deployments {release}-gitea --gvc {gvc} -o yaml` — note **`get-deployments`**, plain `get` has no `versions` key. Self-heals in ~6-8 min once the secret exists, or ~90 s with `force-redeployment`.
- **`jwtSecret` has a HARD FORMAT: base64url of exactly 32 bytes, no `=` padding.** Gitea's `DecodeJwtSecretBase64` errors on anything else, and Gitea then SILENTLY writes a random key into app.ini instead (measured locally 2026-11-30 on 1.27.1: a padded value was replaced, the unpadded one kept). app.ini is not on the volume, so a bad value means a new key, and dead OAuth2 tokens, on every restart. `openssl rand -base64 32 | tr '+/' '-_' | tr -d '='` produces it. `secretKey` and `internalToken` are format-free — `secretKey` is PBKDF2'd, `internalToken` is a plain constant-time string compare — so `openssl rand -hex 32` suits both (confirmed against upstream `modules/generate` and `routers/private/internal.go`, 2026-08-19; the older "run `gitea generate secret`" advice needs the gitea binary and is no longer the documented path).
- **Never rotate `secretKey` or `jwtSecret` after install.** A new `secretKey` makes all encrypted data (2FA secrets, tokens, mirror creds) permanently unreadable; a new `jwtSecret` invalidates issued OAuth2 tokens. For an install still carrying the published 1.0.0 defaults, the safe path is a fresh 1.1.0 install plus repo migration, not a key swap.
- **Editing the auth secret after first boot does NOT change the admin login.** The account is created once by the bootstrap script; the data directory keeps it. Password changes happen in the Gitea UI.
- **Single replica only — brief downtime on restart/upgrade.** HA needs a shared repo filesystem (RWX) across replicas, which cpln volumesets (per-replica) don't provide. Multi-instance is a **spiked follow-up**, not available in v1. Do not raise the workload's `minScale` above 1 — replicas would each get separate repo volumes and split-brain.
- **Public SSH and the public web UI cannot share the one canonical endpoint — SSH is OFF by default.** A workload has a single `*.cpln.app` endpoint, and it is either the L7 HTTPS ingress (web UI + Git-over-HTTPS) OR a raw-TCP LB (SSH on :22), not both. Enabling `ssh.enabled: true` repoints the endpoint to SSH and the public web UI on 443 becomes unreachable (verified in test). Leave SSH off (the default) unless you serve the web UI via a custom domain or only need Git-over-SSH. Git-over-HTTPS works fully regardless, so most users need nothing here.
- **SSH clone endpoint ≠ the web URL** (when SSH is on). The reachable SSH host is the `loadBalancer.direct` address from `cpln workload get {release}-gitea -o yaml` (status), on `ssh.externalPort`. Clone URLs advertise `ssh.domain` (defaults to the web domain) — set it to a custom domain pointing at the direct LB for clean `git@` URLs.
- **`INSTALL_LOCK` is on; there is no web install page.** The admin is created by the bootstrap script via `gitea admin user create`. If the admin login fails, check the workload logs for the bootstrap/migrate step and confirm the DB came up first.
- **Data lives on the volumeset; reinstalling under the same release reuses it.** To reset Gitea (e.g. after changing admin creds — the data dir keeps the original), `helm uninstall` (deletes the volumeset) then reinstall, or use a fresh release name.
- **Registry/packages and LFS work out of the box** (LFS stored on the local volume). External object storage for LFS is a follow-up.
- **Public access is ON by default and that is deliberate** (reviewed 2026-08-19): Git-over-HTTPS clone/push from laptops and CI is the service's purpose, self-registration is closed by default, and after 1.1.0 there is no published default credential to protect against. `publicAccess.enabled: false` works — reach the UI with `cpln port-forward {release}-gitea 3000:3000 --gvc {gvc}`.
- **`appVersion` is `1.27.1-rootless`** (corrected in 1.1.0) — it must match the actual image tag, and the rootless variant is what ships.
- **1.3.0: the DB credentials became a prerequisite secret (maintainer ruling 2026-10-14).** Rule: when a dependency requires a pre-existing credential secret, the parent requires it too, rather than rebuilding it from plaintext values. 1.2.0 had kept `postgres.credentials.*` as values under the bundled-plumbing exception and rendered the secret itself (`secret-db.yaml`, now deleted); that put the DB password in the Helm release. `postgres.credentials` now fails at render (`gitea.validateRemovedKeys`, mirrored in the wizard). `GITEA__database__NAME` reads `.database` from the secret rather than a value.
- **Upgrading 1.2.0 → 1.3.0 deletes the chart-created DB secret**, because the new chart no longer renders it. The user must create a secret under a NEW name holding the CURRENT credentials (the data dir keeps the password it was initialized with) and point `postgres.config.credentialsSecretName` at it. The wizard enforces the new name with an `oldSelf` rule. No known installs of 1.2.0 at the time of the change. Measured live 2026-10-14 (1.2.0 → 1.3.0, 3-location GVC): the old secret was deleted in the cleanup phase, data survived, and the new reveal grant stalled v3 in one location per workload for ~10 min (the authorization edge-cache trap) before clearing on its own. Two no-op upgrades after it: workloads, policies and identities `Unchanged` both times; the two volumesets `Updated` once (the known first-upgrade re-apply), then `Unchanged`.
- **A stale 1.1.x values file (`postgres.config.username` etc.) fails with the SUBCHART's message** — its advice ("create a dictionary secret") is now correct for gitea too, apart from its "if bundled, do not create a secret" sentence, which goes stale as parents convert.
- **2.0.0 (work item 5605): PostgreSQL 19.** postgres subchart 3.4.1 → 4.0.2; `postgres.image: postgres:19`; the subchart's default backup image (`postgres-backup:19.1.0`) applies, Gitea sets none. Every 1.x version ran `postgres:18`. A plain upgrade of a 1.x release is REFUSED by the boot guard (data untouched); pinning `postgres.image: postgres:18` makes it a normal upgrade, and the wizard's carry migration keeps the installed image. NOTES.txt prints the pin. No HA database option (Gitea never had one; adding `postgresHA` is a separate decision). No `cpln-connector` to remove (gitea's identity never carried one).
- **Gitea on PostgreSQL 19:** upstream documents "PostgreSQL >= 12" with no upper bound and does not list 19. Probed locally 2026-11-30: gitea 1.27.1-rootless with the chart's bootstrap against `postgres:19` migrated, created the admin, API login, repo create, Git-over-HTTP push/clone and issue write/read all clean; the startup "[W] Table … db default is false, struct default is FALSE" lines are identical on 18 (10 on each). Ships 19 with no upstream-support claim.
- **Moving a 1.x release to 19 is side by side** (README "Upgrading from 1.x"): new release with the SAME auth and DB secrets, the volume `/var/lib/gitea` copied in checksummed 8 MB pieces while the old Gitea still runs (excluding `lost+found`, root-only, plus `indexers` and `queues`), the new release's `indexers` deleted so the issue index rebuilds from the copied DB, both Gitea workloads stopped, `pg_dump --clean --if-exists | psql` inside the new postgres container, then start. The volume carries repos, LFS, packages, attachments, `jwt/private.pem` and (with SSH) the host keys in `data/ssh`. Busybox tar in the image extracts over the root-owned volume root without complaint (GNU tar's `--no-overwrite-dir` is neither needed nor available). `cpln cp --no-preserve` so the git user (UID 1000) can delete the uploaded pieces in the sticky `/tmp`. Proven locally in Docker end to end (18 → 19, repo clone and issue search after); not yet on the platform.
- **E2E onboarded in 2.0.0** (`gitea/tests/`): admin login + wrong-password control, a repo pushed and cloned back per version (DB + volume), fresh-is-19, guard-passes, guard-holds (refused upgrade from 1.3.0, then pinned to 18), repos-in-database. CI's generated jwtSecret has an `=` pad, so Gitea replaces it (no check uses OAuth2).
