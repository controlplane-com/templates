# YugabyteDB — Maintainer Briefing

Latest: 1.0.0 (new template).

## What it is
- YugabyteDB 2025.2.9.1 (LTS series): distributed SQL that serves a PostgreSQL 15-compatible API (YSQL, port 5433) and a Cassandra-compatible API (YCQL, port 9042) from one Raft-replicated cluster. Apache-2.0 for the database; nothing paid or gated in what we ship (YugabyteDB Anywhere and Aeon, the paid control planes, are not used).
- Image: official `yugabytedb/yugabyte:2025.2.9.1-b3` (AlmaLinux 8, runs as root, tini entrypoint; has curl, python3, ysqlsh, ycqlsh, yb-admin). We run `yb-master` / `yb-tserver` directly, not the `yugabyted` wrapper or its UI.
- Backup image: our own `ghcr.io/controlplane-com/backup-images/yugabytedb-backup:2025.2.9.1` (server image + AWS CLI v2 + gcloud, `ysql_dumpall | gzip` streamed to S3/GCS via a `.partial` object). Built locally only; NOT published yet.
- Icon: the Y mark from yugabyte.com's `safari-pinned.svg`, colored #FF5F3B, 512×512 transparent.

## Common use cases
- A PostgreSQL-compatible database that scales out and tolerates a node loss (one location), and, in three locations at RF 3, survives losing a location (proven live 2026-12-04, see below) — replaces Aurora PostgreSQL / Spanner-style managed services.
- One cluster for both SQL apps and Cassandra-style wide-column apps (replaces Amazon Keyspaces / a separate Cassandra).
- Alternative to cockroach (Postgres wire, no Cassandra API, no passwords) and tidb (MySQL wire).

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-yugabytedb-master` stateful | `replicationFactor` masters, split over `locations` remainder-first (tidb rule), `replicaDirect` |
| `{release}-yugabytedb-tserver` stateful | `tserverReplicas` per location; YSQL 5433, YCQL 9042, RPC 9100, UI 9000 |
| two volumesets | `xfs`, master 10 GiB / tserver 20 GiB, daily snapshots 7d, tserver autoscaling optional |
| `-identity` + `-policy` | `reveal` on exactly `credentialsSecretName` (backup identity is a 2nd principal) |
| `-gvc-policy` | `view` on the install GVC (`targetKind: gvc`), for the boot location check |
| `-backup` cron (optional) | runs in `backup.location` only; own identity `-backup-{provider}-identity` (AWS policyRef / GCP objectAdmin on the bucket; the provider in the name drops the old grant on a switch); allowed on the tserver firewall only |

- Each server broadcasts `replica-N.{workload}.{loc}.{gvc}.cpln.local` binds RPC to it, pinned to the pod IP in /etc/hosts. Placement = cloud `cpln`, region = zone = location; tserver replica 0 of the first location runs `modify_placement_info` once, then sets the YCQL `cassandra` password (first: needs masters + 1 tserver only), then the YSQL superuser/app role/database from the secret (env `YBTPL_*`, never in argv), at every start.
- Three-layer GVC defence: render `fail` on a `gvc` key; `defaultOptions` 0/0 + full `localOptions`; boot GVC read (FATAL on a fresh data dir, WARNING with data). A server running in an unlisted location exits.
- Readiness is quorum-independent (`/dev/tcp`: master 7100; tserver 9100 + 5433, plus `/tmp/ybtpl-ycql-gate`, set once YCQL refuses the default password). No liveness probe. Memory hard limit = 85% of the container memory (Mi/Gi only).

**Key knobs:** `locations` (set fixed after install; tservers per location changeable) · `replicationFactor` (1/3/5/7, fixed) · `credentialsSecretName` (dictionary `superuserPassword`/`username`/`password`/`database`) · `ycql.enabled` (true) · `resources.master` 1/2Gi, `resources.tserver` 2/4Gi (≥2Gi) · `multiZone` (false; never off once on) · `volumeset.*` · `internal_access` (tservers; masters accept own release only) · `external_access` outbound CIDRs · `backup.*` (off).

## Troubleshooting / considerations
- Location loss (proven 2026-12-04, test-gvc temporarily aws-us-east-1/us-east-2/us-west-2, 1 master + 1 tserver per location, RF 3): every YSQL and YCQL tablet had a replica in each location (T07). Suspending us-west-2's master and tserver (`localOptions[].suspend`) caused 0 failed YSQL or YCQL write+read requests from us-east-1; the longest gap between successes was 5 s against a 2-3 s baseline, i.e. ≤ ~3 s of stall during leader re-election. On resume both servers rejoined ALIVE within 1 min and every tablet was again in all three locations. Drift on the three-loc shape: clean.
- No default-password window (proven 2026-12-04, fresh RF3 install, polled from another workload every ~3 s): YSQL hba rejects remote `yugabyte` until bootstrap grants it `ybtpl_credentials_applied` (after ALTER ROLE); tservers turn ready only after YCQL refuses `cassandra/cassandra`. Gate opened ~4 s after YSQL came up on tserver-0; no ordered-start deadlock.
- Missing secret: no logs at all; `get-deployments … -o yaml` → `status.versions[].message` names it. Creating it self-recovers within ~10 min; force-redeployment is faster.
- Bootstrap log lines on tserver replica 0: `bootstrap FAILED: <step>` (placement, credentials, ysql-credentials) retries every 5 s; `bootstrap WARNING: ycql-password` = the cassandra role accepts neither the secret's password nor the default (a rotated secret: YCQL has no trusted local login, so change it with ycqlsh first).
- Rotation: change the YCQL password with ycqlsh first, then update the secret and force-redeploy the tserver workload (secret first = each tserver waits 2 min at the YCQL gate, logs a WARNING). A restored dump carries the source cluster's role passwords until the next tserver restart.
- Scale-down: `change_blacklist ADD` + `get_load_move_completion` = 100 first; remaining tservers ≥ RF; `change_blacklist REMOVE` afterwards.
- Backups are logical, YSQL only; restore = `ysqlsh -f` into a fresh release (`already exists` errors for the release-created roles/db are expected). No PITR (deferred), no pooler (YSQL Connection Manager off), no yugabyted UI.
- Extensions: pgcrypto, uuid-ossp, hstore, pg_stat_statements, vector verified locally; PostGIS/TimescaleDB unsupported.
- Master (7000) UI unauthenticated, reachable only from the release and via port-forward; tserver (9000) UI unauthenticated and reachable by whatever `internal_access` allows (workload firewalls are per workload, not per port).
- Status: built and probed locally (docker, fake API); NOT yet tested live on Control Plane. See build-notes-yugabytedb.md for the open live rows.
