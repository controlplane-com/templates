# Weaviate

Weaviate is an AI-native vector database for semantic, hybrid and generative search. This template deploys a Raft-consensus Weaviate cluster in a single location, with each node on its own persistent volume, optional AI provider modules, and optional scheduled backups to S3 or GCS.

## Architecture

- **Weaviate cluster** — a `stateful` workload of `replicas` nodes forming a Raft cluster for schema and cluster state
- **Per-node volume** — one volumeset, one volume per replica, holding that node's objects and vector indexes
- **API-key secret** (you create it) — an opaque secret holding the key the cluster authenticates against
- **Provider secrets** (optional, you create them) — one opaque secret per AI provider you enable
- **Credentials secret** — template-managed, holds the non-sensitive admin username and backup coordinates
- **Identity + policy** — grants the workloads `reveal` on exactly the secrets above, and nothing else
- **Backup job** (optional) — a `cron` workload that calls Weaviate's backup API on a schedule

## Prerequisites

- **An API key secret — required, and it must exist BEFORE you install.** Weaviate has no anonymous access in this template, and the deployment wedges waiting on a secret that is not there.

  ```sh
  printf '%s' "$(openssl rand -hex 32)" | \
    cpln secret create-opaque --name my-weaviate-api-key --encoding plain -f -
  ```

  Set `apiKeySecretName` to that name. Keep a copy of the key — it is what every client authenticates with, and the platform is the only place it is stored.

- **An AI provider secret — only if you enable a provider module.** One opaque secret per provider, holding just that provider's key:

  ```sh
  printf '%s' "sk-..." | \
    cpln secret create-opaque --name my-weaviate-openai-key --encoding plain -f -
  ```

