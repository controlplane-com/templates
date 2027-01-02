# Grafana Mimir

> **MinIO credentials are a prerequisite secret (1.2.0+).** Create a `dictionary` secret holding
> `accessKey` and `secretKey`, and set `credentialsSecretName` to its name:
>
> ```bash
> cpln secret create-dictionary --name my-mimir-minio-credentials \
>   --entry accessKey=MINIO_ACCESS_KEY \
>   --entry secretKey=MINIO_SECRET_KEY
> ```
>
> They reach the container as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` rather than being written
> into the object-storage config file, because a `cpln://` reference inside a mounted file is never
> resolved. The S3 client picks them up from the environment. AWS and GCP are unaffected — they were
> already keyless via cloud identity. An upgrade still carrying `accessKey`/`accessSecret` is refused
> at render.


> **Upgrading from 1.0.0:** resource blocks that expose both a floor and a ceiling now name the
> ceiling `maxCpu`/`maxMemory` instead of `cpu`/`memory`, so it is no longer ambiguous which number
> is the limit. Rename those two keys in your values; an upgrade that still carries the old names is
> refused at render. Blocks that expose only a limit keep the bare `cpu`/`memory` names.


This app deploys [Grafana Mimir](https://github.com/grafana/mimir) in monolithic mode — a long-term Prometheus metrics store you own. Your collectors (Prometheus, Grafana Alloy, OpenTelemetry) push metrics in via Prometheus `remote_write`; anything that speaks PromQL (your own Grafana, scripts, dashboards) queries them back, with durable storage in your object bucket.

This is a **self-hosted metrics store for your own metrics from your own sources**. It is separate from — and not a replacement for — Control Plane's built-in observability, which continues to collect and dashboard your workloads' metrics natively.

## Architecture

- **Mimir**: Stateful workload running all Mimir components in one process (`target: all`); single replica by default — set `replicas: 3` or more for an HA cluster with 3-way-replicated ingest, where queries and pushes continue through a replica loss or rolling restart. Remote-write ingest and PromQL query on port 8080; internal gRPC on 9095; memberlist on 7946 (self-contained ring — no Consul/etcd).
- **Volumeset**: 20 GiB at `/data` for the ingester WAL/TSDB and compactor workspace; metric blocks are durably stored in your object bucket, not on the volume.
- **Config secret**: the rendered Mimir configuration, mounted as a file.
- **Identity + policy**: least privilege — `reveal` on the config secret (plus your MinIO credentials secret with `storage.type: minio`), and cloud access scoped to your bucket (AWS/GCP).


## Prerequisites

An existing bucket in one of the supported backends, and access setup for it (step-by-step under [Storage setup](#storage-setup)):

- **AWS S3** — an S3 bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your AWS account, and a bucket-scoped IAM policy.
- **Google Cloud Storage** — a GCS bucket and a Control Plane cloud account for your GCP project.
- **S3-compatible (MinIO, R2, Wasabi, …)** — a bucket, and a `dictionary` secret holding its `accessKey`/`secretKey`, created before install (no cloud account).

## Configuration

### Mimir

```yaml
image: grafana/mimir:3.1.12

resources:            # memory governs how many active series you can ingest
  maxCpu: 1000m
  maxMemory: 2Gi
  minCpu: 500m
  minMemory: 1Gi

replicas: 1           # 1 for a single instance; 3 or more forms an HA cluster with 3-way replication
```

### Storage

```yaml
storage:
  type: aws           # aws | gcp | minio

  aws:
    bucket: my-mimir-bucket        # must already exist
    region: us-east-1
    cloudAccountName: my-s3-cloud-account
    policyName: my-mimir-s3-policy # custom bucket-scoped IAM policy (bare name)

  gcp:
    bucket: my-mimir-bucket        # must already exist
    cloudAccountName: my-gcs-cloud-account

  minio:
    endpoint: my-minio:9000        # host:port, no scheme — use the FQDN, e.g. my-minio.my-gvc.cpln.local:9000
    insecure: true                 # true for plain-HTTP endpoints
    bucket: my-mimir-bucket
    region: us-east-1
    # REQUIRED PREREQUISITE SECRET when type is `minio` — a `dictionary` secret
    # holding exactly `accessKey` and `secretKey`.
    credentialsSecretName: my-mimir-minio-credentials
```

### Tenancy

```yaml
multitenancy:
  enabled: false      # when true, EVERY request must carry X-Scope-OrgID: <tenant>
```

### Retention

```yaml
retention:
  period: "0"         # blocks retention: "0" keeps data forever; e.g. 30d, 13w, 1y
```

### Storage volume and access

```yaml
volumeset:
  capacity: 20        # GiB — WAL/TSDB and compactor workspace
  snapshots:
    schedule: ""             # snapshots of every replica's volume; off by default; at most hourly, e.g. "0 3 * * *"
    retentionDuration: 7d    # how long each snapshot is kept

internalAccess:
  type: same-gvc      # none | same-gvc | same-org | workload-list
  workloads: []       # used with workload-list
```

Metric blocks are stored in your bucket and the volume holds only the write-ahead log and the compactor's workspace, so scheduled snapshots are off by default. The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall) takes a final snapshot whatever the schedule.

## Storage setup

### AWS S3

1. Create an S3 bucket (e.g. `my-mimir-bucket`).
2. In AWS IAM, create a policy (e.g. `my-mimir-s3-policy`) scoped to that bucket:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": [
        "arn:aws:s3:::my-mimir-bucket",
        "arn:aws:s3:::my-mimir-bucket/*"
      ]
    }
  ]
}
```

3. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your AWS account.
4. Set `storage.aws.*` to your bucket, region, cloud account name, and policy name.

### Google Cloud Storage

1. Create a GCS bucket.
2. Create a Control Plane cloud account for your GCP project.
3. Set `storage.gcp.bucket` and `storage.gcp.cloudAccountName`. The template grants the workload identity `roles/storage.objectAdmin` on exactly that bucket.

### S3-compatible (MinIO, R2, Wasabi, …)

1. Create the bucket on your server and an access key pair that can read/write it.
2. Create the dictionary secret holding that key pair **before** install (see the snippet at the top of this README) and set `storage.minio.credentialsSecretName` to its name.
3. Set `storage.minio.*`: endpoint as `host:port` (no scheme — a fully qualified `WORKLOAD_NAME.GVC_NAME.cpln.local:9000` for a server in Control Plane; `insecure: true` for plain HTTP), bucket and region.

## Upgrading from 1.3.0

1.4.0 moves Mimir from 3.1.3 to 3.1.12, the latest patch of the same 3.1 line, for its security fixes: Go 1.26.12 and updated `golang.org/x/net`, go-jose and zstd libraries, covering the critical CVE-2026-39821, CVE-2026-56857 and CVE-2026-78663 among others. The configuration, storage layout and your values are unchanged; `helm upgrade` in place with the same values file. With `replicas: 3` or more the replicas restart one at a time and pushes and queries continue; a single replica is briefly unavailable, and `remote_write` clients buffer and retry.

- **Alertmanager SNS receivers now need explicit credentials.** Mimir's built-in Alertmanager rejects an SNS receiver without an access key and secret key, and one that sets `use_aws_http_client`, including in configurations stored before the upgrade. This only affects tenants whose Alertmanager configuration uses SNS. Until now such a receiver signed its requests with the workload's own AWS credentials; before you upgrade, give it a key pair of its own (`access_key` and `secret_key` in the receiver's `sigv4` block).

## Connecting

| What | Endpoint |
|---|---|
| Remote-write ingest (from your collectors) | `http://RELEASE_NAME-mimir.GVC_NAME.cpln.local:8080/api/v1/push` |
| PromQL / Grafana datasource | `http://RELEASE_NAME-mimir.GVC_NAME.cpln.local:8080/prometheus` |
| Tenant header (when `multitenancy.enabled`) | `X-Scope-OrgID: <tenant>` on every request |

