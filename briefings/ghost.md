# Ghost — Maintainer Briefing

## What it is
- Ghost: open-source publishing platform (blogs, newsletters, paid memberships, REST/Content APIs). License **MIT** (fully free; no key or registration to self-host).
- Template = one stateful Ghost workload + a bundled **MySQL 8** database via the `mysql` subchart. Public HTTPS site on the standard cpln HTTP path.

## Common use cases
- Company blog / editorial site with a first-class editor.
- Email newsletters to members (needs SMTP — see below).
- Paid memberships / subscriptions (Stripe, configured in Ghost admin).
- Headless content delivery via Ghost's Content API to a separate frontend.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-ghost` (stateful, 1 replica, :2368) | Ghost Node app; content volumeset at `/var/lib/ghost/content` |
| `{release}-ghost-vs` volumeset | durable uploaded images, themes, logs; daily snapshots kept 7 d from 1.4.0 (none were ever taken through 1.3.0) |
| `{release}-ghost-start` secret | startup script: derives `url`, starts the owner-seed job (2.0.0), unsets the owner env, then execs the image entrypoint |
| `{release}-ghost-identity` / `-policy` | least-privilege `reveal` on the start script, the owner account secret (2.0.0), the DB credentials secret (`mysql.credentialsSecretName`), and the SMTP secret (only if set) — never the root-password secret |
| `{release}-mysql` (+ `-vs`) | MySQL 8 backing DB (`mysql` subchart 1.5.2, image pinned `mysql:8`); reads the two prerequisite secrets |
| user-created secrets | `admin.secretName` (dictionary `email`/`password`, owner account, 2.0.0) + `mysql.credentialsSecretName` (dictionary `username`/`password`/`database`, read by MySQL AND Ghost) + `mysql.rootPasswordSecretName` (opaque root password, MySQL only) — required, must exist before install |
| `{release}-mysql-backup` cron (optional) | scheduled `mysqldump` → S3/GCS, created only when `mysql.backup.enabled` |

- Public access = auto-assigned `*.cpln.app` HTTPS endpoint (no `loadBalancer.direct` — Ghost is HTTP).
- Ghost reaches MySQL at `{release}-mysql.{gvc}.cpln.local:3306`; config passed as `database__*` env vars.

