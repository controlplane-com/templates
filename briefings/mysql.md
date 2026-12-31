# mysql — maintainer briefing

**What it is.** A single-instance MySQL on a persistent volume, with two optional extras: a phpMyAdmin
web console and a `cron` job that dumps to S3, GCS or a volume set in the GVC (with a restore job). Not a cluster — one replica, one volume, no
replication. For HA PostgreSQL-style shapes the catalog has `postgres-highly-available` and
`postgres-multi-location`; there is no MySQL equivalent.

**Common use cases.** The application database behind a WordPress/PHP/Rails app in the same GVC; a
drop-in MySQL for teams migrating off RDS; a scratch database for development GVCs.

## Architecture

| Resource | Kind | Notes |
|---|---|---|
| `{release}-mysql` | workload (`stateful`) | MySQL on tcp/3306, `minScale`/`maxScale` pinned to 1 |
| `{release}-mysql-vs` | volumeset | `ext4`, mounted at `/var/lib/mysql`, `general-purpose-ssd`; daily snapshots kept 7 d + a final snapshot on delete from 1.6.0 (no `snapshots` block through 1.5.2) |
| `{release}-mysql-identity` | identity | carries the AWS/GCP cloud-account binding when backups go to a bucket |
| `{release}-mysql-policy` | policy | `reveal` on exactly the two user-created credential secrets |
| `{release}-mysql-phpmyadmin` | workload (`serverless`) | optional, OFF by default; no identity, reads no secret |
| `{release}-mysql-backup` | workload (`cron`) | optional; `mysqldump` to S3/GCS on a schedule |

The chart creates **no secret of its own** (since 1.5.0). Bucket names, regions and prefixes are plain
env values on the backup job — they are not credentials; bucket access comes from the identity binding.

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `mysql:9` | any MySQL major works, including with the backup image |
| `credentialsSecretName` | `my-mysql-credentials` | **prerequisite** `dictionary` secret: `username`, `password`, `database` |
| `rootPasswordSecretName` | `my-mysql-root-password` | **prerequisite** `opaque` secret (`encoding: plain`) |
| `resources` | 100m/400m cpu, 128Mi/512Mi mem | `minCpu`/`maxCpu`/`minMemory`/`maxMemory`; 400m/100m is exactly the 4:1 cap |
| `internalAccess.type` | `same-gvc` | governs the **database** only |
| `volumeset.capacity` | `10` | GiB, minimum 10; optional autoscaling block |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | `""` = no scheduled snapshots; more often than hourly fails at render (`mysql.validateSnapshots`, mirrored in the wizard) |
| `phpMyAdmin.enabled` | `false` | console is opt-in |
| `phpMyAdmin.image` | `phpmyadmin:5.2.3-apache` | official Docker library image, pinned |
| `phpMyAdmin.publicAccess.enabled` | `false` | true = login form on the public internet |
| `phpMyAdmin.internalAccess.type` | `same-gvc` | separate from the database's knob |
| `backup.enabled` | `false` | `provider` is `aws`, `gcp` or `volume` (`backup.volume.*`, `backup.retention.*`) |
| `capacityAI` | `false` | on the database workload; switching restarts it |

## Troubleshooting traps

- **Upgrading from 1.1.x or older loses the data.** 1.2.0 renamed the workload and volume set (`{release}` → `{release}-mysql` / `-mysql-vs`), so `helm upgrade` starts on an empty volume and removes the old one. Proven by the e2e CI (5161). Maintainer ruling 2026-10-26: keep today's names, no chart fix; the README tells users to install a new release and move the data. No customer has been seen upgrading these.

- **Both prerequisite secrets must exist before install.** Missing either leaves the workload wedged on
  an unresolvable `cpln://secret/...` reference — it looks like a crash, it is a missing secret.
- **Credentials are only honoured when the volume is first initialized.** Rotating the secret and
  redeploying does nothing; the data directory keeps the original passwords. Change them with
  `ALTER USER`, or uninstall (which deletes the volumeset, after a final snapshot from 1.6.0) and reinstall.
- **Two different `internalAccess` blocks.** `internalAccess` is the database; `phpMyAdmin.internalAccess`
  is the console. Before 1.5.0 the console had **no** access knob at all and was hardcoded public — that
  was the security defect 1.5.0 fixes.
- **Root is deliberately in its own secret.** The application credentials get shared with app workloads
  and teammates; bundling root in the same dictionary would ship root along with them.
- **phpMyAdmin ignores `MYSQL_ROOT_PASSWORD`.** The upstream image never reads it (only `PMA_USER`/
  `PMA_PASSWORD` pre-fill a login). Versions before 1.5.0 passed it anyway, which bought nothing and
  cost the console a `reveal` grant on the root password. It is gone; the console has no identity now.
- **`enablePhpMyAdmin` and the whole `config` block were removed in 1.5.0.** Setting either fails at
  render with a message naming the replacement, rather than silently ignoring a password the user set.
