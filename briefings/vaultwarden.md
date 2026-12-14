# Vaultwarden — Maintainer Briefing

## What it is

- Lightweight self-hosted password-manager server, compatible with all official Bitwarden apps (browser, desktop, mobile). ~59k GitHub stars; the de-facto self-hosted vault.
- License: AGPL-3.0 (a strong open-source license: free to self-host with no keys or gating; share-your-changes obligations only apply to modified versions offered to others, which we never ship).

## Common use cases

- Team/company password vault without paying per-seat Bitwarden cloud fees
- Personal/family credential storage under your own control
- Storing shared secrets (logins, cards, notes, file attachments) with org-based sharing
- Encrypted one-time text/file sharing via Bitwarden "Send"

## Architecture on cpln

| Resource | Purpose |
|---|---|
| workload `{release}-vaultwarden` | the server — exactly 1 replica, stateful, port 80 |
| volumeset `{release}-vaultwarden-data` | `/data`: SQLite database (a single-file database, upstream default), attachments, signing keys |
| secret (start script) | sets `DOMAIN` from the canonical endpoint at boot |
| identity + policy | secret-read rights on only the secrets actually mounted |

- Single replica, hard-capped: upstream does not support running multiple instances (replicas can't share the data disk or notify each other of changes). Availability posture: brief downtime is tolerated by design — Bitwarden apps keep a local offline copy of the vault, so users are never locked out during a restart.
- Vault contents are end-to-end encrypted (only the user's master password can decrypt them — server compromise does not expose stored passwords).

## Key knobs

| Knob | Default | Meaning |
|---|---|---|
| `signups.allowed` | `false` (2.0.0; was `true`) | open registration — off since 2.0.0 (security ticket 5618: a stranger could claim an account on a fresh public install) |
| `signups.domainsWhitelist` | `[]` | when non-empty, OVERRIDES `signups.allowed`: only these email domains can register (open or not), and org invites and email changes are limited to them too (upstream `config.rs` `is_signup_allowed`) |
| `admin.tokenSecretName` | `my-vaultwarden-admin-token` (2.0.0; was `""`) | REQUIRED prerequisite on a default install: pre-created opaque secret holding the argon2 hash of the admin token; `/admin` is how the first account is invited. `""` (panel off) only renders with `signups.allowed: true` or a non-empty `domainsWhitelist` (`vaultwarden.validateFirstUser`, mirrored by a wizard rule) |
| `invitations.allowed` | `true` | org owners invite users; an invited address registers while registration is closed |
| `smtp.*` / `smtp.authSecretName` | off | outgoing email (invites, verification) via user's mail server |
| `icons.disableDownload` | `false` | website icons fetched by default; set true for privacy (fetching reveals which sites users store) |
| `publicAccess.enabled` | `true` | required — apps connect over the public HTTPS endpoint |

## Troubleshooting / considerations

- **Registration is CLOSED by default since 2.0.0** (security ticket 5618 reversed the 1.x "open by default" usability ruling, MAJOR bump). First account: log in to `/admin` with the plaintext token → Users → Invite User → the invited address registers in the web vault. Without SMTP upstream records an `Invitation` row and `register/send-verification-email` + `register/finish` accept that address (source-read at 1.36.0 and 1.37.5: `admin.rs invite_user`, `identity.rs register_verification_email`, `accounts.rs register`; 1.37 removed the legacy token-less `POST /identity/accounts/register`, and `register/finish` now answers `{"object":"registerFinish"}`); an uninvited address gets 400 "Registration not allowed or user already exists". CI proves both (`tests/checks.yaml`).
- **Upgrading from 1.x:** a release that kept the 1.x defaults goes from open to closed registration and now needs the admin token secret (missing secret: the old replica keeps serving while the rollout waits and `get-deployments` names the secret; once it exists the swap starts, possibly minutes later while the reveal grant applies, with a short switch-over outage; `force-redeployment` if not ready 5 min after). A `/data/config.json` written from `/admin` still overrides the env vars, so an install whose admin saved settings may keep its old registration setting. README top note lists the three choices (token secret, domain list, or `signups.allowed: true`).
- **Admin panel settings override Helm values.** Saving settings in `/admin` writes `/data/config.json`, which silently wins over env vars from then on. If a values change "doesn't take", check for that file (delete it to return control to values).
- **Admin token hash goes in raw.** Store the argon2 output (starts with `$argon2`) as-is in the secret — the `$$` doubling advice in upstream docs is for docker-compose only and will break login here.
- **Never change the domain casually.** Passkey/WebAuthn logins (fingerprint/security-key sign-in) are bound to the exact URL; moving from canonical endpoint to a custom domain breaks them until re-registered.
- **Backups = scheduled volumeset snapshots** (platform-native, default daily / 7-day retention, hourly is the platform minimum) + a final snapshot on uninstall. Crash-consistent; SQLite recovers cleanly (test-proven: restore recovered the vault, canary cipher decrypted intact). Restore is in-place via `cpln volumeset snapshot restore` (~90s workload restart). Snapshots are IN-PLATFORM, not off-site — losing the whole GVC loses them too; off-cluster object-storage backup is a possible follow-up.
- **`rsa_key.pem` on the volumeset signs login sessions** — it persists across restarts; a wiped volumeset logs everyone out (data loss aside).
- **Websocket live-sync** (instant updates across open apps) rides the same HTTPS port; if a client only updates on manual sync, check the websocket upgrade isn't being rejected at the edge (known Envoy Host-header quirk class).
- **HTTPS is mandatory** for apps and passkeys — the canonical `*.cpln.app` endpoint provides it; there is no plain-HTTP mode.
- Follow-ups staged (not v1): PostgreSQL backend for large installs (does NOT unlock multi-replica), mobile push relay (needs bitwarden.com credentials; untestable without a real phone), off-site/object-storage backups (v1 has in-platform scheduled snapshots), SSO (single-sign-on — still experimental upstream).

## Version history
- **2.1.0 (2026-12-14, work item 5872):** image 1.36.0 → 1.37.5. 1.37.0 is required by Bitwarden clients 2026.7.0+; 1.37.0-1.37.5 fix 17 advisories (1 High, 15 Medium, 1 Low). Three one-way SQLite migrations run on first start (README and wizard ask for a volume snapshot first). 1.37 removed the legacy `POST /identity/accounts/register`; E2E checks now register via `send-verification-email` + `register/finish` (`legacy-register-gone` since 2.1.0), and an unknown address's prelogin default is 5000 iterations (was 600000). 1.37's stricter config validation touches nothing the chart sets. Drift fix: probes now declare `httpGet.scheme: HTTP` and liveness `successThreshold: 1` (stored by the API, omitted through 2.0.0). Live round in `test-gvc`: 2.0.0 installed, an account registered through an /admin invite, upgrade to 2.1.0 swapped the replica ~2 min after the command (about 1 min unavailable), the account's KDF settings survived, registration still closed; drift-diff clean ✓ after the fix; final no-op upgrade all `Unchanged`. Local E2E 22/22.
