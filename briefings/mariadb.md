# mariadb — maintainer briefing

**What it is.** A single-instance MariaDB on a persistent volume, with two optional extras: a phpMyAdmin
web console and a `cron` job that dumps to S3, GCS or a volume set in the GVC (with a restore job). Not a cluster — one replica, one volume, no
replication. Deliberately the same shape as the `mysql` template; users compare them side by side, so
knob names, defaults and README structure are kept identical apart from the image and workload names.

**Common use cases.** A MySQL-compatible application database for teams who prefer MariaDB's licensing
or its drop-in compatibility with older MySQL clients; the database behind a PHP app in the same GVC.

## Architecture

| Resource | Kind | Notes |
|---|---|---|
| `{release}-maria` | workload (`stateful`) | MariaDB on tcp/3306, `minScale`/`maxScale` pinned to 1 |
| `{release}-maria-vs` | volumeset | `ext4`, mounted at `/var/lib/mysql`, `general-purpose-ssd`; daily snapshots kept 7 d + a final snapshot on delete from 1.5.0 (no `snapshots` block through 1.4.1) |
| `{release}-maria-identity` | identity | carries the AWS/GCP cloud-account binding when backups go to a bucket |
| `{release}-maria-policy` | policy | `reveal` on exactly the two user-created credential secrets |
| `{release}-phpmyadmin` | workload (`serverless`) | optional, OFF by default; no identity, reads no secret |
| `{release}-maria-backup` | workload (`cron`) | optional; dump to S3/GCS on a schedule |

Note the phpMyAdmin workload name has **no `maria` infix** (`{release}-phpmyadmin`), unlike mysql's
`{release}-mysql-phpmyadmin`. Historical, kept for name stability.

The chart creates **no secret of its own** (since 1.4.0). Bucket names, regions and prefixes are plain
env values on the backup job — they are not credentials; bucket access comes from the identity binding.

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `mariadb:11.8.10` | exact 11.8 LTS patch from 1.5.1 (`mariadb:11` through 1.5.0) |
| `credentialsSecretName` | `my-mariadb-credentials` | **prerequisite** `dictionary` secret: `username`, `password`, `database` |
| `rootPasswordSecretName` | `my-mariadb-root-password` | **prerequisite** `opaque` secret (`encoding: plain`) |
| `resources` | 100m/250m cpu, 128Mi/264Mi mem | `minCpu`/`maxCpu`/`minMemory`/`maxMemory` |
| `internalAccess.type` | `same-gvc` | governs the **database** only |
| `volumeset.capacity` | `10` | GiB, minimum 10; optional autoscaling block |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | `""` = no scheduled snapshots; more often than hourly fails at render (`maria.validateSnapshots`, mirrored in the wizard) |
| `phpMyAdmin.enabled` | `false` | console is opt-in |
| `phpMyAdmin.image` | `phpmyadmin:5.2.3-apache` | official Docker library image, pinned |
| `phpMyAdmin.publicAccess.enabled` | `false` | true = login form on the public internet |
| `phpMyAdmin.internalAccess.type` | `same-gvc` | separate from the database's knob |
| `backup.enabled` | `false` | `provider` is `aws`, `gcp` or `volume` (`backup.volume.*`, `backup.retention.*`) |
| `capacityAI` | `false` | on the database workload; switching restarts it |

## Troubleshooting traps

- **Upgrading from 1.1.x or older loses the data.** 1.2.0 renamed the workload and volume set (`{release}` → `{release}-maria` / `-maria-vs`), so `helm upgrade` starts on an empty volume and removes the old one. Proven by the e2e CI (5161). Maintainer ruling 2026-10-26: keep today's names, no chart fix; the README tells users to install a new release and move the data. No customer has been seen upgrading these.

- **Both prerequisite secrets must exist before install.** Missing either leaves the workload wedged on
  an unresolvable `cpln://secret/...` reference — it looks like a crash, it is a missing secret.
- **Credentials are only honoured when the volume is first initialized.** Rotating the secret and
  redeploying does nothing; the data directory keeps the original passwords. Change them with
  `ALTER USER`, or uninstall (which deletes the volumeset, after a final snapshot from 1.5.0) and reinstall.
- **Two different `internalAccess` blocks.** `internalAccess` is the database; `phpMyAdmin.internalAccess`
  is the console. Before 1.4.0 the console had **no** access knob at all and was hardcoded public — that
  was the security defect 1.4.0 fixes.
- **Root is deliberately in its own secret.** The application credentials get shared with app workloads
  and teammates; bundling root in the same dictionary would ship root along with them.
- **phpMyAdmin ignores `MYSQL_ROOT_PASSWORD`.** The upstream image never reads it (only `PMA_USER`/
  `PMA_PASSWORD` pre-fill a login). Versions before 1.4.0 passed it anyway, which bought nothing and
  cost the console a `reveal` grant on the root password. It is gone; the console has no identity now.
- **`enablePhpMyAdmin` and the whole `config` block were removed in 1.4.0.** Setting either fails at
  render with a message naming the replacement, rather than silently ignoring a password the user set.
- **Probes use `mariadb-admin`, not `mysqladmin`.** MariaDB 11 renamed the client binaries; a probe
  copied from the mysql template will fail on this image.
