# OpenBao

OpenBao is the Linux Foundation's open-source (MPL-2.0) fork of HashiCorp Vault — an identity-based secrets engine with a Vault-compatible API: KV storage, dynamic secrets, PKI, and transit encryption. This template deploys a single-node OpenBao server with integrated raft storage and hands-free auto-unseal.

## Architecture

- **OpenBao server** — a `stateful` workload (`{release}-openbao`, HTTP API + web UI on port 8200) with integrated raft storage; auto-unseals itself on every boot.
- **Volumeset** — persistent raft data (`/openbao/data`): all secrets, auth config, and cluster state. Snapshotted daily, plus a final snapshot on uninstall, each kept 7 days.
- **Config secret** — the rendered HCL server config, file-mounted.
- **Identity + policy** — `reveal` on exactly the secrets the server mounts; in the KMS seal modes the identity carries keyless (credential-free) cloud access — in `awskms` scoped by your key-scoped IAM policy (`seal.aws.policyName`), in `gcpckms` with no permissions of its own until you grant it access on the one key after install (see Auto-unseal setup).

## Prerequisites

- **Static seal (default): an opaque unseal-key secret — create it BEFORE installing.** The workload references it by name (`seal.static.secretName`, default `my-openbao-unseal-key`) and the deployment wedges on a missing secret:

  ```bash
  printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-openbao-unseal-key --encoding plain -f -
  ```

  **WRITE-ONCE — never change or delete this secret.** It wraps OpenBao's encryption barrier; losing or rotating it makes all stored data permanently unrecoverable.

- **KMS seal modes (`awskms` / `gcpckms`)**: a KMS key, a Control Plane cloud account, and a scoped grant — see **Auto-unseal setup** below. No unseal-key secret is needed.

- **After install: initialize the server once** with `bao operator init` through `cpln workload exec` (see **First run**). The server is not ready until then, and public access is refused until you set `initialized: true`.

## Configuration

### OpenBao server

```yaml
openbao:
  image: openbao/openbao:2.7.4
  resources:
    minCpu: 250m
    maxCpu: 1000m
    minMemory: 256Mi
    maxMemory: 1Gi
```

### Seal / auto-unseal

```yaml
seal:
  type: static                   # static | awskms | gcpckms — one mode only

  static:
    secretName: my-openbao-unseal-key   # opaque secret with a 32-byte hex/base64 key — MUST exist before install

  aws:                           # used only with type: awskms
    kmsKeyId: arn:aws:kms:us-east-1:111111111111:key/my-openbao-kms-key   # key ARN (or ID/alias)
    region: us-east-1
    cloudAccountName: my-aws-cloud-account
    policyName: my-openbao-kms-policy   # your IAM policy granting Encrypt/Decrypt/DescribeKey on the key
    pluginImage: ghcr.io/openbao/openbao-plugin-kms-aws:v0.1.1@sha256:24a0a1294385a34224848d0d6ff2c9287f9c9b0ded1de953cc539dc76ced160c   # seal plugin, pinned by digest

  gcp:                           # used only with type: gcpckms
    project: my-gcp-project
    region: global               # key ring location
    keyRing: my-openbao-keyring
    cryptoKey: my-openbao-key
    cloudAccountName: my-gcs-cloud-account
    pluginImage: ghcr.io/openbao/openbao-plugin-kms-gcp:v0.1.1@sha256:8cdd065e849c9e2efa95806292d130b332976761e253a42723289ca6f9be3790   # seal plugin, pinned by digest
```

