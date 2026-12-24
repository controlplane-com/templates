# Paraph — Maintainer Briefing

## What it is
- Self-hosted collaborative Markdown editor: Google-Docs-style live editing, suggestions, comments, review sign-off, version history, and an MCP endpoint (Model Context Protocol: lets AI agents read documents and propose edits).
- License AGPL-3.0 (a strong open-source license: anyone offering a modified version as a service must share their changes). Free, one edition, nothing gated. A very young project; the template pins `ghcr.io/mr-karan/paraph:v0.3.4`.

## Common use cases
- Review design docs and RFCs with tracked changes and sign-off.
- A team's shared Markdown documents with live co-editing.
- Let AI agents suggest edits through MCP without write access.
- Replace Google Docs / HackMD for documents that must stay on your own infrastructure.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| workload `{release}-paraph` (stateful, 1 replica) | Server: editor, API and MCP endpoint, port 8080 (HTTP + WebSocket) |
| volumeset `{release}-paraph-data` (10 GiB) | SQLite database + attachments at `/data`; daily snapshots kept 7 d, final snapshot on delete |
| identity + policy `{release}-paraph-policy` | `reveal` on the admin secret, plus the OIDC and SMTP secrets when named |
| domain `{customDomain}` (optional) | cname-mode Control Plane domain, port 443 → workload :8080, platform TLS |

- Official image, non-root (uid 10001, so the workload sets `filesystemGroupId: 10001`). The entrypoint is replaced by a small inline start script (`_script-start.tpl`) that (1) swaps in a staged restore, (2) sets Paraph's public address from `CPLN_GLOBAL_ENDPOINT` when neither a custom domain nor private mode gives one, (3) `exec`s `paraph serve`.
- **Single replica only.** Upstream keeps open documents in process memory and states it cannot scale horizontally, so there is no replicas knob. A restart is a short outage; editors reconnect.
- The admin secret is a `cpln://secret` env reference, applied by Paraph on every start.

## Key knobs
`image` | `resources` (500m/512Mi, min 125m/128Mi) | `volumeset.capacity` (10 GiB min) | `volumeset.snapshots.schedule` (`"0 3 * * *"`, `""` = off) / `.retentionDuration` (7d) | `admin.secretName` (dictionary `email`/`password`, required) | `oidc.*` (off until `issuerUrl` is set; the only way other users get accounts) | `smtp.*` (off until `host` is set; `from` is a bare address) | `webhooks.allowPrivateIps` (false) | `publicAccess.enabled` (true) | `customDomain` (`""`) | `privateUrl` (`http://localhost:8080`, used only while private) | `internalAccess.type` (none)

