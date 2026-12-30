# Keycloak — Maintainer Briefing

## What it is
- Open-source identity and access management: single sign-on, OIDC/SAML identity provider, user federation (LDAP/AD), social login, fine-grained authorization. Apache-2.0, CNCF incubating.
- Runs Keycloak 26 in **production mode** (`kc.sh start`, not `start-dev`) against PostgreSQL. Clustered by default over embedded Infinispan.

## Common use cases
- One login across a company's internal apps (the apps become OIDC clients).
- An auth backend for a product: user registry, password reset, MFA, token issuance.
- Bridging an existing LDAP/AD directory into modern OIDC/SAML apps.
- Sitting in front of other catalog templates that speak OIDC (grafana, gitea, unleash…).

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-keycloak` workload (stateful, :8080 http) | Keycloak server; ports 7800 + 57800 (tcp) added only when `replicas > 1` |
| `{release}-keycloak-startup` secret (opaque) | Boot script: DB wait (Postgres SSLRequest bytes, not a TCP connect) + cluster advertise-address derivation + `KC_HOSTNAME` (`hostname` value, else `$CPLN_GLOBAL_ENDPOINT`) |
| user's `admin.secretName` secret (dictionary, **prerequisite**) | Bootstrap admin `username` + `password`; first boot only |
| user's DB credentials secret (dictionary, **prerequisite** since 1.5.0) | `username`/`password`/`database`, named by `postgresHA.config.credentialsSecretName` (HA) or `postgres.config.credentialsSecretName` (single). The active subchart initializes from it; `KC_DB_URL` is assembled at start from `$(POSTGRES_DB_NAME)`, so the database name must be URL-safe |
| identity + policy | `reveal` on exactly three secrets: admin, startup, DB credentials. No `cpln-connector` anywhere (keycloak's identity never had it; both subcharts' backup identities dropped it) |
| `postgresHA` subchart (default) — postgres-highly-available **4.0.0** since 3.0.0 | 3 Patroni + 3 etcd + HAProxy on `patroni-postgres:0.9`. New clusters PostgreSQL 18; a 1.x cluster keeps 17 in place (the image bundles 14-18). Members + etcd admit only the database's own workloads (Keycloak itself goes through HAProxy); Patroni REST changes need the DB password |
| `postgres` subchart (opt-in) — postgres **4.0.2** since 2.0.0 | One PostgreSQL 19 instance with a major-version boot guard |

- Exactly one store enabled (XOR at render). **No volumeset** — realms, users and sessions all live in Postgres.
- Clustering uses **JGroups JDBC_PING through the shared database** (no UDP gossip). Each replica advertises `replica-{i}.{workload}.{location}.{gvc}.cpln.local`, derived from `$HOSTNAME` — valid only because the tier is `stateful`.

## Key knobs
| Knob | Default | Note |
|---|---|---|
| `image` | `quay.io/keycloak/keycloak:26.8.4` (3.4.0; 26.8.2 in 3.3.0, 26.8.1 through 3.2.0) | `keycloak.validateImage` refuses official tags < 26.8.3 (CVE-2026-127227) since 3.4.0; < 26.7.2 (CVE-2026-18963) before |
| `replicas` | `2` | 2+ = Infinispan cluster, zero-downtime restarts; 1 = clustering disabled |
| `resources` | 1000m/500m cpu · 2Gi/1Gi mem | JVM heap = 70% of the limit; **do not go below 1.5Gi** |
| `admin.secretName` | `my-keycloak-admin` | Prerequisite dictionary secret |
| `hostname` | `""` | Issuer/redirect/email-link URL, full URL with scheme; `""` = canonical endpoint. `keycloak.validateHostname` refuses a bare host (wizard mirrors) |
| `publicAccess.enabled` / `internalAccess.type` | `true` / `same-gvc` | Public on purpose (browser SSO); `none` rejected when `replicas > 1` |
| `postgresHA.enabled` / `postgres.enabled` | HA on, single off | HA default kept (auth provider: downtime cascades); `postgresHA.proxy.enabled` must stay true |
| `postgresHA.image` | `controlplanecorporation/patroni-postgres:0.9` | `keycloak.validatePostgresHAImage` refuses empty and 0.1-0.7 (CVE-2026-103484) |
| `postgres.image` | `postgres:19` | A 1.x single-instance release must keep `postgres:18` |
| `*.config.credentialsSecretName` | `my-keycloak-db-credentials` | Only the active mode's key matters; `postgres.credentials` fails at render |
| backups | off | `postgresHA.backup.*` (logical image `postgres-backup:18.2.0`, 512Mi) / `postgres.backup.*` (image `19.1.0`) |

## 3.0.0 (2026-12-10, security 5630 + 5592 §3): pinned issuer, pg-ha 4.0.0
- **Bug:** 2.1.0 ran `KC_PROXY_HEADERS=xforwarded` + `KC_HOSTNAME_STRICT=false` with no `KC_HOSTNAME`, so a client's `X-Forwarded-Host` set the issuer and the password-reset link host (ticket's live proof on 1.5.1). Now `KC_HOSTNAME` = `hostname` or `$CPLN_GLOBAL_ENDPOINT` (already a full `https://` URL; a bare host would still take scheme/port from the request), `KC_HOSTNAME_STRICT=true`, `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true` (in-GVC callers keep internal token/JWKS URLs), `KC_PROXY_HEADERS=xforwarded` kept for client IP/scheme.
- **MAJOR because issuers move:** apps on a custom-domain issuer must set `hostname` (else tokens become `*.cpln.app` and domain logins redirect there); apps on the internal `cpln.local` issuer move to the public issuer with internal backchannel URLs (or, service-to-service only, `hostname` = internal URL). Pre-upgrade tokens under another issuer are refused. Private installs (`publicAccess.enabled: false`) set `hostname` to the URL users open (port-forward `http://localhost:8080`). README "Upgrading from 2.x" + wizard upgrade note.
- **pg-ha 3.2.0 → 4.0.0 in place:** Keycloak only ever talks to the HAProxy endpoint, so the closed members/etcd change nothing for it. README HA rotation now uses `patronictl -c /tmp/patroni_config.yml` (`list`, `switchover --leader/--candidate`, `edit-config`, `reinit`) instead of unauthenticated curl writes. Wizard imports pg-ha 4.0.0; `adopt` excluded + yamlOnly (untested with Keycloak).
- **E2E (`since: 3.0.0`):** `issuer-ignores-forwarded-headers` (discovery + a token's `iss`, forged Host/Port/Proto, control = plain request vs the canonical URL derived from the patroni container's own `CPLN_GLOBAL_ENDPOINT`), `backchannel-stays-internal`, and `single-custom-hostname-pinned` (the `[single]` variant sets `hostname: https://sso.example.com`). `upgradeFrom: 2.1.0`.

