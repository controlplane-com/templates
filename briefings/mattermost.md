# Mattermost — Maintainer Briefing

## What it is
- Mattermost Team Edition 12.1.2 (template 2.1.0): self-hosted team chat (Slack-style channels, direct messages, threads, file sharing, search, webhooks, slash commands, bots), in the browser and the desktop and mobile apps. Official image `mattermost/mattermost-team-edition:12.1.2` (distroless: no shell, no curl; USER `mattermost` uid/gid 2000; port 8065; amd64 only).
- License: the Team Edition binary is MIT (a permissive license: use it for anything, keep the notice); the source is AGPLv3 (a strong open-source license: anyone offering a modified version as a service must share their changes). Nothing to buy or register.
  - **Hard cap of 250 active users** (since v11; banner at 200). Deactivated users and bots do not count. Older "1,000 users" figures online predate v11.
  - **Not in Team Edition:** SSO (SAML, OIDC, LDAP; GitLab SSO removed in v11), clustering, Playbooks (paid license since v11), guest accounts, compliance and data-retention features.

## Common use cases
- Private team chat for a company or project, up to 250 active users.
- Alerts and deploy notifications posted into channels through incoming webhooks.
- ChatOps (running operations from chat): slash commands and bots calling your services.
- Replacing Slack or Teams where data must stay on your own infrastructure.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{rel}-mattermost` (stateful, 1 replica, :8065) | `mattermost` container (web app, API, websockets) + `bootstrap` container (`curlimages/curl`: location guard, GVC location report, creates the first admin over loopback, disables Calls and Playbooks, watchdog) |
| `{rel}-mattermost-data` volumeset (ext4, 20 GiB, `storage.type: local`) | uploaded files and plugin bundles at `/mattermost/data`, daily snapshots kept 7 days, `filesystemGroupId: 2000`; S3 bucket instead with `storage.type: s3` |
| `postgres` 4.2.0 (default, `postgres:19`, backup image 19.2.0) or `postgresHA` 4.0.0 (PostgreSQL 18; reached only through `{release}-postgres-ha-proxy`, the members and etcd admit only the release's own database workloads, Patroni REST changes need user `patroni` + the DB password) | every message, user, channel AND the whole Mattermost configuration (`MM_CONFIG` = the database DSN) |
| identity + 2 policies | `reveal` on exactly the named secrets; `view` on its own GVC only (`targetKind: gvc`); keyless S3 attaches only the bucket-scoped policy |

- **First-admin gate:** upstream makes the first account that signs up the system admin. The `bootstrap` container creates it from the admin secret before its readiness marker exists; a replica is ready only when every container is, and a not-ready replica receives no traffic, so nobody can sign up first. Its watchdog removes the marker when Mattermost stops answering or reports no accounts, and re-creates the admin before going ready again.
- Pinned to one GVC location (`location`): `defaultOptions` min/max 0, one `localOptions` entry. The wizard requires a 1-location GVC.
- Availability: one replica always (clustering is Enterprise-only), so restarts and upgrades briefly take it offline; clients reconnect on their own. Database HA is one flag (`postgresHA.enabled`); default single (ruling 2026-08-06: chat is not a cascade dependency).
- Settings the chart sets (database, site URL, file storage, SMTP when enabled, plugin uploads, console log level INFO instead of upstream's DEBUG) are greyed out in the System Console; everything else is edited there and stored in the database.

## Key knobs
`location` · `admin.secretName` · `postgres.config.credentialsSecretName` · `mattermost.siteUrl` · `storage.type` local|s3 (`storage.s3.pathPrefix` for a shared bucket) · `email.enabled` · `plugins.enableUploads` · `publicAccess.enabled` · `postgresHA.enabled`

## Troubleshooting / considerations
- Deployment stuck with no logs → a prerequisite secret is missing; `cpln workload get-deployments` → `status.versions[].message` names it; recovers within ~10 min of creating it.
- Replica never ready while the `mattermost` container is fine → the `bootstrap` container could not create the admin (bad username/email/password in the secret); its log prints Mattermost's error and the force-redeployment command.
- "Can't add more users" → the 250-user cap, or the per-team default of 50 members (System Console → Users and Teams).
- Forgot the admin password, no SMTP → `cpln workload exec {rel}-mattermost --container mattermost -- mmctl --local user change-password USER --password NEW` (no shell in the image; the image enables local mode). Proven live (cpln workload exec).
- DB password must be URL-safe (hex): it is placed inside a connection URL at container start.
- Push notifications go through Mattermost's free test push service with message text (upstream defaults, kept); switch contents to generic for privacy. No uptime guarantee.
- Calls is disabled on purpose (needs UDP from every client; the platform's internal network carries no UDP). Follow-up idea: rtcd on a direct load balancer + custom domain.
- The prepackaged Agents (AI) plugin starts active on Team Edition; it needs an LLM endpoint (e.g. the `ollama` template) to do anything.
- Outgoing webhooks, slash commands and message actions to a `*.cpln.local` host are refused by Mattermost until the host is in System Console → Environment → Developer → Allow untrusted internal connections (`MM_SERVICESETTINGS_ALLOWEDUNTRUSTEDINTERNALCONNECTIONS`); public URLs work as-is. Proven live with an echo workload.
- Switching `storage.type` later does not move files; the local volume is deleted on uninstall (snapshots kept per retention).
- **Dependency sweep (2.0.0, 2026-12-11):** postgres 4.1.0 → 4.2.0 (verified backups, optional `postgres.backup.retention`, backup image 19.2.0) and postgres-highly-available 3.2.0 → 4.0.0 (members and etcd closed to everything outside the release's database workloads; Patroni REST changes need a login; `postgresHA.internal_access` now governs only HAProxy). MAJOR because the HA lockdown cuts off direct member/etcd clients on upgrade. `postgresHA.adopt` is yamlOnly. CI: upgrade from 1.0.0, plus `ha-patroni-rest-auth` and `ha-db-internals-closed` on the `ha` variant.
- **Security image bump (2.1.0, 2026-12-17):** Mattermost 12.1.1 → 12.1.2 (upstream: medium-to-high severity security fixes, details published 30 days after release; no database or functional changes). Nothing else changed in the chart. Upstream side effects: `FileSettings.ArchiveRecursion` removed (archive contents no longer indexed for file search), `WebSocketFrameLimits`/`SamlResponseXMLLimits` feature flags on by default. Newer lines exist (12.2.x); staying on 12.1.x keeps this a patch-level step. CI: upgrade from 2.0.0 and 1.0.0; `server-healthy` asserts the reported version via the baseline's `mm_version`.