- **The backup job now passes `MYSQL_DATABASE`** (new in 1.4.0, matching mysql 1.4.3). Earlier versions
  did not, so the dump relied on the image's own default.

## History

- **1.5.1** (2026-12-29) — `image` pinned to `mariadb:11.8.10` (11.8 LTS, supported to 2028-06-04) instead of the
  floating `mariadb:11`; same digest the `11` tag carried on 2026-12-29, so upgrading from 1.5.0 changes no server
  version. CI baseline 1.5.1 upgrades from 1.5.0; new check `server-version-pinned`.
- **1.5.0** (2026-11-25) — the volume set gets a whole `snapshots` block for the first time (work item 5219):
  `createFinalSnapshot: true` plus `volumeset.snapshots.schedule` (daily 03:00 UTC) and `retentionDuration` (7d).
  Through 1.4.1 no snapshot was ever taken, not even on uninstall. CI baseline 1.5.0 upgrades from 1.4.1.
- **1.4.0** (2026-08-17) — credentials became two prerequisite secrets; phpMyAdmin defaults off, gains
  its own `publicAccess`/`internalAccess` knobs and a pinned image; template-created secret removed;
  backup job passes `MYSQL_DATABASE`.
- **1.3.2** — backup images moved to ghcr.
- **`aws::ReadOnlyAccess` was removed from the backup identity in 1.4.1.** It granted read access to every bucket in the AWS account and contains no write actions, so it was never carrying the backup — what it did carry was account-wide read. The identity is now `cpln-connector` plus the user's bucket-scoped policy only. The documented IAM policy was widened to ten actions at the same time, because `ReadOnlyAccess` had been silently supplying any read action a user's policy omitted; **an upgrading user must update their IAM policy first**.
- **1.5.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.
- **Upgrade from 1.3.x can stall (platform race, also in 1.4.x):** moving onto the credential secrets with the reveal policy granted in the same apply can leave the workload paused on "not allowed to reveal the secret"; `cpln workload force-redeployment` resumes it. README upgrade note; the E2E 1.3.2 row is a knownIssue (ruling 2026-11-25).

## 1.6.0 (2026-12-31, work item 6113)

Defaults render as 1.5.1 apart from the drift fix below. Backup image `mysql-backup:2.0.0` (was 1.0.0): one image for MySQL and MariaDB that asks the server which it is and uses that vendor's dump client. Every backup is checked while it is written and gets a `.manifest.json` next to it; the dump now holds stored routines and events. Still one database per backup (the `database` of the credentials secret) and no user accounts.

- **`backup.provider: volume`**: dumps go to a shared volume set `{release}-maria-dumps`, folder `{release}-maria`. No bucket, cloud account, credential or outbound access. The backup job prunes after each backup (`backup.retention.keepDaily` 7, `keepWeekly` 4, `maxAgeHours` 36; `volume` only, always on). Bucket backups still rely on a bucket lifecycle rule.
- **`backup.volume.capacity`** (10), **`keepOnUninstall`** (true: the volume set stays after uninstall and is billed until deleted), **`existingVolumeset`** ("": mount an existing one, to reinstall under the same name or to restore another release's backups).
- **Restore job** `{release}-db-restore` (suspended cron, present whenever backups are on, for every destination): `cpln workload cron start {release}-db-restore --gvc G --location L`, options by `--env` (`RESTORE_DUMP`, `RESTORE_FROM`, `RESTORE_ALLOW_UNVERIFIED`, `RESTORE_ALLOW_NONEMPTY`). It refuses a database that already holds tables, a dump from a newer release series, and a dump from the other vendor. The name is short on purpose: it is not longer than the backup job's, so a release name that fits today still fits.
- **`capacityAI`** (false) on the database workload. With it on the platform accepts a minimum far below the maximum; switching it restarts the database.
- **Drift fix:** the database workload now declares the full `defaultOptions.autoscaling` block (`maxConcurrency`, `scaleToZeroDelay`, `target`), which the API was filling in. No behaviour change.

Support notes:
- The restore brings the database back under the name it had. A new release whose secret names another database gets the restored one beside its own, and its application user has no rights on it: use the same `database` value.
- The backup and restore jobs connect as root over the internal network like any workload: with `internalAccess.type: none` they cannot connect, and with `workload-list` both job workloads must be in the list (the wizard offers to add them).
- `RESTORE FAILED: no verified backup in ...` on a new release = its own folder is empty; the message lists the other folders, pass one as `RESTORE_FROM`.
- `Disk quota exceeded` = volume full: `cpln volumeset expand {release}-maria-dumps --gvc G --location L --new-size N`.
- A values file that pins `backup.image` to 1.0.0 keeps working for bucket backups, but the restore job cannot run and `volume` is refused by the wizard.

Tested live (2026-12-31): volume backup; database dropped and restored by the restore job (rows, checksum and a stored routine equal); rendered vs stored clean; second no-op upgrade all `Unchanged`. Relies on the mysql round for the cross-release restore and Capacity AI. Not run live: backup and restore on a bucket with the new image (the image's CI covers an S3-compatible store).