## 2.0.0 (2026-11-25, work item 5605): PostgreSQL 19 single mode, pg-ha 3.0.0
- **Default (HA) upgrade needs no pin:** pg-ha 2.5.0 → 3.0.0, members restart one by one onto `0.9` and a 1.x cluster stays on 17. With AWS backups the backup identity loses `aws::ReadOnlyAccess`, so the bucket IAM policy must carry pg-ha 3.0.0's action list before upgrading (README links pg-ha's AWS S3 section; keycloak's README has no IAM JSON of its own).
- **Single-instance upgrade is refused unpinned:** postgres 3.4.1 → 4.0.2 (PG 19). On 1.x's PG 18 data the guard does not start the server, leaves the volume untouched and logs `[pg-guard] REFUSING TO START` every 30 s. `postgres.upgradeHint` makes the FIX lines name `--set postgres.image=postgres:18`, `Upgrade > Database server > Postgres image` and README "Upgrading from 1.x". NOTES.txt prints the pin in single mode.
- **Move to 19 / 18** = side-by-side release with the same two secrets, then `pg_dump | psql` into the new database while both Keycloaks are stopped. The new release has a new endpoint, so every OIDC client must move to the new issuer URL. No in-place pg_upgrade.
- **Wizard:** imports postgres 4.0.2 (excludes `image` + `resources`, bound in the parent's **Database server** step with the upgrade note, cross-major warning and restated resource limits) and pg-ha 3.0.0 (replaces the hand-bound HA fields and backup sections; `pgbouncer` excluded + yamlOnly). The echo switches are hidden. A parent migration `>=1.0.0 <2.0.0` keeps `postgres.image` (falls back to `postgres:18`, since 1.x values never set it); `tw carry` from 1.5.1 gives 18. An upgrade note warns HA + AWS-backup users.
- **E2E:** baseline stays HA with a plain `upgradeFrom: 1.5.1` (`ha-postgres-major`: 17 after the upgrade, 18 fresh); a `[single]` variant proves PG 19, the guard handing over, the master realm in the 19 database, and an admin token (bash `/dev/tcp` from the postgres container: neither image has curl). The refused single-instance upgrade from 1.5.1 cannot be expressed (the starting install uses 1.5.1's HA baseline), so it is a live test row.

## Troubleshooting / considerations
- **Workload wedged with ZERO log lines** → a prerequisite secret does not exist; only `status.versions[].message` from `cpln workload get-deployments … -o yaml` shows it. Self-heals in ~5.5–10.5 min, or force a redeployment (~90 s).
- **Admin password is first-boot only** (`KC_BOOTSTRAP_ADMIN_*`); change it in the admin console. The bootstrap admin is temporary by design.
- **Long first boot is normal**; liveness during the DB wait is suppressed via the `/tmp/kc-db-wait` sentinel — do not turn the exec probe into an HTTP probe.
- **Open (maintainer ruling): the DB-wait gate (600 s) outlasts the startup window (≈330 s)**, so a slow first boot restarts before the gate's own message prints. Chart logic, not changed.
- **Secret names are org-wide**: a second release on the same DB secret is not refused; give each release its own.
- **Rotation:** `ALTER ROLE` first, `cpln secret edit`, then force-redeploy `{release}-keycloak`. In HA mode also `ALTER ROLE repl`, and switch the leader to `-0` first (members restart 2→1→0; preStop switchover has no candidate) — README section, via `patronictl` since 3.0.0 (REST writes need auth). Patroni's DCS keeps the install-time password on old clusters (README step 7 removes it).
- **1.5.1 is not rollback-safe** to 1.5.0 (schema migration; logins 500 after a rollback; re-upgrade recovers). Known drift (deferred): `livenessProbe.successThreshold`, `readinessProbe.httpGet.scheme` on keycloak.

## History
- 1.1.0 admin login → prerequisite secret · 1.2.0 postgres 3.4.1 · 1.3.0 pg-ha 2.5.0 · 1.3.1 HA MinIO keys → secret · 1.4.0 `resources.cpu/memory` → `maxCpu/maxMemory` · 1.5.0 DB credentials → prerequisite secret (an upgrade from 1.4.0 deletes the chart-made secret: new NAME required, wizard-enforced), first wizard · 1.5.1 Keycloak 26.8.1 (CVE-2026-18963) and `patroni-postgres:0.8` (CVE-2026-103484) · 2.0.0, 3.0.0 above.

- **Volume snapshots (2.1.0, work item 5219):** subcharts move postgres-highly-available 3.0.0 → 3.2.0, postgres 4.0.2 → 4.1.0, which snapshot the database volumes (and, in highly available mode, its etcd volumes) daily at 03:00 UTC with 7d retention (none was ever scheduled before). Turn off with `postgres.volumeset.snapshots.schedule: ""`, `postgresHA.volumeset.snapshots.schedule: ""` and `postgresHA.etcd.volumeset.snapshots.schedule: ""`; README Important Notes carries the upgrade note.
- **Backchannel URLs follow forged headers (measured 12-10, accepted):** with `KC_HOSTNAME_BACKCHANNEL_DYNAMIC=true`,
  discovery `token_endpoint`/`jwks_uri`/`userinfo_endpoint`/`mtls_endpoint_aliases` follow `X-Forwarded-Host`
  (internal and public, with or without `hostname`); `issuer`, `authorization_endpoint`, `end_session_endpoint` and
  reset links stay pinned. Reflected to the requester only, so no stored/emailed poisoning; dropping the flag would
  send in-GVC callers to the public URL. Internal backchannel URL is `http://REL-keycloak.GVC.cpln.local/...` (no
  `:8080`). Probes declare `scheme: HTTP` and liveness `successThreshold: 1` (stored defaults, drift-diff).

## 3.1.0 (2026-12-11, dependency sweep): postgres 4.2.0
- **MINOR:** only the single-instance subchart moves, postgres 4.1.0 → 4.2.0 (verified backups with a manifest, optional `postgres.backup.retention` cleanup with its own credential, narrower backup credential); the parent's `postgres.backup.image` default moves to `postgres-backup:19.2.0` (19.1.0 writes no manifest). HA (pg-ha 4.0.0) unchanged; nothing an existing values file sets is refused. README "Upgrading from 3.0.0" says what changed and links postgres's credential-tightening steps.
- **E2E:** baseline 3.1.0 (upgrade from 3.0.0). Adds the pg-ha 4.0.0 lockdown checks 3.0.0 never had, `since: 3.0.0`: `patroni-rest-write-needs-auth` and `database-internals-closed-to-app` (from the Keycloak container, bash /dev/tcp: `/health/ready` UP on :9000 + proxy reached, member and etcd blocked). The single-instance upgrade path (4.1.0 → 4.2.0) is not expressible in the harness (the starting install uses the HA baseline); postgres's own checks cover 4.2.0.
- **3.2.0** (2026-12, work item 5864): bundled `postgres` 4.2.0 → 4.3.0, which adds the in-place major upgrade: `postgres.majorUpgrade.enabled: true` for one upgrade converts an older data directory to PostgreSQL 19 with pgautoupgrade, then turned off. README upgrade section, NOTES and the guard's log name it; the wizard's major-change warning is bypassed while it is on.
- **3.3.0** (2026-12, work item 5872, stacked on 3.2.0): Keycloak 26.8.1 → **26.8.2**, a patch release with ~30 security fixes (among them CVE-2026-112208, account takeover in organization identity-first login, reproduced on 26.8.1). No values change. The image floor stays 26.7.2 (a stored 26.8.1 still renders; the wizard moves releases on the old default to 26.8.2). New check `server-version` (`since: 3.3.0`) reads the last `migration_model.version` through HAProxy and expects 26.8.2. Not run live (risk-based: patch release; CI e2e proves it).
- **3.4.0** (2026-12-28): Keycloak 26.8.2 → **26.8.4** (26.8.3 + 26.8.4: ~55 security fixes, among them **CVE-2026-127227**, critical, CVSS 9.6: a user of any trusted identity provider can log in as any local user, admins included, without password or MFA; public PoC, suspected exploitation). Image floor raised to 26.8.3 (chart `fail` + wizard rule); wizard migration moves a stored official tag < 26.8.3 to 26.8.4 and keeps others. README tells users to sign out all sessions after upgrading. New check `server-version-26-8-4`. The weekly health check rated 26.8.2 clean: Keycloak had no NVD `cpe` mapping and trivy does not see Keycloak's own advisories.

## 3.4.1 (2026-12-30, work item 6103)

Dependency-only patch from 3.4.0: the bundled HA database moves from `postgres-highly-available` 4.0.0 to 4.0.2 (HAProxy 2.9 → 3.0.33, CVE-2026-55203, 2.9 end of life; PgBouncer 1.25.1 → 1.25.2, CVE-2026-6665, off by default; CREATE DATABASE name quoting). No value changes; upgrades in place. E2E: `ha-proxy-haproxy-3` (`since: 3.4.1`) reads `haproxy -v` in the database proxy.
