# Apache Spark

Deploys an Apache Spark standalone cluster — a master (cluster manager + Web UI), a horizontally-scalable worker tier, an optional Spark Connect gRPC server, and an optional object-storage-backed History Server. A distributed engine for batch ETL, large-scale data transformation, and SQL/DataFrame analytics.

## Architecture

- **Master** — cluster manager and Web UI (:8080), cluster RPC (:7077). Fixed single replica.
- **Worker** — executor host tier, Web UI (:8081). `workers.replicas` (default 1); >1 forms a multi-worker cluster.
- **Spark Connect** (optional) — gRPC server (:15002) for thin/remote client submission. Default off.
- **History Server** (optional) — Web UI (:18080) that reads completed applications' event logs back from an S3/GCS bucket. Default off; requires object storage.
- **identity + policy** — shared by all workloads; carries the cloud-account binding (keyless) when the History Server is on, and `reveal` on the rendered config secret.
- **config secret** — a rendered `spark-defaults.conf` (reverse proxy, pinned RPC ports, event-log + S3A config).

No GVC and no persistent volume are created. Every workload runs in each location of the GVC, so install it into a single-location GVC.

## Prerequisites

- **Default install:** none.
- **History Server (`historyServer.enabled: true`):** an object-storage bucket and a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) — AWS S3 or GCS. See **Storage setup**.

## Configuration

### Image

```yaml
image: apache/spark:4.0.4-scala2.13-java17-python3-ubuntu
```

### Workers

```yaml
workers:
  replicas: 1        # 1 = a single worker; >1 forms a multi-worker cluster
  cores: 2           # cores this worker offers to the cluster (SPARK_WORKER_CORES)
  memory: 2g         # memory offered to executors (keep below maxMemory)
  minCpu: 500m
  maxCpu: 2
  minMemory: 1Gi
  maxMemory: 4Gi
```

### Master / Spark Connect / History Server

Each tier also takes `minCpu`/`maxCpu`/`minMemory`/`maxMemory` (defaults in `values.yaml`: master, Connect and History Server 250m-1 CPU, 512Mi-1Gi). Connect and the History Server are off by default:

```yaml
connect:
  enabled: false     # true starts a Spark Connect gRPC server on :15002
historyServer:
  enabled: false     # true starts the History Server on :18080 — requires storage.* + a bucket
```

### Object storage (required when `historyServer.enabled`)

Keyless (UCI) — no access keys in values. See **Storage setup** for the per-provider steps.

```yaml
storage:
  provider: aws              # aws | gcp
  bucket: my-spark-events    # bucket you created for event logs
  prefix: spark/events       # folder within the bucket
  region: us-east-1          # aws only
  cloudAccountName: my-spark-cloud-account   # cpln cloud account linked to your provider
  policyName: my-spark-events-policy         # aws only: bucket-scoped IAM policy name
```

### Extra Spark configuration

```yaml
sparkDefaults: {}
  # spark.sql.shuffle.partitions: "200"   # merged verbatim into spark-defaults.conf
```

### Access

```yaml
internalAccess:
  type: same-gvc      # same-gvc (recommended) | same-org | workload-list
  # workloads:        # only when type is workload-list — MUST include the cluster's own workloads
  #   - //gvc/GVC/workload/WORKLOAD

publicAccess:
  allowedCIDRs: []    # IP ranges that may open the Master + History Web UIs; empty = private
  # allowedCIDRs:
  #   - 203.0.113.10/32   # e.g. your office or VPN egress address
```

Spark's Web UIs have no login, so `publicAccess.allowedCIDRs` is their only protection: list only addresses you trust to open the Master UI (and the History Server UI, when on) on their public `cpln.app` endpoints.

`0.0.0.0/0`, `::/0`, IPv4 ranges broader than `/8` and IPv6 ranges broader than `/32` are refused. Only the Web UI port is published; workers, the cluster port (7077) and Spark Connect stay internal. While the list is set, the UIs cannot kill applications or decommission workers (`spark.ui.killEnabled false`, `spark.master.ui.decommission.allow.mode DENY`), and `sparkDefaults` that undo either or set `spark.master.rest.enabled` are refused. A change to the list takes a few minutes to reach the firewall.

## Submitting jobs

Submit from the master container or any client workload in the GVC. **A driver must advertise its pod IP** — set `spark.driver.host`, or executors cannot connect back to it and the job stalls relaunching executors:

```bash
cpln workload exec RELEASE_NAME-spark-master --gvc GVC_NAME --container spark-master -- bash -c '
  export SPARK_LOCAL_IP=$(hostname -i | awk "{print \$1}")
  /opt/spark/bin/spark-submit \
    --master spark://RELEASE_NAME-spark-master.GVC_NAME.cpln.local:7077 \
    --conf spark.driver.host=$SPARK_LOCAL_IP \
    --class org.apache.spark.examples.SparkPi \
    /opt/spark/examples/jars/spark-examples_2.13-4.0.4.jar 20'
```

## Connecting