Point a Grafana Prometheus datasource at the PromQL URL. Collectors inside the GVC (or org, per `internalAccess`) push directly to the ingest endpoint.

## Important Notes

- **Mimir has no built-in authentication, so this template never exposes a public endpoint.** The `X-Scope-OrgID` header identifies a tenant; it does not authenticate anyone. To serve clients outside Control Plane, front Mimir with your own authenticating proxy behind a custom domain.
- **With `multitenancy.enabled: true`, every request needs `X-Scope-OrgID`** — pushes and queries without it are rejected; tenants are implicit (no provisioning step).
- **Transient "Access Denied" warnings in the first seconds of a fresh boot are expected** — the workload identity's cloud credentials are still being issued; Mimir retries and proceeds.
- **Data lives in your bucket** — the volumeset only holds the WAL and scratch space. Reinstalling the template against the same bucket resumes with your data; deleting data means emptying the bucket.
- **After scaling `replicas` 1 → 3 on a live install**, metrics written shortly before the scale-up can be intermittently missing from query results for up to about 12 hours while their blocks age into the store. No data is lost, new writes are unaffected, and it resolves on its own — scale up at a quiet hour if that window matters.
- **Retention is enforced by the compactor** — changing `retention.period` applies to existing blocks too.
- **Install into a single-location GVC** (the console requires one). The replicas form one cluster over a single bucket, and that shape is the one tested.
- **After uninstall, re-check your bucket**: the terminating replica can re-write a small cluster-seed file (`blocks/__mimir_cluster/`) minutes after teardown — delete it if you are emptying the bucket.
- **The cloud identity no longer attaches the `cpln-connector` AWS policy.** Only your own bucket-scoped policy is attached; it is all the workload needs. No action is needed on upgrade.

## Links

- [Grafana Mimir (GitHub)](https://github.com/grafana/mimir)
- [Documentation](https://grafana.com/docs/mimir/latest/)
- [Prometheus remote_write](https://prometheus.io/docs/practices/remote_write/)
- [Control Plane cloud accounts](https://docs.controlplane.com/guides/create-cloud-account)
