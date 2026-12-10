# cpln-trivy

Automated vulnerability scanning for images stored in a Control Plane image registry. cpln-trivy scans each image with [Trivy](https://trivy.dev) on a schedule, stores the result as an HTML report in your own S3 bucket or Azure file share, and tags the image with a direct link to that report so it is one click away in the Control Plane console.

## Architecture

- **daemon** (cron workload): runs on `schedule`, queries the registry for images that have never been scanned (or whose scan is older than `rescanAfter`), and orchestrates the scans.
- **trivy-api** (sidecar on the daemon): wraps the Trivy CLI and returns an HTML report per image.
- **web-server** (serverless workload): receives each report from the daemon over an authenticated POST, stores it in S3 or the Azure file share, and serves the HTML publicly at `/URL/v2/{name}`, where the name is a hash of the image reference keyed with (a key derived from) the post token.
- **Identity and policies**: one identity carrying the AWS or Azure cloud-account binding for report storage, plus least-privilege policies — `reveal` on exactly the two prerequisite secrets, `edit` on images so scan tags can be written (it cannot delete images or change anything but tags), and `pull`/`view` for the scanning service account.
- **Storage**: your own S3 bucket (keyless, via the cloud account) or Azure file share mounted at `/app/data`.

After each scan the daemon tags the image with `cpln/trivy-scan` (the report URL) and `cpln/trivy-scan-time` (the scan timestamp).

## Prerequisites

### 1. Report post token — an **opaque** secret

**This secret must exist BEFORE you install.** The web-server's upload endpoint is reachable from the public internet — that is how the daemon reaches it, since the two workloads do not talk over the GVC network — and this bearer token is the only thing standing between the internet and your report storage. It is a prerequisite secret rather than a value so it never sits in plaintext in the Helm release.

```bash
printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-cpln-trivy-post-token --encoding plain -f -
```

Set `postToken.secretName` to that name. Read it back later with `cpln secret reveal my-cpln-trivy-post-token -o yaml` (the `-o yaml` is required — the default output does not show the value).

### 2. Registry service account — a service account plus an **opaque** secret

Trivy authenticates against the Control Plane image registry with a service account key.

1. [Create a service account](https://docs.controlplane.com/reference/serviceaccount) and add a key. Note the key value — it cannot be retrieved later. Set `serviceAccountName` to the service account's name.
2. Store the key in an opaque secret and set `trivyAuth.secretName` to its name:

```bash
printf '%s' 'your-service-account-key' | cpln secret create-opaque --name trivy-credentials --encoding plain -f -
```

**If either secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message`:

```bash
cpln workload get-deployments web-server --gvc GVC_NAME -o yaml
```

Use **`get-deployments`** — plain `cpln workload get` has no `versions` key. Create the missing secret and the workload recovers on its own after several minutes, or immediately with:

```bash
cpln workload force-redeployment web-server --gvc GVC_NAME
```

### 3. Report storage

An existing S3 bucket or Azure file share, plus the Control Plane cloud account for it — step by step under [Storage setup](#storage-setup).

## Configuration

### Storage backend

```yaml
storage:
  type: s3 # s3 or azureFileshare — configure only the matching block

  s3:
    cloudAccountName: my-aws-cloud-account # Control Plane AWS cloud account
    bucket: trivy-reports-bucket           # bucket must already exist
    region: us-east-1
    policyName: my-trivy-s3-policy         # bucket-scoped IAM policy (bare name)

  azureFileshare:
    cloudAccountName: my-azure-cloud-account # Control Plane Azure cloud account
    accountName: mystorageaccount            # Azure storage account name
    fileShare: trivy-reports                 # file share name
    scope: "" # /subscriptions/<id>/resourceGroups/<rg>/providers/Microsoft.Storage/storageAccounts/<name>
```

### Authentication

```yaml
postToken:
  secretName: my-cpln-trivy-post-token # your pre-created opaque secret (see Prerequisites)

trivyAuth:
  secretName: trivy-credentials # opaque secret holding the service account key

serviceAccountName: trivy-service-account # service account Trivy pulls images with
```

### Scanning

```yaml
schedule: "*/59 * * * *" # cron schedule for the scanning daemon
rescanAfter: 7d          # rescan images last scanned longer ago than this; "" = scan once only
```

### Workloads

```yaml
daemon:
  image: ghcr.io/controlplane-com/cpln-trivy-daemon:1.3.0
  resources:
    cpu: 1
    memory: 1Gi
  firewall:
    outboundAllowCIDR:
      - 0.0.0.0/0 # must reach the Control Plane API and the web-server

trivyApi:
  image: ghcr.io/controlplane-com/cpln-trivy-trivy-api:1.3.0
  resources:
    cpu: 2      # scanning is CPU-bound; lowering this lengthens every run
    memory: 4Gi

webServer:
  image: ghcr.io/controlplane-com/cpln-trivy-web-server:1.3.0
  resources:
    cpu: 150m
    memory: 128Mi
  autoscaling:
    minScale: 1
    maxScale: 3
  firewall:
    inboundAllowCIDR:
      - 0.0.0.0/0 # report URLs are publicly reachable; narrow this to keep them private
    outboundAllowCIDR:
      - 0.0.0.0/0 # must reach S3 or Azure storage
```

## Connecting

| What | Value |
|---|---|
| A report | the `cpln/trivy-scan` tag on the scanned image (`https://…/URL/v2/{name}`), in the console or via `cpln image get` |
| Web-server (public) | `status.canonicalEndpoint` from `cpln workload get web-server --gvc GVC_NAME -o yaml` |
| Web-server (internal) | not reachable inside the GVC (internal access is closed; the daemon uses the public endpoint) |
| Report upload | `POST /URL` on the web-server with `Authorization: Bearer <token>`, the token being your `postToken.secretName` secret's payload |
| Report storage | your S3 bucket, or the Azure file share mounted at `/app/data` |
| Registry auth | the service account key in your `trivyAuth.secretName` secret |

## Storage setup

Complete the steps for your chosen backend before installing.

### AWS S3

1. Create an S3 bucket in your AWS account. Set `storage.s3.bucket` to its name and `storage.s3.region` to its region.
2. Register an [AWS cloud account](https://docs.controlplane.com/guides/create-cloud-account) in Control Plane. Set `storage.s3.cloudAccountName` to its name.
3. Create an IAM policy with the JSON below (replace `YOUR_BUCKET_NAME`) and set `storage.s3.policyName` to the policy's name. Access is keyless — the workload identity vends temporary credentials at runtime, so no keys are stored.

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
                "s3:ListBucket"
            ],
            "Resource": [
                "arn:aws:s3:::YOUR_BUCKET_NAME",
                "arn:aws:s3:::YOUR_BUCKET_NAME/*"
            ]
        }
    ]
}
```

### Azure File Share

1. Create an Azure storage account and a file share within it. Set `storage.azureFileshare.accountName` and `storage.azureFileshare.fileShare`.
2. Register an [Azure cloud account](https://docs.controlplane.com/guides/create-cloud-account) in Control Plane. Set `storage.azureFileshare.cloudAccountName`.
3. Set `storage.azureFileshare.scope` to the storage account's full resource ID — the template grants the identity the **Reader and Data Access** role at exactly that scope.

## Viewing reports

Open any scanned image in the Control Plane console; its `cpln/trivy-scan` tag is a direct link to the HTML report. To list every scanned image from the CLI:

```bash
cpln image query --tag cpln/trivy-scan --max 0 -o json | jq -r '.items[].name'
```

## Maintenance

To rescan one image on the next run, remove its scan tags so the daemon treats it as unscanned:

```bash
cpln image tag IMAGE_NAME:TAG --remove-tag cpln/trivy-scan --remove-tag cpln/trivy-scan-time
```

To clear every scan tag and force a full re-scan (`--max 0` lists all images; the default stops at 50):

```bash
cpln image query --tag cpln/trivy-scan --max 0 -o json | jq -r '.items[].name' | \
  xargs -I{} cpln image tag {} --remove-tag cpln/trivy-scan --remove-tag cpln/trivy-scan-time