| Target | Endpoint | Notes |
|---|---|---|
| Cluster RPC (submit) | `RELEASE_NAME-spark-master.GVC_NAME.cpln.local:7077` | `spark://…:7077`; internal |
| Master Web UI | `RELEASE_NAME-spark-master.GVC_NAME.cpln.local:8080` | worker + app UIs proxied behind it |
| Spark Connect | `sc://RELEASE_NAME-spark-connect.GVC_NAME.cpln.local:15002` | when `connect.enabled` |
| History Server | `RELEASE_NAME-spark-history.GVC_NAME.cpln.local:18080` | when `historyServer.enabled` |
| Public Web UIs | `status.canonicalEndpoint` of `RELEASE_NAME-spark-master` (and `-spark-history`) | only from `publicAccess.allowedCIDRs` |
| Private Web UIs | `cpln port-forward RELEASE_NAME-spark-master 8080:8080 --gvc GVC_NAME`, `cpln port-forward RELEASE_NAME-spark-history 18080:18080 --gvc GVC_NAME` | then `http://localhost:8080` / `:18080`; no credentials |

## Storage setup

The History Server reads completed applications' event logs from a bucket that the cluster's driver tiers also write to. Access is keyless — the workload identity federates with your cloud account; no keys are stored in values.

### AWS S3

1. Create your bucket; set `storage.bucket` and `storage.region`.
2. If you do not have one, create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for AWS; set `storage.cloudAccountName`.
3. Create an AWS IAM policy scoped to the bucket (replace `YOUR_BUCKET_NAME`), and set `storage.policyName` to its name:

```json
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "s3:GetObject",
                "s3:PutObject",
                "s3:DeleteObject",
                "s3:ListBucket",
                "s3:GetBucketLocation",
                "s3:AbortMultipartUpload",
                "s3:ListBucketMultipartUploads",
                "s3:ListMultipartUploadParts"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

### GCS

1. Create your bucket; set `storage.bucket` and `storage.provider: gcp`.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for GCP; set `storage.cloudAccountName`.
3. Grant the cloud account's GCP service account the **Storage Admin** (`roles/storage.admin`) role, so Control Plane can create the bucket binding. The template then binds the workload identity to **Storage Object Admin** (`roles/storage.objectAdmin`) on exactly `storage.bucket`. `policyName` and `region` are not used for GCP.

## Upgrading

### To 2.0.0

2.0.0 replaces `publicAccess.enabled`, which opened the Web UIs to the whole internet, with `publicAccess.allowedCIDRs` (see Access).

- **Private installs:** no action is needed; a leftover `publicAccess.enabled: false` is ignored.
- **Public installs:** an upgrade that passes your values file is refused while it still sets `publicAccess.enabled: true`. Remove the key and list the ranges that may open the UIs under `publicAccess.allowedCIDRs`, or leave the list empty and use `cpln port-forward`. An upgrade without your old values (or through the console wizard, which drops the old key) installs the defaults, so the UIs become private until you list ranges.

The upgrade restarts every workload, so the UIs answer only the listed addresses and lose their kill and worker-decommission actions. The public endpoints stay the same.

### From 1.0.0

1.0.1 removed the `cpln-connector` AWS policy from the workload identity, which now carries only your bucket-scoped policy. No action is needed.

## Important Notes

- **No authentication anywhere** — every Web UI and the cluster port are open to whoever can reach them. Keep `publicAccess.allowedCIDRs` empty and reach the UIs with `cpln port-forward`; if you list ranges, list only addresses you trust.
- **Jobs submitted while the UIs are public** need `--conf spark.ui.reverseProxyUrl=<master public endpoint>` so the links in their own UI resolve. A job submitted from the template's own workloads inherits `spark.ui.killEnabled false`; a job submitted from any other workload needs `--conf spark.ui.killEnabled=false`, because its UI is reachable behind the Master UI.
- **A driver must set `spark.driver.host` to its pod IP** (see Submitting jobs) — without it the driver advertises a non-routable pod hostname and the job stalls relaunching executors.
- **History Server needs an existing bucket** — if the bucket in `storage.*` does not exist or is unreachable, the History Server **crash-loops** (`UnknownStoreException`/`NoSuchBucket` in its log). Its list is empty until a job completes. The S3A/GCS connector jars are downloaded from Maven Central at container start.
- **Redeploy Spark Connect after an upgrade that restarts the master** — Connect stays ready but keeps waiting for the old master and runs nothing; once the master is ready, run `cpln workload force-redeployment RELEASE_NAME-spark-connect --gvc GVC_NAME`.
- **Spark Connect clients need their own dependencies** — the `apache/spark` image does not ship the client-side `pandas`, `pyarrow`, and `grpcio` that a PySpark Connect client requires. Install `pyspark[connect]` (or those packages) in the client environment.
- **Provider switch (aws↔gcp) needs a fresh install**, not an upgrade — cloud-binding blocks on an identity are never cleared on update.
- **`internalAccess.type: workload-list` must include the cluster's own workloads** — the master, workers, and Connect address each other over the GVC network. `same-gvc` (the default) avoids this.
- **Install into a single-location GVC** — every workload, including the single-replica master, runs in each location the GVC has.
- **Worker spill is ephemeral** and `workers.memory` is Spark's offer to executors, not the container limit — keep it below `workers.maxMemory`. Master loss is minutes of downtime, not data loss (there is no master HA).

## Links

- [Spark Standalone mode](https://spark.apache.org/docs/latest/spark-standalone.html)
- [Monitoring / History Server / event logs](https://spark.apache.org/docs/latest/monitoring.html)
- [Spark Connect overview](https://spark.apache.org/docs/latest/spark-connect-overview.html)
- [Submitting applications](https://spark.apache.org/docs/latest/submitting-applications.html)
- [Hadoop-AWS S3A](https://hadoop.apache.org/docs/r3.4.1/hadoop-aws/tools/hadoop-aws/index.html)