## Key knobs
| Knob | Default | Meaning |
|---|---|---|
| `image` | `ghost:6.54.1-alpine` | Ghost 6 (GA); Ghost 5 final (`5.130.6-alpine`) also works — same MySQL-8/config/content requirements |
| `admin.secretName` | `my-ghost-admin` | REQUIRED prerequisite dictionary secret `email`/`password`: the owner, created before the site takes traffic (2.0.0) |
| `admin.name` / `admin.siteTitle` | `Site Owner` / `My Ghost Site` | owner display name and site title sent with the first setup only |
| `publicUrl` | `""` | custom domain URL; empty = derive canonical endpoint |
| `mail.secretName` + `mail.host/port/secure/from` | `""` (off) | SMTP for member/newsletter email |
| `staffDeviceVerification` | `false` | Ghost 6 admin-login 2FA; off by default (needs SMTP), guarded against being enabled without mail |
| `publicAccess.enabled` / `internalAccess.type` | `true` / `same-gvc` | exposure |
| `mysql.credentialsSecretName` | `my-ghost-db-credentials` | prerequisite dictionary secret: `username`, `password`, `database` (since 1.3.0; replaced `mysql.config.*`) |
| `mysql.rootPasswordSecretName` | `my-ghost-mysql-root-password` | prerequisite opaque secret: MySQL root password |
| `mysql.internalAccess.type` / `.workloads` | `same-gvc` / `[]` | DB firewall; `none` breaks Ghost; `workload-list` must include `{release}-ghost` |
| `mysql.backup.*` | `enabled: false` | scheduled DB dumps to S3/GCS (mysql template's native backup; tested dump AND restore) |

## Availability posture (state plainly)
- **Single-replica by design. No `replicas` knob, ever.** Ghost has **no upstream clustering/multi-instance support** (a "quorum" — majority-agreement — model does not apply; it simply is not built for >1 replica): it holds in-process scheduler, job-queue and cache state that is unsafe to run in parallel.
- Durability = durable MySQL + durable content volumeset + fast restart + optional scheduled DB dumps. A rolling restart of the one replica is a brief (seconds) outage — put a CDN in front for a public site.

## What 2.0.0 changed (security work item 5618)

- **A fresh public install could be claimed by a stranger** (1.5.0 and earlier): Ghost serves `/ghost/#/setup` (`POST /ghost/api/admin/authentication/setup`) to whoever arrives first, and the site was public by default. 2.0.0 requires `admin.secretName`; the start script runs a background node job (as user `node`) that polls `GET …/authentication/setup/` on loopback and, while `status` is false, POSTs `{setup:[{name,email,password,blogTitle}]}`, then writes `/tmp/ghost-setup-complete`.
- **No window:** the readiness probe is now exec: the marker must exist AND `GET /` must answer (busybox wget with `X-Forwarded-Proto: https`). A not-ready replica takes no inbound traffic, so the setup page is never reachable from outside before the owner exists. Chosen over "seed ASAP" because it closes the window rather than shrinking it.
- **Upgrade/restart:** status is already true, so the job only writes the marker; the secret, `admin.name` and `admin.siteTitle` are never applied to an existing owner. A never-set-up 1.x site gets its owner on upgrade.
- **Refused credentials** (Ghost 6.54.1 `validate-password.js`: ≥10 chars; not containing ghost/password/passw0rd; not equal to email, title or site URL; no character ≥50%; plus isEmail) log `[ghost-admin-seed] ERROR: … (HTTP 422): <Ghost's reason>` with the fix, and the replica stays not ready, so the platform restarts it about every 5 min (initialDelay 20 + 30 × period 10) and the error repeats. The password is never logged; Ghost's request log has method/URL/status only (seen locally).
- **Ghost never sees the owner credentials:** the script unsets `ADMIN_SEED_*` before exec (checked locally: PID 1 environ has none). The finished job leaves one zombie `[node]` process (PID 1 does not reap it); harmless.
- **First setup logs one `Failed to send email` ERROR** when mail is off: Ghost's welcome email. Expected.
- Render `fail` `ghost.validateAdmin` (empty secret name, name or title), mirrored in the wizard (new "Owner account" section first in the Ghost step). E2E: `owner-login` now ends at 1.5.0; new `admin-seeded` (since 2.0.0) proves a claim POST gets 403 "Setup has already been completed." and the seeded owner signs in; 2.0.0 baseline upgrades from 1.5.0 with new values.

## What 1.4.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`ghost.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply.
- E2E tests onboarded (`site-serves`, `owner-login`, `post-roundtrip`, `data-survives-upgrade`; upgrade from 1.3.0). The owner is created through Ghost's setup API by the first check. The bundled MySQL volume set is the mysql subchart's and is unchanged.

## Troubleshooting / considerations
- **1.3.0: no credential is a value any more.** `mysql.config.*` and `mysql.enablePhpMyAdmin` are gone (the chart, and the mysql 1.5.2 subchart before it, `fail` at render if they are still set — so a 1.2.0 values file is refused before anything is touched). Note the subchart's `fail` fires first (Helm renders subchart templates first), so users see mysql's wording, not ghost's.
- **PHP2Shell (CVE-2026-109618/109619, work item 5369).** ghost ≤1.2.0 bundles mysql 1.4.3, whose phpMyAdmin (`phpmyadmin/phpmyadmin:latest`, PHP 8.3.26, stale upstream since 2025-10) is public when `mysql.enablePhpMyAdmin` is on → unauthenticated RCE. 1.3.0 bundles mysql 1.5.2: `phpmyadmin:5.2.3-apache` (PHP 8.3.36, rebuilt 2026-10-21) and internal-only. Old versions are not patched; the path is upgrade or turn it off.
- **Upgrade 1.2.0 → 1.3.0 deletes `{release}-mysql-config`** (mysql 1.4.3 created it; 1.5.2 does not). Users must copy its CURRENT values (`cpln secret reveal`) into NEW secrets with different names; ghost `fail`s if either secret name equals `{release}-mysql-config`, and the wizard mirrors it. New values do NOT change the passwords MySQL was initialized with — that just breaks the login.
- **Upgrade adds new reveal grants** (mysql identity and ghost identity both get new secret targets), so the new workload version can sit ~10 min on `is not allowed to reveal the secret` (authorization edge cache) while the old version keeps serving. Unavoidable: the subchart's design.
- **Missing prerequisite secret = silent wedge**: zero log lines; read `status.versions[].message` via `cpln workload get-deployments`.
- **Rotation needs a forced redeployment** of `{release}-mysql` and `{release}-ghost` (change the password inside MySQL first); the SMTP secret likewise for `{release}-ghost`.
- **MySQL 8 only.** Ghost does NOT support MySQL 9 or MariaDB — the subchart image is pinned `mysql:8`. Do not "upgrade" it to 9; Ghost will refuse an unsupported DB.
- **DB backups require mysql subchart ≥ 1.4.3 + backup image 1.0.0 (current).** Earlier chart/image pairs dumped a placeholder database instead of the app DB — Ghost ships pinned to the fixed pair, and the e2e test proved dump + restore of real Ghost content. Backups need the README's cloud setup (bucket, cloud account, scoped policy).
- **Owner account (2.0.0):** Ghost has no env/CLI admin bootstrap, so the chart drives the setup API itself (see "What 2.0.0 changed"). Through 1.5.0 the owner was whoever first visited `/ghost`.
- **Ghost 6 staff device verification bricks admin login when SMTP is off (fixed 1.2.0).** Since Ghost 5.118 the admin emails a 6-digit code on every new-device sign-in; with no SMTP that send 500s and `/ghost` is unreachable — the default install could not reach its own admin. 1.2.0 ships `staffDeviceVerification: false` (rendered as `security__staffDeviceVerification` env), and a validate guard rejects enabling it without `mail.secretName`. Set it `true` only after configuring SMTP.
- **`url` must be correct** or links/emails point at the wrong host. The startup script sets it from `CPLN_GLOBAL_ENDPOINT` (already `https://…` — never double-schemed); set `publicUrl` when using a custom domain. The readiness probe sends `X-Forwarded-Proto: https` so Ghost (which insists on its configured HTTPS origin) accepts probe traffic.
- **Startup ordering:** Ghost does not wait for MySQL and will restart a few times on first install until the DB is ready — early "connection refused" log lines during first boot are expected, not a fault.
- **Media lives on the volumeset, not object storage.** Uploaded images persist across restarts, but are single-replica-local. An S3/MinIO content adapter (CDN-friendly) is a possible follow-up.
- **SMTP is a prerequisite secret**, not values: user creates a dictionary secret with keys `user`,`password` and sets `mail.secretName` (plus `mail.host/from`). Empty `secretName` = email fully off (member magic-links/newsletters won't send).
- **Uninstall + reinstall to reset:** DB + content volumesets are `retain`; a fresh install over old volumes keeps old data/credentials. Use a new release name or uninstall (drops volumesets) for a clean slate.
- **cpu:minCpu ratio:** the mysql subchart defaults are overridden (`minCpu: 150m` vs `maxCpu: 500m`) to stay under the platform's 4:1 cap — don't restore the subchart's own defaults.
- **1.5.0 (2026-12-02): mysql 1.5.2 → 1.6.0.** The MySQL volume now takes daily snapshots (03:00 UTC, kept 7d; `""` turns them off — work item 5219); the MySQL backup identity no longer carries `cpln-connector` (work item 5619). Baseline `tests/baselines/1.5.0.yaml` upgrades from 1.4.0.