```

### Rotating secrets

Both prerequisite secrets are opaque. Rotate one by applying the whole secret with the new value (`cpln secret update` changes only description and tags). Save this as `rotate.yaml`:

```yaml
kind: secret
name: SECRET_NAME
type: opaque
data:
  encoding: plain
  payload: NEW-VALUE
```

```bash
cpln apply -f rotate.yaml
cpln secret reveal SECRET_NAME -o yaml
```

A running workload keeps the old value until it is redeployed. For the post token, redeploy **both** workloads together:

```bash
cpln workload force-redeployment daemon --gvc GVC_NAME
cpln workload force-redeployment web-server --gvc GVC_NAME
```

## Important Notes

- **Reports are readable by anyone with the URL.** There is no authentication on reads. The report name is a hash of the image reference keyed with (a key derived from) the post token, so it cannot be computed from an image name without the token, but anyone the URL is shared with (or who can read the image's tags, or the web-server workload's request logs, which record each requested path) can open the report. Narrow `webServer.firewall.inboundAllowCIDR` to your own network if reports must stay private. Narrowing it also blocks the daemon, so add the daemon's egress range when you do.
- **Upgrading from 1.2.0 or earlier**: report links change. Earlier versions named each report with a plain SHA-256 of the image reference, which anyone who knows an image name can compute, so 1.3.0 serves only the new `/URL/v2/` links and every old link returns 404 even though the old report is still in storage. On its first run after the upgrade the daemon re-scans every image whose `cpln/trivy-scan` tag is an old link, whatever `rescanAfter` says, and re-tags it with the new link; over a large registry that run is long. No values change. Once the run has finished, delete the old reports, which are the objects outside `v2/` (run this only if the bucket or share holds nothing but cpln-trivy reports):

  ```bash
  # AWS S3: list what would be deleted first, then run it without --dryrun
  aws s3 rm s3://YOUR_BUCKET_NAME --recursive --exclude 'v2/*' --dryrun
  aws s3 rm s3://YOUR_BUCKET_NAME --recursive --exclude 'v2/*'
  # Azure file share: old reports are files named with 64 hex characters at the share root
  az storage file delete-batch --account-name YOUR_STORAGE_ACCOUNT --source YOUR_FILE_SHARE --pattern '[0-9a-f]*'
  ```

  Add the authentication flags you normally use for that storage account to the `az` command (for example `--account-key`).
- **The images policy grants `edit`, not `manage`, from 1.3.0.** `edit` lets the daemon read images and write their scan tags, and nothing else; `manage` also allowed deleting any image in the org. The upgrade updates the policy in place.
- **Upgrading from 1.1.0**: `postToken` is no longer a value, and the render fails naming the replacement if it is still set. Copy the token your install already uses into the opaque secret (`cpln secret reveal RELEASE_NAME-secret -o json | jq -j .data.POST_TOKEN | cpln secret create-opaque --name SECRET_NAME --encoding plain -f -`) before upgrading, since the upgrade deletes the secret that holds it. A new random token works too, because the daemon and the web-server both switch to the secret in the same upgrade; use one if your token is the published default `changeme`.
- **After rotating the post token, force-redeploy both workloads** (see [Rotating secrets](#rotating-secrets)). Updating the secret alone redeploys nothing, and the daemon and the web-server must agree; a rotation that reaches only one of them fails uploads with 401.
- **Rotating the post token changes every report URL.** The report name is keyed with the token, so each image gets a new link when it is next scanned. Until then its tag keeps the old link, which still works because the old report stays in storage. To withdraw links that were shared too widely, rotate the token, delete everything under `v2/` in the bucket or share, and clear the scan tags (see [Maintenance](#maintenance)) so the next run re-scans every image.
- **A run covers every image in the organization**, not only images this install created, so the first run over a large registry is long. Overlapping runs are prevented (`concurrencyPolicy: Forbid`), so a long run simply delays the next scheduled one.
- **Rescans overwrite in place** — the report keeps its URL (as long as the post token is unchanged) and `cpln/trivy-scan-time` is refreshed, so links saved from the console stay valid.
- **Images deleted mid-run log a 404 tagging error** and the run continues. This is harmless.
- **Rotating the service account key**: add a new key to the service account, put it in the `trivyAuth.secretName` secret, force-redeploy `daemon`, then delete the old key. No reinstall needed.
- **The workloads are named `daemon` and `web-server` regardless of release name** — install this template only once per GVC.

## Links

- [Trivy documentation](https://trivy.dev/latest/docs/)
- [Control Plane service accounts](https://docs.controlplane.com/reference/serviceaccount)
- [Create a cloud account](https://docs.controlplane.com/guides/create-cloud-account)
- [Control Plane image registry](https://docs.controlplane.com/reference/image)