## Troubleshooting / considerations
- **"The page loads but documents will not open"** → the browser is not at the address Paraph was told. Documents open at exactly one address: the custom domain if set, else the `*.cpln.app` endpoint, else `privateUrl`. The live-editing socket checks the `Origin` header against it (another origin gets 403 `ORIGIN_NOT_ALLOWED`). With a custom domain the `*.cpln.app` address stops opening documents. `localhost` and `127.0.0.1` are different addresses.
- **Private install:** `cpln port-forward {release}-paraph 8080:8080 --gvc GVC`, open `http://localhost:8080`; another local port needs `privateUrl` to match. The login cookie is `__Host-`/`Secure` even over plain HTTP: Chrome and Firefox accept that on `localhost`, Safari may not. A browser that hangs through the tunnel is the tunnel (quit the browser fully).
- **The admin secret is applied on every start:** update it and run `cpln workload force-redeployment` to change the password (also the password-reset procedure). Changing the `email` adds a second admin; the first stays, with its old password.
- **No invitations, no user creation, no password reset.** Without OIDC the admin is the only account. Guests can still be given share links.
- **OIDC sign-in refused:** the provider must send `email_verified: true` (Microsoft Entra often does not); the admin secret's address cannot sign in through OIDC; `adminGroups` also *removes* admin from non-members. Redirect URI: `{address}/api/v1/auth/oidc/callback`.
- **Provider settings that work:** Keycloak: issuer `https://KC/realms/REALM`, scopes `[openid,email,profile,groups]` with a Group Membership mapper (claim `groups`, full path off); for `groupsClaim: realm_access.roles` switch on "Add to ID token" on the realm-roles mapper, or every sign-in is refused `group_denied`. Logto: issuer `https://LOGTO/oidc`, a Traditional Web app, scopes `[openid,email,profile,roles]`, `groupsClaim: roles`. Google Workspace: issuer `https://accounts.google.com`, a Web application OAuth client (consent screen Internal), default scopes, no group settings (Google sends no groups claim). Each address in use (custom domain and `*.cpln.app`) needs its own registered callback.
- **"no user found with email" when sharing:** the person has not signed in yet; accounts exist only after the first OIDC sign-in.
- **Offboarding:** disabling the user at the provider blocks the next sign-in only; the Paraph session (14-day cookie) keeps working until revoked under Admin → Users & Sessions.
- **Who gets mail:** the mentioned user, the thread author on a reply, the reviewer, the requester on approval, every document member on an agent suggestion; never the actor, and there is no per-user switch. An SMTP relay inside the GVC must be named by its `…cpln.local` address (a public CNAME to it does not resolve).
- **No email arriving:** `from` must be a bare address (the chart refuses a display name, which would start healthy and then fail every mail); only username/password login (AUTH PLAIN); look for `SMTP delivery failed` in the logs.
- **Missing admin secret:** the deployment waits with no logs; `cpln workload get-deployments` names the secret; it recovers by itself once the secret exists. An OIDC or SMTP secret that exists before the upgrade naming it causes only a normal restart.
- **Client addresses (audit log, login rate limit):** every request reaches Paraph from the mesh sidecar at `127.0.0.6`, so the chart trusts exactly `127.0.0.6/32` to read `X-Forwarded-For`. On the public endpoint the platform sets the header and a forged one is ignored. A caller inside the GVC (only with `internalAccess` opened; default `none`) arrives from the same peer with whatever header it sends, so its recorded address is self-reported; no proxy range can tell the two apart. Through `cpln port-forward` the address is `127.0.0.1`.
- **MCP callers:** `POST {address}/mcp` with `Authorization: Bearer <token>` (tokens under Settings → Tokens). A client that sends an `Origin` other than Paraph's address gets 403 `INVALID_ORIGIN`; no `Origin` is fine. In-GVC callers need `internalAccess`.
- **Webhooks to workloads in the GVC need `webhooks.allowPrivateIps: true`:** in-GVC service names resolve to `240.240.x.x`, a range Paraph treats as private.
- **Backup and restore:** volume snapshots (default) roll the whole volume back. For a portable copy, `paraph backup` writes an archive while the server runs. `paraph restore` refuses a database that holds data, so the README stages the restore into `/data/restore` and marks it `READY`; the start script moves the live data to `/data/replaced-{epoch}` and the staged data in. A `READY` marker with no staged database is renamed `READY.rejected` and the live data is served unchanged. Sessions and tokens come back with the archive.
- **Crash loop at start (exit 1, 503) after an admin-secret change:** the secret's `email` belongs to a user who signed in through OIDC. Put the old address back and force a redeployment; data is intact.
- **`oidc.scopes` replaces the default** `openid email profile`; a list without them drops them.
- **`volumeset.capacity` is the size at creation.** Raising it on an upgrade changes only the stored value; grow a live volume with `cpln volumeset expand {release}-paraph-data --new-size N` (online).
- **Sizing and restarts:** about 50 MB idle and under 100 MB with five editors; a restart is roughly a minute and a half of 503, and open editors resync without losing edits. The notification stream is cut every 300 s and reconnects by itself.
- **One GVC location only** (each location would be a separate copy). An image upgrade may migrate the database one-way: snapshot first.

## Version history
- **1.0.0 (2026-12-23):** initial release. Paraph v0.3.4, admin from a prerequisite secret, optional OIDC, SMTP and custom domain, daily volume snapshots, staged archive restore, E2E checks (health and version, admin login, wrong password refused, document write/read, data surviving an upgrade, derived public address, socket origin check, MCP token guard, OIDC off).