- **A cloud account and bucket — only if you enable backups.** See [Backup Storage Setup](#backup-storage-setup).

## Configuration

### Cluster

```yaml
replicas: 3

image: semitechnologies/weaviate:1.39.18
```

### Authentication

```yaml
# REQUIRED PREREQUISITE SECRET — an opaque secret (encoding: plain) whose
# payload is the API key. Create it before you install (see Prerequisites).
apiKeySecretName: my-weaviate-api-key

# Username the API key maps to. Not a secret — it is the admin-list identity.
apiUser: admin@example.com
```

### Query Behavior

```yaml
queryDefaultsLimit: 25          # default result limit for queries
defaultVectorizerModule: none   # none, or a provider e.g. text2vec-openai
```

Leave `defaultVectorizerModule: none` when you supply your own vectors. Set it to a provider module to have Weaviate call that provider's embedding API on insert and query, for collections whose definition names no vectorizer. Collections Weaviate creates automatically on the first insert (auto-schema) do not use it; define the collection first, or name the vectorizer in it.

### AI Modules

```yaml
modules:
  enabled: []   # e.g. [text2vec-openai, generative-anthropic]

  openai:
    apiKeySecretName: ""       # e.g. my-weaviate-openai-key
  anthropic:
    apiKeySecretName: ""       # e.g. my-weaviate-anthropic-key
  cohere:
    apiKeySecretName: ""       # e.g. my-weaviate-cohere-key
  huggingface:
    apiKeySecretName: ""       # e.g. my-weaviate-huggingface-key
```

A provider is off until you name its secret — and naming it is what makes that provider live and **billable**. `modules.enabled` does **not** gate this: Weaviate loads the API-based modules regardless of the list, so a vector-less insert generates a real embedding even with it empty. Only supply a key for a provider you intend to use.

| Module | Provider | Secret knob |
|---|---|---|
| `text2vec-openai`, `generative-openai`, `qna-openai` | OpenAI | `modules.openai.apiKeySecretName` |
| `generative-anthropic` | Anthropic | `modules.anthropic.apiKeySecretName` |
| `text2vec-cohere`, `generative-cohere` | Cohere | `modules.cohere.apiKeySecretName` |
| `text2vec-huggingface` | Hugging Face | `modules.huggingface.apiKeySecretName` |

### Resources

```yaml
cpu: 2
memory: 4Gi
```

Vector indexes are RAM-resident; size memory roughly as `vectors × dimensions × 4 bytes × 1.5`.

### Storage

```yaml
volumes:
  data:
    initialCapacity: 20   # GiB per replica (platform minimum 10)
    autoscaling:
      maxCapacity: 200
      minFreePercentage: 20
      scalingFactor: 1.5
    snapshots:
      schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
      retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Placement

```yaml
multiZone:
  enabled: false   # true = spread replicas across AZs (location must support it)
```

### Access

```yaml
internalAccess:
  type: same-gvc   # none | same-gvc | same-org | workload-list
  workloads: []    # used only with workload-list
  # workloads:
  #   - //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

Weaviate is reachable only from inside Control Plane — this template opens no public endpoint. A firewall change takes up to a couple of minutes to take effect.

### Backup

```yaml
backup:
  enabled: false
  provider: aws            # aws | gcp
  schedule: "0 2 * * *"    # cron in UTC — daily at 02:00

  resources:
    cpu: 250m
    memory: 256Mi

  aws:
    bucket: my-weaviate-backup-bucket
    region: us-east-1
    cloudAccountName: my-s3-cloud-account
    policyName: my-weaviate-backup-policy
    path: weaviate/backups

  gcp:
    bucket: my-weaviate-backup-bucket
    cloudAccountName: my-gcs-cloud-account
    path: weaviate/backups
```

## Backup Storage Setup

Each run writes a full snapshot of every collection to `{path}/{backup-id}/` in your bucket.

### AWS S3


<b>Upgrading from 1.1.0:</b> this version removes <code>aws::ReadOnlyAccess</code> from the backup identity.
That managed policy granted read access to every bucket in your AWS account and contained no write actions,
so it was never carrying the backup itself — but it <i>was</i> silently supplying any read action your
bucket-scoped policy happened to omit. <b>Update your IAM policy to the full action list in this section before
upgrading</b>; if it already matches, no action is needed. Nothing else changes.


1. Create the bucket. Set `backup.aws.bucket` and `backup.aws.region` to match.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the AWS account holding it, and set `backup.aws.cloudAccountName`.
3. Create an AWS IAM policy with the JSON below (replace `YOUR_BUCKET_NAME`), then set `backup.aws.policyName` to its name.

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

### GCS

1. Create the bucket. Set `backup.gcp.bucket` to match.
2. Create a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the GCP project, and set `backup.gcp.cloudAccountName`.
3. Grant the cloud account's service account the **Storage Admin** role (`roles/storage.admin`), so Control Plane can bind the workload identity to the bucket. The template binds the identity to `roles/storage.objectAdmin` on exactly that bucket, and nothing more.

### Restoring

Exec into any replica and POST to the restore endpoint. Use `gcs` instead of `s3` for GCP, and replace `BACKUP_ID` with the backup name from your bucket:

```sh
wget -qO- --header='Authorization: Bearer YOUR_API_KEY' \
  --header='Content-Type: application/json' --post-data='{}' \
  'http://localhost:8080/v1/backups/s3/BACKUP_ID/restore'
```

Poll the same URL without `--post-data` for progress. A restore fails if a collection from the backup already exists — drop it first, or restore into a fresh deployment.

## Connecting

| What | Where |
|---|---|
| Cluster (load balanced) | `{release}-weaviate.{gvc}.cpln.local` |
| A specific replica | `{release}-weaviate-{n}.{gvc}.cpln.local` |
| REST / GraphQL port | `8080` |
| gRPC port | `50051` |
| Credentials | the API key in the secret named by `apiKeySecretName`; username `apiUser` |
| Public endpoint | none — internal access only |

```sh
curl -H "Authorization: Bearer YOUR_API_KEY" \
     http://{release}-weaviate.{gvc}.cpln.local:8080/v1/meta
```

## Upgrading from 1.3.0

1.4.0 moves Weaviate from 1.38.25 to 1.39.18, the latest patch of the next minor release. The 1.38 line no longer receives the dependency and base-image security fixes that 1.39 carries. Weaviate supports upgrading one minor version at a time, and this is one step from every earlier version of this template, all of which run 1.38. Upgrade with the same values file; the nodes restart one at a time on their existing data. If your values pin `image`, set it to `semitechnologies/weaviate:1.39.18`, or the upgrade keeps the old version.

- **Take a backup first**, with the backup module or a volume snapshot (`cpln volumeset snapshot create RELEASE-weaviate-data --snapshot-name before-1-39 --gvc GVC`).
- **Auto-schema no longer applies `defaultVectorizerModule`.** A collection Weaviate creates on the first insert gets a named vector `default` with no vectorizer. If you rely on auto-created collections being vectorized, create the collection with its vectorizer before inserting.
- **Provider keys from this template's secrets go only to the provider's own URL.** A collection or request that sets a custom base URL must now send its own provider key in a request header.

## Important Notes

- **Never turn `multiZone.enabled` off once it has been on.** Each replica's volume stays in the zone it was created in, so with multi-zone off a replica whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning it on later is safe. `cpln helm upgrade` does not reuse earlier values, so keep the setting in your values file on every upgrade. To recover, upgrade again with it on, then force a redeployment of the affected workload.
- **Create the API-key secret before you install.** Without it the deployment waits on a secret that does not exist and looks broken rather than failing.
- **Back up the API key yourself.** Rotating it means updating the secret and restarting the cluster; losing it locks you out of every collection.
- **Use at least 3 replicas in production.** Raft needs a quorum to elect a leader and accept schema changes; a 2-node cluster cannot lose a node.
- **Supplying a provider key is what activates it, not `modules.enabled`.** Weaviate loads the API-based modules regardless of that list, so a key added "just to configure it" is a live, billable integration.
- **Any provider or backup setting opens outbound internet access** on the Weaviate workload. With neither, it has no egress at all.
- **Restore is not a merge.** It refuses to overwrite a collection that already exists on the cluster.
- **Upgrading from 1.1.1 or earlier turns on daily volume snapshots, and uninstalling now takes a final snapshot.** Earlier versions took no volume snapshots at all. Set `volumes.data.snapshots.schedule: ""` to keep scheduled ones off.
- **The cloud identity no longer attaches the `cpln-connector` AWS policy.** Only your own bucket-scoped policy is attached; it is all the workload needs. No action is needed on upgrade.
- **Every replica now rejoins the cluster after a restart.** In 1.1.1 and earlier, replica 0 started a cluster of its own whenever it restarted after the others (a rolling upgrade, a reschedule), leaving it split from replicas 1 and 2 and the data on them unreadable through it. Each replica now joins through all of its peers. Upgrade to this version before restarting a 1.1.1 cluster.

## Links

- [Weaviate Documentation](https://docs.weaviate.io/weaviate)
- [REST API Reference](https://docs.weaviate.io/weaviate/api/rest)
- [Modules](https://docs.weaviate.io/weaviate/configuration/modules)
- [Authentication and Authorization](https://docs.weaviate.io/deploy/configuration/authentication)
- [Backups](https://docs.weaviate.io/deploy/configuration/backups)
