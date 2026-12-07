# Apache Spark — Maintainer Briefing

## What it is
- Apache Spark **standalone** cluster: a master (cluster manager + Web UI), a horizontally-scalable worker tier, an optional Spark Connect gRPC server, and an optional object-storage-backed History Server. Image `apache/spark:4.0.4-scala2.13-java17-python3-ubuntu` (USER 185).
- License: Apache-2.0 (permissive OSS — no paid edition, nothing gated, no registration).
- Distributed data-processing engine for batch ETL, large-scale transforms, and SQL/DataFrame analytics.

## Common use cases
- Batch ETL / large-scale data transformation over a shared cluster.
- Ad-hoc SQL / DataFrame analytics (PySpark, spark-sql) from a client in the GVC.
- Remote/thin-client job submission via Spark Connect (`sc://…:15002`, optional).
- Post-hoc job analysis via the History Server (completed apps read from a bucket).

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-spark-master` (standard, 1 replica, :8080 http, :7077 tcp) | cluster manager + Web UI + RPC |
| `{release}-spark-worker` (standard, `workers.replicas`, :8081 tcp, :7078 tcp) | executor host tier |
| `{release}-spark-connect` (standard, :15002 grpc) | optional Connect server (default off) |
| `{release}-spark-history` (standard, :18080 http) | optional History Server (default off, needs a bucket) |
| secret `{release}-spark-conf` (opaque, `encoding: plain`) | rendered `spark-defaults.conf` — reverse proxy, pinned ports, event-log/S3A config. **Always rendered** (base config), not conditional |
| identity + policy (one shared pair) | `reveal` on the conf secret; carries the AWS/GCP cloud-account binding when `historyServer.enabled` |

- Standard workloads, **no volumeset, no GVC created**. Only the master (and optionally the history) UI needs ingress; private by default. The S3/GCS bucket + cloud account are **user-created prerequisites** when the History Server is on.
- Ports 8080/8081/7077/7078/7071/7072/7079/4040/15002/18080 all clear the reserved-port set.

## Key knobs (shipped defaults)
| Knob | Default | Meaning |
|---|---|---|
| `image` | `apache/spark:4.0.4-scala2.13-java17-python3-ubuntu` | one image, all tiers; `appVersion` tracks it |
| `workers.replicas` | `1` | >1 forms a multi-worker cluster (proven — tasks spread across replicas) |
| `workers.cores` / `workers.memory` | `2` / `2g` | resources each worker offers; keep `memory` below `workers.maxMemory` |
| `master/workers/connect/historyServer.{minCpu,maxCpu,minMemory,maxMemory}` | 250m–2 / 512Mi–4Gi | per-tier reservation+limit (maxCpu→cpu, maxMemory→memory) |
| `connect.enabled` | `false` | Spark Connect gRPC server on :15002 |
| `historyServer.enabled` | `false` | History Server :18080 — requires `storage.*` + a real bucket |
| `storage.provider` / `bucket` / `prefix` / `region` / `cloudAccountName` / `policyName` | `aws` / placeholders | keyless (UCI) event-log store; `region`+`policyName` are aws-only |
| `sparkDefaults` | `{}` | extra `key: value` merged verbatim into spark-defaults.conf |
| `internalAccess.type` / `.workloads` | `same-gvc` / — | `same-gvc` \| `same-org` \| `workload-list` |
| `publicAccess.allowedCIDRs` | `[]` | IP ranges that may open the **unauthenticated** master + history UIs on `*.cpln.app`; empty = private. `/0`, IPv4 broader than `/8`, IPv6 broader than `/32` refused at render (2.0.0; replaced `publicAccess.enabled`) |

## Frozen pins (build-verified)
- Image `apache/spark:4.0.4-scala2.13-java17-python3-ubuntu` (Docker Hub tag confirmed present).
- S3A/AWS: `org.apache.hadoop:hadoop-aws:3.4.1` + `software.amazon.awssdk:bundle:2.24.6` (the exact `<aws-java-sdk-v2.version>` from hadoop-project 3.4.1's POM). The bundle is **558 MB** but downloads from Maven Central in ~3.5 s from AWS us-east-1.
- GCS: `com.google.cloud.bigdataoss:gcs-connector:hadoop3-2.2.29-shaded` (resolves on Maven Central; GCS write→read-back verified end-to-end — see below).

## Troubleshooting / considerations
- **No authentication anywhere** — every Web UI and the cluster port are open to whoever can reach them. Keep `publicAccess.allowedCIDRs` empty; reach UIs via `cpln port-forward {release}-spark-master 8080:8080 --gvc {gvc}`.
- **2.0.0 (security ticket 5622): public Web UIs need a CIDR allowlist.** `publicAccess.enabled: true` (1.x, opened the UIs to `0.0.0.0/0`) now fails at render with a migration message; `enabled: false` is ignored. A non-empty `publicAccess.allowedCIDRs` renders the list as `inboundAllowCIDR` on master + history and writes `spark.ui.killEnabled false` and `spark.master.ui.decommission.allow.mode DENY` into spark-defaults.conf; `sparkDefaults` that re-enable either, or set `spark.master.rest.enabled`, are refused while public. Only the canonical endpoint (the UI port) is public: 7077/7071/7072/4040/15002 stay internal. Jobs submitted from outside the template's workloads read no spark-defaults.conf, so they need `--conf spark.ui.killEnabled=false` themselves (README). Wizard: field rules mirror every fail; a drop migration removes `publicAccess.enabled` on upgrade with a note.
- **Daemon UIs bind `0.0.0.0`; RPC advertises the pod IP via `--host`.** This is deliberate: `SPARK_LOCAL_IP` is left **unset** so the Web UI is reachable over both the mesh and port-forward (loopback). Setting `SPARK_LOCAL_IP` binds the UI to the pod IP only and **breaks port-forward** — do not "restore" it.
- **A driver MUST set `spark.driver.host` to its pod IP** (README Submitting jobs). Without it Spark reverse-resolves `SPARK_LOCAL_IP` to a non-routable pod hostname, executors cannot connect back, and the app crash-loops relaunching executors (looks like a resource problem, is a networking one).
- **History Server crash-loops if the bucket does not exist** (`UnknownStoreException`/`NoSuchBucket`) — the bucket must exist before enabling it. An empty History list is normal until a job completes.
- **An upgrade that restarts the master detaches Spark Connect** (measured 2026-10-26, wizard-verifier round): the new Connect replica registers with the outgoing master, then logs `waiting for master to reconnect...` and never re-registers — `ready: true` for 8+ min while the master shows no Connect app. `cpln workload force-redeployment {release}-spark-connect` fixes it in <30 s. Standalone mode has no recovery mode, so an app does not carry over to a new master. README + wizard carry the step; the real fix (a Connect liveness probe tied to master registration) is for the next chart version.
- **Connect clients need `pandas`/`pyarrow`/`grpcio`** — the `apache/spark` image ships only the server side; a PySpark Connect client installs `pyspark[connect]` separately.
- **Provider switch (aws↔gcp) needs a fresh install**, not an upgrade — identity cloud-binding blocks never clear on update (CLAUDE.md).
- **`internalAccess.type: workload-list` must include the cluster's own workloads** — master/worker/connect address each other over the GVC network. `same-gvc` (default) avoids this.
- **REST submission port 6066 is intentionally never enabled** (unauthenticated remote code): not declared as a port, and `spark.master.rest.enabled` in `sparkDefaults` is refused while the UIs are public. Submit via `spark://…:7077` or Spark Connect.
- **Master loss = minutes of downtime, not data loss** — no Master HA in v1 (out of scope).
- **Multi-location GVC is unaddressed.** No `localOptions`/placement pinning, so a GVC with several locations runs a master (and every tier) per location. Docs + README say install into a single-location GVC; a chart guard is a follow-up candidate.
- **GCP roles are two different grants:** the cloud account's service account needs `roles/storage.admin` (to create the bucket binding); the chart binds the workload identity to `roles/storage.objectAdmin` on the bucket. The README previously conflated them as "Storage Admin (`roles/storage.objectAdmin`)" (corrected 2026-10-01).
- **`cpln-connector` removed from the workload identity in 1.0.1** (work item 5619): it let a workload attach any policy to its own org-tagged AWS role. The identity carries only the user's bucket-scoped policy; an upgrade drops it from the existing identity with no action needed.