From OpenBao 2.7 the AWS and GCP KMS seals are official external plugins
([openbao-plugins](https://github.com/openbao/openbao-plugins)). In the KMS modes the server downloads
the plugin named by `pluginImage` at first boot (outbound HTTPS to `ghcr.io`), keeps it on the data
volume, and checks it against the image digest on every boot. A `pluginImage` without an
`@sha256:` digest fails at render. The static seal is built in and downloads nothing.

### Storage

```yaml
volumeset:
  capacity: 10                   # GiB (minimum 10) — raft data: all secrets, auth config, cluster state
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Initialization

```yaml
initialized: false               # set true only after `bao operator init` has run (see First run)
```

### Access

```yaml
publicAccess:
  enabled: false                 # true = HTTPS API + web UI on the auto *.cpln.app endpoint; needs initialized: true
internalAccess:
  type: same-gvc                 # none | same-gvc | same-org | workload-list
  workloads: []                  # used only with workload-list
```

## Auto-unseal setup (KMS modes)

### AWS KMS (`seal.type: awskms`)

Access is keyless — the workload identity federates into your AWS account through a Control Plane cloud account; no static credentials anywhere.

1. Create (or pick) a symmetric KMS key. Set `seal.aws.kmsKeyId` to its ARN and `seal.aws.region` to its region.
2. If you do not have one, [create an AWS Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `seal.aws.cloudAccountName`.
3. Create an IAM policy with the following JSON (replace the ARN with your key's) and set `seal.aws.policyName` to its name:

```JSON
{
    "Version": "2012-10-17",
    "Statement": [
        {
            "Effect": "Allow",
            "Action": [
                "kms:Encrypt",
                "kms:Decrypt",
                "kms:DescribeKey"
            ],
            "Resource": "arn:aws:kms:us-east-1:111111111111:key/YOUR_KEY_ID"
        }
    ]
}
```

### GCP Cloud KMS (`seal.type: gcpckms`)

1. Create a key ring + symmetric crypto key in Cloud KMS. Fill in `seal.gcp.project`, `region` (key ring location), `keyRing`, and `cryptoKey`.
2. If you do not have one, [create a GCP Cloud Account](https://docs.controlplane.com/guides/create-cloud-account). Set `seal.gcp.cloudAccountName`.
3. Install, then grant the workload identity's service account access **on that one key**. Read the generated account name from the identity:

```bash
cpln identity get {release}-openbao-identity --gvc {gvc} -o json | jq -r '.status.objectName'
# service account is {objectName}@{project}.iam.gserviceaccount.com

SA={objectName}@{project}.iam.gserviceaccount.com
for ROLE in roles/cloudkms.cryptoKeyEncrypterDecrypter roles/cloudkms.viewer; do
  gcloud kms keys add-iam-policy-binding {cryptoKey} \
    --keyring {keyRing} --location {region} --project {project} \
    --member "serviceAccount:$SA" --role "$ROLE"
done
```

Both roles are required: `cryptoKeyEncrypterDecrypter` performs the seal/unseal, and `cloudkms.viewer` supplies the `cloudkms.cryptoKeys.get` call OpenBao makes at startup. Grant them on the key, never project-wide.

**Until the grant exists the workload crash-loops** with `PermissionDenied … cloudkms.cryptoKeys.get`; it heals itself shortly after the grant takes effect — no redeploy needed.

## First run — initialize once

Install with `publicAccess.enabled: false` (the default). The server boots **uninitialized and stays not ready**: it receives no traffic, and the platform restarts it periodically until it is initialized. The restarts lose nothing, because an uninitialized server holds no data. Initialize it exactly once:

```bash
cpln workload exec {release}-openbao --gvc {gvc} --container openbao -- bao operator init
```

**Save the printed recovery keys and initial root token immediately — they are shown once and stored nowhere.** The template never touches them. The server becomes ready shortly after, and from then on every restart auto-unseals with zero manual steps. Log in (`bao login <root-token>`, or the web UI at `http://localhost:8200/ui/` through `cpln port-forward {release}-openbao 8200:8200 --gvc {gvc}`), create scoped auth (e.g. userpass/OIDC), then revoke the root token per standard practice.

Then record that the server is initialized, and turn on public access if you want it, with an upgrade:

```yaml
initialized: true
publicAccess:
  enabled: true
```

## Upgrading from 2.0.0

- **Static seal:** nothing to change. The server restarts on OpenBao 2.7.4 and unseals from the same key.
- **KMS seals:** the restarted server downloads the seal plugin on its first boot (outbound HTTPS to `ghcr.io`) and then unseals with the same key as before. No values change is needed.
- **`awskms` now checks the key at every boot:** a wrong key or missing permission keeps the server from starting, where 2.0.0 booted and failed only at `bao operator init`.

## Upgrading from 1.x

An initialized 1.x release keeps its data, keys and root token; nothing to re-run. What changes:

- **A public release must add `initialized: true`** to its values, or the upgrade fails at render with a message saying so. A private release needs nothing.
- **The server is ready only once initialized.** An initialized server is unaffected; a 1.x release that never ran `bao operator init` goes not ready until you run it.
- **From 1.0.0 or earlier, daily volume snapshots turn on** (1.0.0 never took any). Set `volumeset.snapshots.schedule: ""` to keep them off.

## Connecting

| Target | Address | Credentials |
|---|---|---|
| Internal (same GVC) | `http://{release}-openbao.{gvc}.cpln.local:8200` | OpenBao token / auth method |
| Public API + UI (if enabled) | the canonical endpoint — read `status.canonicalEndpoint` (UI at `/ui/`) | OpenBao token / auth method |
| Health | `GET /v1/sys/health` | none |

External clients use `https://` (the platform edge terminates TLS); same-GVC clients use plain `http://` over the mesh's mTLS. The canonical hostname appears under `status.canonicalEndpoint` (`cpln workload get {release}-openbao --gvc {gvc} -o yaml`).

## Important Notes

- **Static mode: the unseal-key secret must exist before install and is WRITE-ONCE** — a missing secret wedges the deployment; a lost or changed key makes all stored data unrecoverable. Back the key up securely.
- **Do not switch `seal.type` after initialization** — the seal wraps the existing data; changing modes requires an OpenBao seal migration, not a values change.
- **KMS modes fetch the seal plugin from `ghcr.io` on first boot** (cached on the data volume afterwards); keep outbound HTTPS open and `pluginImage` pinned by digest.
- **`gcpckms` needs its key grant applied after install** (see the setup steps) — the workload crash-loops on `cloudkms.cryptoKeys.get` until then, and `cpln identity get {release}-openbao-identity --gvc {gvc} -o json` shows `status.gcp.usable` for diagnosis.
- **Data survives restarts and upgrades; uninstall deletes the volumeset** (final snapshot kept 7 days). A reinstall starts uninitialized.
- **Private by default** — public access needs `initialized: true`, set only after `bao operator init` has run.
- **If the exec session drops before `bao operator init` prints its output**, the keys are lost while the server is initialized: uninstall and reinstall (nothing is stored yet), then initialize again.
## Links

- [OpenBao docs](https://openbao.org/docs/)
- [Seal / auto-unseal configuration](https://openbao.org/docs/configuration/seal/)
- [Raft storage](https://openbao.org/docs/configuration/storage/raft/)
- [operator init](https://openbao.org/docs/commands/operator/init/)
- [GitHub](https://github.com/openbao/openbao)
