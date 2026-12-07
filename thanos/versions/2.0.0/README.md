# Thanos

> **MinIO credentials are a prerequisite secret (1.2.0+).** Create a `dictionary` secret holding
> `accessKey` and `secretKey`, and set `credentialsSecretName` to its name:
>
> ```bash
> cpln secret create-dictionary --name my-thanos-minio-credentials \
>   --entry accessKey=MINIO_ACCESS_KEY \
>   --entry secretKey=MINIO_SECRET_KEY
> ```
>
> They reach the container as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` rather than being written
> into the object-storage config file, because a `cpln://` reference inside a mounted file is never
> resolved. The S3 client picks them up from the environment. AWS and GCP are unaffected — they were
> already keyless via cloud identity. An upgrade still carrying `accessKey`/`accessSecret` is refused
> at render.


This app deploys [Thanos](https://thanos.io) Query — a global PromQL layer that fans one query out over many Prometheus servers (via their Thanos sidecar Store API endpoints) and deduplicates HA pairs — plus an optional object-storage tier (Store Gateway + Compactor) for long-term metrics retention.

## Architecture

- **Thanos Query**: stateless standard workload; UI and PromQL API on port 10902, gRPC Store API on 10901; internal-only unless you list IP ranges in `publicAccess.allowedCIDRs` (Query has no built-in authentication); single replica by default — set `replicas: 2` or more for an HA query tier.
- **Identity**: shared workload identity; receives bucket access only when the storage tier is enabled.
- **Store Gateway** (optional, off by default): stateful workload serving historical bucket blocks to Query, with a 10 GiB cache volumeset (safe to lose — it rebuilds).
- **Compactor** (optional, off by default): stateful workload, one replica **in each location of the GVC**, that compacts, downsamples, and applies retention to bucket blocks, with a 20 GiB workspace volumeset.
- **Objstore secret + policy** (optional): the rendered `objstore.yml` bucket config and a `reveal` grant scoped to it (plus your MinIO credentials secret with `storage.type: minio`) — created only when the storage tier is on.

## Prerequisites

None for a default install (Query only — point it at your store endpoints).

For the optional storage tier, an existing bucket in one of the supported backends (step-by-step under [Storage setup](#storage-setup)):

- **AWS S3** — an S3 bucket, a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your AWS account, and a bucket-scoped IAM policy.
- **Google Cloud Storage** — a GCS bucket and a Control Plane cloud account for your GCP project.
- **S3-compatible (MinIO, R2, Wasabi, …)** — a bucket, and a `dictionary` secret holding its `accessKey`/`secretKey`, created before install (no cloud account).

## Configuration

### Query

```yaml
image: quay.io/thanos/thanos:v0.42.2

resources:
  maxCpu: 500m
  maxMemory: 1Gi
  minCpu: 250m
  minMemory: 512Mi

replicas: 1             # Query is stateless — set 2+ for an HA query tier
```

### Store endpoints

```yaml
stores: []              # gRPC Store API endpoints, host:port with NO scheme
# stores:                # service-level DNS — see Wiring Prometheus sources
#   - my-prometheus-prometheus.metrics-east.cpln.local:10901
#   - my-prometheus-b-prometheus.metrics-west.cpln.local:10901

queryReplicaLabels:     # external label(s) marking HA duplicates to deduplicate
  - replica
```

### Access

```yaml
publicAccess:
  allowedCIDRs: []      # IP ranges that may reach the Query UI/API at its *.cpln.app URL, e.g. [203.0.113.10/32]; empty = internal-only

internalAccess:
  type: same-gvc        # none | same-gvc | same-org | workload-list
  workloads: []         # used with workload-list
```

Query has no login of its own, so `publicAccess.allowedCIDRs` is the only protection of its public endpoint. Each entry must be an IPv4 or IPv6 range with a prefix length; `0.0.0.0/0`, `::/0`, IPv4 ranges broader than `/8` and IPv6 ranges broader than `/32` are refused at install. Grafana, a higher Query tier or any other client inside Control Plane connects through `internalAccess` (use `same-org` or `workload-list` for another GVC), never through this list.

### Long-term storage tier (optional)

```yaml
storeGateway:
  enabled: false        # serves historical bucket blocks to Query
  resources:
    maxCpu: 500m
    maxMemory: 1Gi
    minCpu: 250m
    minMemory: 512Mi
  volumeset:
    capacity: 10        # GiB — local cache; safe to lose (rebuilds on start)
    snapshots:
      schedule: ""           # off by default (a cache); at most hourly, e.g. "0 3 * * *"
      retentionDuration: 1d

compactor:
  enabled: false        # MUST be the ONLY compactor on the bucket — one install, single-location GVC
  resources:
    maxCpu: 500m
    maxMemory: 1Gi
    minCpu: 250m
    minMemory: 512Mi
  volumeset:
    capacity: 20        # GiB — workspace; size ~2x two weeks of raw blocks
    snapshots:
      schedule: ""           # off by default (scratch space); at most hourly, e.g. "0 3 * * *"
      retentionDuration: 1d
  retention:            # per-resolution bucket retention; "0d" keeps forever
    raw: "0d"
    fiveMinutes: "0d"
    oneHour: "0d"
```

Both volumes hold nothing that is not already in the bucket (the Store Gateway's index cache rebuilds on start; the Compactor's workspace is scratch), so scheduled volume snapshots are off and no final snapshot is taken on uninstall. A schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render.

### Object storage (used only when the storage tier is enabled)

```yaml
storage:
  type: aws             # aws | gcp | minio

  aws:
    bucket: my-thanos-bucket         # must already exist
    region: us-east-1
    cloudAccountName: my-s3-cloud-account
    policyName: my-thanos-s3-policy  # custom bucket-scoped IAM policy (bare name)

  gcp:
    bucket: my-thanos-bucket         # must already exist
    cloudAccountName: my-gcs-cloud-account

  minio:
    endpoint: my-minio:9000          # host:port, no scheme — use the FQDN, e.g. my-minio.my-gvc.cpln.local:9000
    insecure: true                   # true for plain-HTTP endpoints
    bucket: my-thanos-bucket
    region: us-east-1
    # REQUIRED PREREQUISITE SECRET when type is `minio` — a `dictionary` secret
    # holding exactly `accessKey` and `secretKey`.
    credentialsSecretName: my-thanos-minio-credentials
```

## Wiring Prometheus sources

Each `stores:` entry is a gRPC Store API endpoint — typically a Prometheus Thanos sidecar — as `host:port` with **no scheme**:

- Same GVC, cross-GVC or cross-region: the fully qualified service name `WORKLOAD_NAME.GVC_NAME.cpln.local:10901` (e.g. `my-prometheus-prometheus.metrics-east.cpln.local:10901`). Do not use the bare workload name — it is not reliable.

Two requirements for cross-GVC endpoints, both **on the Prometheus side**:

1. The target workload's internal firewall must allow inbound from this Query workload — set its `internalAccess.type` to `same-org`, or `workload-list` including `//gvc/GVC_NAME/workload/RELEASE_NAME-thanos`. A store showing as "down" in the Query UI is almost always this firewall.
2. Cross-location internal traffic (Query in one region querying sidecars in another) incurs egress charges.

## Storage setup

### AWS S3

1. Create an S3 bucket (e.g. `my-thanos-bucket`).
2. In AWS IAM, create a policy (e.g. `my-thanos-s3-policy`) scoped to that bucket:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": ["s3:ListBucket", "s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": [
        "arn:aws:s3:::my-thanos-bucket",
        "arn:aws:s3:::my-thanos-bucket/*"
      ]
    }
  ]
}
```

3. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for your AWS account.
4. Set `storage.aws.*` to your bucket, region, cloud account name, and policy name. Access is keyless — no static credentials.

### Google Cloud Storage

1. Create a GCS bucket.
2. Create a Control Plane cloud account for your GCP project, and grant its service account the **Storage Admin** role (`roles/storage.admin`), so Control Plane can bind the workload identity to the bucket.
3. Set `storage.gcp.bucket` and `storage.gcp.cloudAccountName`. The template grants the workload identity `roles/storage.objectAdmin` on exactly that bucket.

### S3-compatible (MinIO, R2, Wasabi, …)

1. Create the bucket on your server and an access key pair that can read/write it.
2. Create the dictionary secret holding that key pair **before** install (see the snippet at the top of this README) and set `storage.minio.credentialsSecretName` to its name.
3. Set `storage.minio.*`: endpoint as `host:port` (no scheme — a fully qualified `WORKLOAD_NAME.GVC_NAME.cpln.local:9000` for a server in Control Plane; `insecure: true` for plain HTTP), bucket and region.

## Connecting

| What | Endpoint |
|---|---|
| Query UI / PromQL API (in-GVC) | `http://RELEASE_NAME-thanos.GVC_NAME.cpln.local:10902` |
| Grafana Prometheus datasource | the same URL — Query speaks the Prometheus HTTP API |
| Query UI / API from an address in `publicAccess.allowedCIDRs` | the `*.cpln.app` canonical endpoint (`cpln workload get RELEASE_NAME-thanos --gvc GVC_NAME -o yaml` → `status.canonicalEndpoint`) |
| Query's own Store API (for a higher Thanos tier) | `RELEASE_NAME-thanos.GVC_NAME.cpln.local:10901` (gRPC) |