## Test evidence (2026-09-25, test-gvc, aws-us-east-1)
- Core: master + single worker register (Master JSON `aliveworkers=1`); SparkPi completed (`Pi is roughly 3.14`), 20 tasks on the worker.
- `workers.replicas: 2`: both ALIVE; SparkPi tasks split across both worker pod IPs (97 / 103).
- `connect.enabled`: PySpark Connect client from a GVC workload → `spark.range(1000).count() == 1000`.
- Reverse proxy: `GET /proxy/{workerId}/` through the master (port-forward) → 200 with worker UI content.
- History Server write→read-back: **PROVEN end-to-end on BOTH AWS and GCS** (2026-09-25, `cpln-test-bucket`). A completed SparkPi wrote a finalized event log to the bucket (keyless: identity cloud-account creds vended into S3A/GCS-connector) and the History Server read it back and listed the app via `/api/v1/applications` (`completed:true`, real duration). Keyless auth proven at both auth and data level.
- **History Server log-dir seed:** an object-storage prefix does not exist until an object lives under it, and the daemon hard-fails on a missing log dir. The history workload seeds it at boot: `FsShell -mkdir -p "$LOGDIR"` then verifies with `-test -d` (a pure read — `-touchz`/`-put` can't be used, their `create()` requires the parent), wrapped in a retry loop that also rides out the ~1-2 min it takes keyless creds (IMDS/ADC) to materialize on a fresh install (else it crash-loops re-downloading the connector jars). FsShell needs a Hadoop conf dir, so an empty `/tmp/hconf/core-site.xml` + the fs settings are passed via `-D`.
- **Reverse-proxy UI cross-links on public access:** under `spark.ui.reverseProxy`, Spark builds cross-node links (a worker's "Back to Master", proxied app UIs) as ABSOLUTE URLs from the master's internal `*.cpln.local` host → `DNS_PROBE_FINISHED_NXDOMAIN` in a browser. Fixed by setting `spark.ui.reverseProxyUrl` to the master's PUBLIC canonical endpoint on master + worker (`SPARK_DAEMON_JAVA_OPTS`) and the Connect server (`--conf`), gated on a non-empty `publicAccess.allowedCIDRs` (was `publicAccess.enabled` before 2.0.0); workers/connect derive the master's public URL by swapping the workload-name prefix of their own `CPLN_GLOBAL_ENDPOINT`. A user-submitted job's own `:4040` UI still needs `--conf spark.ui.reverseProxyUrl=<master public>` on submit (documented).
- **sparkDefaults render:** values are emitted raw, NOT `| quote` — `spark-defaults.conf` does not strip surrounding quotes, so a quoted numeric (`spark.sql.shuffle.partitions "7"`) reaches Spark as a string and breaks every SQL/DataFrame session. Fixed + re-tested.
- All `internalAccess` options (same-gvc, workload-list, same-org) and worker scale-up/down verified; teardown clean (no volumesets).
  - **Write-path note:** daemons get the S3A jars from `SPARK_DIST_CLASSPATH` (prelude); user submits from a fresh exec shell get them from `spark.{driver,executor}.extraClassPath` in the mounted spark-defaults.conf — a shell-scoped `SPARK_DIST_CLASSPATH` alone would NOT reach an exec-shell driver.
- Drift gate: no-op `helm upgrade` on the default config → every resource `Unchanged`.
- **E2E from 2.0.0:** a `public` variant (`allowedCIDRs: [203.0.113.10/32]`) proves a driver in the cluster reads `spark.ui.killEnabled false` and the master answers a loopback decommission POST with 405; the default install is the control (`unset`, 404).
- **Drift: clean from 1.0.1** — every HTTP probe declares `scheme: HTTP` and every probe `successThreshold: 1`, as the API stores them. E2E: `spark/tests/` from 1.0.1 (master + one worker, SparkPi on the cluster, upgrade from 1.0.0); `driftBlocks: true`.
