# Elasticsearch

Elasticsearch is a distributed search and analytics engine. This template deploys an Elasticsearch 8.17.0 cluster with security on (every request needs a user and password, and nodes talk to each other over TLS), an optional Kibana UI, and optional scheduled snapshots to AWS S3 or GCS.

## Architecture

- **Stateful Elasticsearch workload** (`RELEASE_NAME-elasticsearch`): a cluster of `replicas` nodes serving the REST API on `9200` and TLS transport on `9300`, using `replicaDirect` so nodes can discover each other. At every start each node signs its own transport certificate from your CA.
- **Volume set** (`RELEASE_NAME-elasticsearch-vs`): persistent storage per node, with optional autoscaling and scheduled volume snapshots.
- **Startup secret**: the node startup script. It issues the transport certificate, loads the `elastic` password and writes the security configuration.
- **Identities and policies**: the node identity may reveal the startup, credentials and CA secrets; a client identity, used by Kibana and the backup setup job, may reveal only the credentials secret. With backups on, the node identity also carries the cloud account binding to your bucket.
- **Kibana workload** *(optional, on by default)* (`RELEASE_NAME-kibana`): the web UI on `5601`, connecting to Elasticsearch as `kibana_system`.
- **Backup setup workload** *(optional)* (`RELEASE_NAME-backup-setup`): a one-time job that registers the snapshot repository and the snapshot lifecycle (SLM) policy, created when `backup.enabled: true`.

This template does not create a GVC. Deploy it into an existing one.

## Prerequisites

Two dictionary secrets must exist **before** you install. If one is missing, the nodes never start and `cpln logs` shows nothing; read the reason with `cpln workload get-deployments RELEASE_NAME-elasticsearch --gvc GVC_NAME -o yaml` (`status.versions[].message`). It recovers on its own once the secret exists.

**1. Credentials**: the password of the `elastic` superuser, and the password Kibana connects with (`kibana_system`, needed only with `kibana.enabled: true`). Use letters and digits only, at least 6 characters:

```bash
cpln secret create-dictionary --name my-elasticsearch-credentials \
  --entry password="$(openssl rand -hex 16)" \
  --entry kibanaPassword="$(openssl rand -hex 16)"
```

Set `security.credentialsSecretName` to its name. Read the `elastic` password back with `cpln secret reveal my-elasticsearch-credentials -o yaml`.

**2. Certificate authority**: a CA the nodes sign their transport certificates from, stored as a base64 PKCS#12 plus its passphrase:

```bash
openssl req -x509 -newkey rsa:3072 -nodes -keyout ca.key -out ca.crt -days 3650 -subj "/CN=elasticsearch-ca" \
  -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign"
P="$(openssl rand -hex 16)"
openssl pkcs12 -export -inkey ca.key -in ca.crt -out ca.p12 -passout pass:"$P"
cpln secret create-dictionary --name my-elasticsearch-ca \
  --entry keystore="$(base64 < ca.p12 | tr -d '\n')" --entry passphrase="$P"
```

Set `security.caSecretName` to its name. Clients do not need `ca.crt`: the CA secures only node-to-node traffic. Store `ca.key` safely or delete it; the secret holds the key. A CA made with `elasticsearch-certutil ca` works too, but only with a non-empty password (the passphrase key cannot be empty).