- **One replica only.** `defaultOptions.autoscaling` pins min=max=1 and the volumeset is single-mount.
- **`defaultOptions` is declared in full on every workload (1.5.2).** A partial `autoscaling` block is
  completed by the API (`maxConcurrency: 0`, `scaleToZeroDelay: 300`, `target: 95`, measured on the MySQL
  workload through ghost's bundled copy), and the Console's Drift tab then shows the release drifting on a
  default install. Do not trim these back to the three keys that matter; they are there so rendered == stored.
- **Wizard (1.5.2 onward):** Credentials → Server → Storage → Network → Admin console → Backups. Both secrets
  are prerequisite pickers with Create; every `fail` define is mirrored; upgrades from 1.4.x drop the
  `config.*`/`enablePhpMyAdmin` values with notes.

## History

- **1.6.0** (2026-11-25) — the volume set gets a whole `snapshots` block for the first time (work item 5219):
  `createFinalSnapshot: true` plus `volumeset.snapshots.schedule` (daily 03:00 UTC) and `retentionDuration` (7d).
  Through 1.5.2 no snapshot was ever taken, not even on uninstall. CI baseline 1.6.0 upgrades from 1.5.2.
  ghost still bundles 1.5.2.
- **1.5.0** (2026-08-17) — credentials became two prerequisite secrets; phpMyAdmin defaults off, gains
  its own `publicAccess`/`internalAccess` knobs and a pinned image; template-created secret removed.
- **1.4.3** — backup job passes `MYSQL_DATABASE`; schedule quoted.
- **1.5.2** (2026-10-21) — drift fix: declares the `defaultOptions` fields the API backfills on the MySQL
  and phpMyAdmin workloads; first version with a `wizard.yaml`. Nothing else changes; ghost 1.3.0 bundles it.
- **`aws::ReadOnlyAccess` was removed from the backup identity in 1.5.1.** It granted read access to every bucket in the AWS account and contains no write actions, so it was never carrying the backup — what it did carry was account-wide read. The identity is now `cpln-connector` plus the user's bucket-scoped policy only. The documented IAM policy was widened to ten actions at the same time, because `ReadOnlyAccess` had been silently supplying any read action a user's policy omitted; **an upgrading user must update their IAM policy first**.
- **1.6.0:** `cpln-connector` dropped from the identity's AWS `policyRefs` (ruling 2026-11-20: unnecessary, over-grants IAM role creation); only the user's scoped policy remains.

## 1.7.0 (2026-12-31, work item 6113)

Defaults render as 1.6.0. Backup image `mysql-backup:2.0.0` (was 1.0.0): one image for MySQL and MariaDB that asks the server which it is and uses that vendor's dump client. Every backup is checked while it is written and gets a `.manifest.json` next to it; the dump now holds stored routines and events. Still one database per backup (the `database` of the credentials secret) and no user accounts.

- **`backup.provider: volume`**: dumps go to a shared volume set `{release}-mysql-dumps`, folder `{release}-mysql`. No bucket, cloud account, credential or outbound access. The backup job prunes after each backup (`backup.retention.keepDaily` 7, `keepWeekly` 4, `maxAgeHours` 36; `volume` only, always on). Bucket backups still rely on a bucket lifecycle rule.
- **`backup.volume.capacity`** (10), **`keepOnUninstall`** (true: the volume set stays after uninstall and is billed until deleted), **`existingVolumeset`** ("": mount an existing one, to reinstall under the same name or to restore another release's backups).
- **Restore job** `{release}-db-restore` (suspended cron, present whenever backups are on, for every destination): `cpln workload cron start {release}-db-restore --gvc G --location L`, options by `--env` (`RESTORE_DUMP`, `RESTORE_FROM`, `RESTORE_ALLOW_UNVERIFIED`, `RESTORE_ALLOW_NONEMPTY`). It refuses a database that already holds tables, a dump from a newer release series, and a dump from the other vendor. The name is short on purpose: it is not longer than the backup job's, so a release name that fits today still fits.
- **`capacityAI`** (false) on the database workload. With it on the platform accepts a minimum far below the maximum; switching it restarts the database.

Support notes:
- The restore brings the database back under the name it had. A new release whose secret names another database gets the restored one beside its own, and its application user has no rights on it: use the same `database` value.
- The backup and restore jobs connect as root over the internal network like any workload: with `internalAccess.type: none` they cannot connect, and with `workload-list` both job workloads must be in the list (the wizard offers to add them).
- `RESTORE FAILED: no verified backup in ...` on a new release = its own folder is empty; the message lists the other folders, pass one as `RESTORE_FROM`.
- `Disk quota exceeded` = volume full: `cpln volumeset expand {release}-mysql-dumps --gvc G --location L --new-size N`.
- A values file that pins `backup.image` to 1.0.0 keeps working for bucket backups, but the restore job cannot run and `volume` is refused by the wizard.

Tested live (2026-12-31): volume backup; database dropped and restored by the restore job (rows, checksum and a stored routine equal); restore into a second release with other passwords through `existingVolumeset` + `RESTORE_FROM`; non-empty target refused; Capacity AI on by upgrade with a floor past 4:1 (refused without it); rendered vs stored clean; second no-op upgrade all `Unchanged`. Not run live: backup and restore on a bucket with the new image (the image's CI covers an S3-compatible store).

