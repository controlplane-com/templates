# mysql-highly-available — Maintainer Briefing

## What it is
- MySQL Community 9.7 LTS as an InnoDB Cluster (MySQL's built-in HA: single-primary Group Replication plus MySQL Router). GPLv2: free to run, nothing to buy or register.
- Replaces managed Multi-AZ MySQL (RDS, Cloud SQL HA). Percona XtraBackup (free, GPLv2) takes physical full backups; continuous binlog shipping to S3 gives point-in-time restore.
- Images: `mysql:9.7.4.1` (official), `container-registry.oracle.com/mysql/community-router:9.7.1` (Oracle's own registry; Docker Hub stopped at 8.0.32), `percona/percona-xtrabackup:9.7.2-3`. No image of ours.
- The single-instance `mysql` template points here through `pickInsteadIf`.

## Common use cases
- Production MySQL for WordPress, Magento or custom apps that must survive a member failure.
- Restore to "just before the bad deploy" from continuous binlogs.
- Cross-account backups (a bucket in another AWS account, or an existing IAM role) are planned for a later version.

## Architecture on cpln
| resource | purpose |
|---|---|
| `{rel}-mysql-ha` (stateful ×3, replicaDirect) | Group Replication members (MYSQL communication stack, port 3306 only); one primary |
| `{rel}-mysql-ha-router` (standard ×2) | MySQL Router: 3306 → primary, 3307 → secondaries; bootstraps on every start |
| `{rel}-mysql-ha-vs` | one ext4 volume per member, daily snapshots |
| `backup` sidecar (optional) | XtraBackup full backups + binlog shipping to S3; drives restore on replica-0 of a new release |
| `{rel}-mysql-ha-backup-cleanup` (cron, optional) | retention with its own delete-capable policy |
| 3 identities + 3 policies | members, Router and cleanup each reveal only what they mount |
- One location only (wizard `maxLocations: 1`). A majority certifies every commit, so failover loses no acknowledged write.
- Measured: unplanned primary loss → new primary through Router in 24 s; a rolling restart hands the primary off first (longest write gap 0.8 s, 0 failed writes of 799).

## Key knobs (shipped 1.0.0 defaults)
`replicas` (3; 3/5/7) · `multiZone` (false) · `innodbBufferPoolSize` (768M) · `router.replicas` (2) · `internalAccess` (same-gvc, Router only) · `backup.enabled` (false) / `intervalSeconds` (86400) / `binlogFlushSeconds` (60 = RPO) · `backup.aws.{bucket,region,cloudAccountName,policyName,prefix}` · `backup.retention.*` (off; `dryRun` true) · `backup.restore.*` (new release only)

## Troubleshooting / considerations
- Three prerequisite secrets (app credentials dictionary, root opaque, router opaque). A missing one shows in `get-deployments … status.versions[].message`.
- Apps connect to the Router, never the members; the members' firewall follows `internalAccess` (plus the release itself). `workload-list`/`none` delay Router's first start by a few minutes (platform admits new workloads slowly).
- Members grow their own volume before a clone (`exec.expandVolume` policy on the volume set) and log WARN/ERROR as the disk fills; redo 1 GiB and binlog compression on.
- `mysqlsh` must be run with `--defaults-file` pointing at the root option file: without it it auto-connects to `/etc/my.cnf`'s socket as OS root and fails before running anything (cost one test round).
- Backup sidecar runs as uid 1001 while mysqld is 999: `filesystemGroupId: 999` makes the data files group-readable. The AWS CLI needs `HOME=/tmp` (the image's home is not writable; assumed-role credentials are cached there).
- A backup counts only once its non-empty `manifest.json` is written last; restore and cleanup both ignore anything else. Orphaned full-backup objects without a manifest are never deleted by the cleanup job.
- Losing 2 of 3 members stops writes. `forceQuorumUsingPartitionOf` stays a manual decision.
- Never turn `multiZone` off once on (wizard rule over `oldSelf`; README says so).
- Restore = new release with `backup.restore.*`; `fromPrefix` must differ from its own prefix. It replays one binlog stream (the freshest that covers the backup) to `targetTime` (UTC), then forms a new cluster and applies this release's passwords.
- Password rotation: `ALTER USER` through Router, update the secret, then `cpln workload force-redeployment`.
- Image pins move together (server, Router, XtraBackup 9.7.x). A data directory from another series is held at boot.
- v1 scope: S3 only (GCS needs gcloud, absent from the XtraBackup image; follow-up). Cross-account backups (`roleName`/`assumeRoleArn`) are planned for a later version.