Backups also need a bucket and a Control Plane cloud account, see [Storage setup](#storage-setup).

## Configuration

**Cluster**: `replicas` must be odd (quorum). Set `jvmHeap` to about half of `maxMemory`, at most 30g.

```yaml
image: docker.elastic.co/elasticsearch/elasticsearch:8.17.0

replicas: 3 # Must be odd for master quorum

clusterName: my-elasticsearch-cluster

# JVM heap size for each node - set to ~50% of maxMemory, hard cap at 30g
jvmHeap: 3g

resources:
  minCpu: 1
  minMemory: 2Gi
  maxCpu: 2
  maxMemory: 6Gi
```

**Volume**: per node. The snapshot schedule is a 5-field cron in UTC with a single fixed minute; the chart refuses a more frequent one at render. Uninstalling takes a final snapshot whatever the schedule.

```yaml
volumeset:
  capacity: 10 # initial capacity in GiB (minimum is 10)
  autoscaling:
    enabled: false # Set to true to enable autoscaling
    maxCapacity: 100 # Maximum capacity in GiB when autoscaling is enabled
    minFreePercentage: 10 # Minimum free percentage to trigger scaling when autoscaling is enabled
    scalingFactor: 1.2 # Scaling factor to determine how much to scale up when autoscaling is triggered
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

**Security**: the two [prerequisite](#prerequisites) secrets. Security cannot be turned off.

```yaml
security:
  credentialsSecretName: my-elasticsearch-credentials # dictionary: password (the elastic superuser), kibanaPassword (kibana_system)
  caSecretName: my-elasticsearch-ca # dictionary: keystore (base64 PKCS#12 with the CA certificate and key), passphrase
```

**Multi-zone**:

```yaml
multiZone:
  enabled: false # Set to true to schedule replicas across availability zones for higher durability
```

**Internal access**: which workloads may reach `9200` (every request still needs credentials). With `workload-list`, list this release's own workloads too (`RELEASE_NAME-elasticsearch`, and `RELEASE_NAME-kibana` and `RELEASE_NAME-backup-setup` when enabled).

```yaml
internal_access:
  type: same-gvc # options: same-gvc, same-org, workload-list
  workloads: # Note: can only be used if type is same-gvc or workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

**Kibana**: keep its image tag equal to the Elasticsearch tag.

```yaml
kibana:
  enabled: true
  image: docker.elastic.co/kibana/kibana:8.17.0
  resources:
    cpu: 500m
    memory: 2Gi
  internal_access:
    type: same-gvc # options: same-gvc, same-org, workload-list
    workloads: # Note: can only be used if type is same-gvc or workload-list
      #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

**Backups**: see [Storage setup](#storage-setup) first. `schedule` is a Quartz cron with 6 fields (a leading seconds field).

```yaml
backup:
  enabled: false
  remove_setup_workload: false # Set to true after backup setup is no longer needed to reduce resource usage

  # Cloud provider: aws or gcp
  provider: aws

  # Snapshot schedule in Quartz cron format (6 fields: seconds minutes hours day-of-month month day-of-week)
  # e.g. "0 0 2 * * ?" = daily at 2am UTC. Note: ES SLM requires Quartz format, not standard 5-field cron.
  schedule: "0 0 2 * * ?"

  # Snapshot retention
  retention:
    maxAge: 30d   # Delete snapshots older than this
    maxCount: 30  # Keep at most this many snapshots

  # AWS S3 Configuration
  aws:
    bucket: my-s3-bucket               # S3 bucket name (required if provider=aws)
    region: us-east-1                  # S3 bucket region (required if provider=aws)
    prefix: elasticsearch-snapshots    # Path prefix in bucket
    cloudAccountName: my-cloud-account # Control Plane Cloud Account name (required)
    policyName: my-backup-policy       # AWS IAM custom policy name (required)

  # GCP GCS Configuration
  gcp:
    bucket: my-gcs-bucket              # GCS bucket name (required if provider=gcp)
    prefix: elasticsearch-snapshots    # Path prefix in bucket
    cloudAccountName: my-cloud-account # Control Plane Cloud Account name (required)
```

## Connecting

| What | Value |
|---|---|
| Elasticsearch API (same GVC) | `http://RELEASE_NAME-elasticsearch.GVC_NAME.cpln.local:9200` |
| Kibana *(when enabled)* | `cpln port-forward RELEASE_NAME-kibana 5601:5601 --gvc GVC_NAME`, then `http://localhost:5601` |
| Credentials | user `elastic`, password = the `password` key of your credentials secret |

Verify from any workload allowed by `internal_access`:

```bash
curl -u "elastic:ELASTIC_PASSWORD" "http://RELEASE_NAME-elasticsearch.GVC_NAME.cpln.local:9200/_cluster/health?pretty"
```

A request without credentials gets `401`. Log in to Kibana as `elastic`. For applications, create a user or API key with only the privileges they need (Kibana **Stack Management → Users / API keys**) rather than sharing `elastic`. The API is plain HTTP inside the GVC; the platform encrypts the traffic between workloads. Always use the fully-qualified hostname.

## Storage setup

Required only when `backup.enabled: true`.

### AWS S3

1. Create your bucket. Set `backup.aws.bucket` to its name and `backup.aws.region` to its region.
2. If you do not have one, [create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `backup.aws.cloudAccountName` to its name.
3. Create an IAM policy with the following JSON, replacing `YOUR_BUCKET_NAME`, and set `backup.aws.policyName` to its name:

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
                "s3:GetObjectVersion",
                "s3:DeleteObjectVersion",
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

Keep both ARNs: listing authorizes against the bucket, object actions against `bucket/*`.

### GCS

1. Create your bucket. Set `backup.gcp.bucket` to its name.
2. If you do not have one, [create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `backup.gcp.cloudAccountName` to its name.
3. Grant the Cloud Account's service account the **Storage Admin** role. Access is keyless; no credentials are stored.

## Snapshots

The backup setup job registers a `backup-repo` snapshot repository and an `automated-snapshots` SLM policy with your schedule and retention. Once its logs show `Backup Configuration Complete!` you can set `backup.remove_setup_workload: true` and upgrade; scheduled snapshots continue.

Run these from any workload allowed by `internal_access`, after setting `ES=http://RELEASE_NAME-elasticsearch.GVC_NAME.cpln.local:9200` and `AUTH="elastic:ELASTIC_PASSWORD"`:

```bash
# Take a snapshot now
curl -u "$AUTH" -X PUT "$ES/_slm/policy/automated-snapshots/_execute"

# List snapshots
curl -u "$AUTH" "$ES/_snapshot/backup-repo/_all?pretty"
```

### Restoring

Snapshots are raw shard files, not dumps; restore through the API. Restore your own indices by name or pattern (`INDEX_PATTERN`, for example `logs-*`), never `*`: every cluster already has its own system indices, and an open index cannot be restored over.

**Into a new cluster** (install this template with the same backup settings, wait for the setup job to finish):

```bash
curl -u "$AUTH" -X POST "$ES/_snapshot/backup-repo/SNAPSHOT_NAME/_restore" \
  -H 'Content-Type: application/json' \
  -d '{"indices": "INDEX_PATTERN", "ignore_unavailable": true, "include_global_state": false}'
```

**Over an existing index**: close it first; the restore reopens it.

```bash
curl -u "$AUTH" -X POST "$ES/INDEX_NAME/_close"
curl -u "$AUTH" -X POST "$ES/_snapshot/backup-repo/SNAPSHOT_NAME/_restore" \
  -H 'Content-Type: application/json' \
  -d '{"indices": "INDEX_NAME", "ignore_unavailable": true, "include_global_state": false}'
```

Follow progress with `curl -u "$AUTH" "$ES/_cat/recovery?v&active_only=true"`.

## Upgrading from 1.x

2.0.0 turns security on, so every client changes:

1. Create both [prerequisite secrets](#prerequisites) **before** you upgrade, and set `security.credentialsSecretName` and `security.caSecretName`. If they are missing, the rollout pauses and nothing restarts: the old cluster keeps serving, and the switch, with its outage, starts by itself a few minutes after both secrets exist.
2. Give every client credentials (the `elastic` user, or a user or API key you create once the cluster is up). From the upgrade on, a request without credentials gets `401`, and Kibana shows a login page.
3. Upgrade. Nodes with TLS transport and nodes without it cannot talk to each other, so switching is a full-cluster restart: the nodes restart one at a time, and the cluster accepts no reads or writes from the moment too few old nodes are left to hold the quorum until enough new nodes have joined. Your indices and Kibana saved objects are kept.
4. If you cannot accept that outage, take a snapshot, install 2.0.0 as a new release, and [restore](#restoring) your indices into it instead.
5. Upgrading from 1.0.1 or earlier also turns on daily volume snapshots. Set `volumeset.snapshots.schedule: ""` to keep them off.

If a node or Kibana is still waiting a few minutes after the upgrade with a message that its identity may not reveal a secret, run `cpln workload force-redeployment WORKLOAD_NAME --gvc GVC_NAME`: new grants can take a few minutes to apply.

## Important Notes

- **Both prerequisite secrets must exist before install.** A missing one leaves the nodes waiting with nothing in the logs; `cpln workload get-deployments RELEASE_NAME-elasticsearch --gvc GVC_NAME -o yaml` names it.
- **The `elastic` and `kibana_system` passwords come from the credentials secret at every node start.** Do not change either through Kibana or the API: the secret then no longer applies, and Kibana, the backup setup job and node shutdowns stop authenticating. To rotate, update the secret, then run `cpln workload force-redeployment` on `RELEASE_NAME-elasticsearch` and `RELEASE_NAME-kibana`.
- **Changing the CA restarts the whole cluster.** Old and new certificates do not trust each other, so after `cpln workload force-redeployment RELEASE_NAME-elasticsearch` the cluster accepts no reads or writes from when too few old-CA nodes are left to hold the quorum until enough new-CA nodes have joined.
- **Never turn `multiZone.enabled` off once it has been on.** Each replica's volume stays in the zone it was created in, so with multi-zone off a replica whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning it on later is safe. `cpln helm upgrade` does not reuse earlier values, so keep the setting in your values file on every upgrade. To recover, upgrade again with it on, then force a redeployment.
- **`replicas` must be odd**, or the cluster cannot elect a master. Scaling down removes nodes without moving their shards off first: take a snapshot and check `GET /_cat/shards?v` before lowering it.
- **`jvmHeap` is not derived from `resources`.** Raising the memory limit does not raise the heap, and a heap above about half the limit gets the node OOM-killed.
- **Enabling backups on a running cluster fails for several minutes first.** Every node restarts to pick up the new identity and firewall; the setup job retries until then.

## Links

- [Elasticsearch documentation](https://www.elastic.co/docs)
- [Minimal security setup](https://www.elastic.co/guide/en/elasticsearch/reference/8.17/security-minimal-setup.html)
- [Transport TLS setup](https://www.elastic.co/guide/en/elasticsearch/reference/8.17/security-basic-setup.html)
- [Snapshot and restore](https://www.elastic.co/docs/deploy-manage/tools/snapshot-and-restore)
- [Create a Cloud Account](https://docs.controlplane.com/guides/create-cloud-account)