## Important Notes

- **Query has no built-in authentication**: anyone who can reach it can run any query. List only addresses you trust in `publicAccess.allowedCIDRs` (whole-internet and very broad ranges are refused), or keep the list empty and open the UI with `cpln port-forward RELEASE_NAME-thanos 10902:10902 --gvc GVC_NAME` (then http://localhost:10902).
- **Upgrading to 2.0.0:** `publicAccess.enabled` was removed. It opened Query to the whole internet (`0.0.0.0/0`). A release that kept it off upgrades with no action. For a release that had it on: an upgrade with the old values file (`-f`) still holding `publicAccess.enabled: true` is refused at render; an upgrade without that file takes the 2.0.0 defaults and makes Query internal-only. To keep public access, delete `publicAccess.enabled` from your values file and list the IP ranges that may reach Query there instead, such as `publicAccess: {allowedCIDRs: [203.0.113.10/32]}`; addresses outside the list lose access to the public endpoint. In-GVC and cross-GVC clients (Grafana, a higher Query tier) are unaffected: they use `internalAccess`.
- **Run exactly one Compactor per bucket, across all installs and regions** — a second one corrupts the block layout and requires manual repair. The Compactor runs one replica in **each location** of its GVC, so enable `compactor` in one install only, in a single-location GVC.
- **Upgrading from 1.2.1 or earlier:** the Store Gateway and Compactor volume sets no longer take a final snapshot on uninstall, and take no scheduled snapshots unless you set one: both only hold data that is already in the bucket. Earlier versions kept snapshots for 7 days but never scheduled any.
- **Upgrading from 1.2.0:** this version removes the `cpln-connector` AWS policy from the workload identity, which now carries only your bucket-scoped policy. No action is needed.
- **Upgrading from 1.0.0: `cpu`/`memory` in all three `resources` blocks were renamed to `maxCpu`/`maxMemory` in 1.1.0** — the old keys are silently ignored, so rename them.
- **Cross-GVC stores need a firewall change on the Prometheus side** — the sidecar workload must allow inbound `same-org` or list this Query workload (see [Wiring Prometheus sources](#wiring-prometheus-sources)).
- **Changing `stores:` takes effect via `helm upgrade`** — endpoints are workload args, so an upgrade safely redeploys Query with the new list.
- **No deduplication happening?** `queryReplicaLabels` must exactly match the external label name your HA Prometheus pair sets (`replica` by default).
- **Long-term reads need both halves on the same bucket**: a sidecar uploading blocks to it, and `storeGateway.enabled: true` here to serve them.
- **Disabling the storage tier does not remove existing cloud grants from the identity** — the platform deep-merges updates, so a previously-applied AWS/GCP binding stays until you remove it (edit the identity, or uninstall/reinstall the release).

## Links

- [Thanos](https://thanos.io)
- [Query component](https://thanos.io/tip/components/query.md/)
- [Store Gateway component](https://thanos.io/tip/components/store.md/)
- [Compactor component](https://thanos.io/tip/components/compact.md/)
- [Control Plane cloud accounts](https://docs.controlplane.com/guides/create-cloud-account)
