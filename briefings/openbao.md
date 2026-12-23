# OpenBao — Maintainer Briefing

## What it is
- Linux Foundation open-source fork of HashiCorp Vault: an infrastructure secrets engine (stores secrets, issues database credentials on demand, signs certificates, encrypts data via API) with a Vault-compatible API/CLI. License: MPL-2.0 (permissive open source with per-file share-back; no paid tiers or registration).
- Not the same job as infisical: infisical = app-secrets workflow (UI, environments, developer ergonomics); OpenBao = the engine underneath (dynamic credentials, PKI — certificate issuance, transit — encryption-as-a-service, plus drop-in compatibility for existing Vault tooling). Teams migrating off Vault want this, not infisical; they complement each other in the catalog.

## Common use cases
- Drop-in replacement for HashiCorp Vault (Vault went BSL — source-available, no longer open source) using existing Vault agents/CLI/integrations.
- Dynamic short-lived database credentials instead of shared static passwords.
- Internal PKI: issue and rotate TLS certificates for services.
- Transit encryption: apps call the API to encrypt/decrypt without holding keys.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-openbao` (stateful, 1 replica, :8200) | `openbao/openbao:2.7.4` — HTTP API + web UI; runs non-root (`uid 100 openbao`, `filesystemGroupId: 1000`) |
| `{release}-openbao-data` volumeset (10Gi) | raft data (integrated storage) at `/openbao/data`; daily snapshots kept 7 d from 1.1.0 (none were ever taken in 1.0.0), final snapshot on uninstall |
| `{release}-openbao-config` secret (opaque) | rendered HCL server config, file-mounted |
| `{release}-openbao-identity` / `-policy` | `reveal` on exactly the config (+ unseal-key secret in static mode); carries the cloud-account link in KMS modes |

- Container TLS off; the platform edge terminates HTTPS on the `*.cpln.app` endpoint, mesh mTLS covers internal traffic. Public access is OFF by default.
- No dependencies, no GVC created.

## Key knobs
| Knob | Default | Meaning |
|---|---|---|
| `openbao.image` | `openbao/openbao:2.7.4` | KMS modes need 2.7+ (digest-pinned seal plugin) |
| `openbao.resources.*` | 250m/1000m · 256Mi/1Gi | minCpu:cpu is exactly 4:1 — the platform cap; do not widen |
| `seal.type` | `static` | auto-unseal mode: `static` \| `awskms` \| `gcpckms` — all three live-verified |
| `seal.static.secretName` | `my-openbao-unseal-key` | prerequisite opaque secret with a 32-byte key |
| `seal.aws.{kmsKeyId,region,cloudAccountName,policyName}` | placeholder ARN / `us-east-1` / `my-aws-cloud-account` / `my-openbao-kms-policy` | keyless KMS via cloud account + a customer-managed key-scoped IAM policy |
| `seal.gcp.{project,region,keyRing,cryptoKey,cloudAccountName}` | placeholders (`region: global`) | keyless Cloud KMS; needs the post-install key grant below |
| `volumeset.capacity` | `10` | GiB of raft data (minimum 10) |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | 1.1.0; `""` = off. A snapshot is readable only under the same seal key |
| `initialized` | `false` | 2.0.0; the user's statement that `bao operator init` has run. Renders nothing; `publicAccess.enabled: true` fails at render unless it is `true` (`openbao.validateInitialized`, mirrored in the wizard) |
| `publicAccess.enabled` / `internalAccess.type` | `false` / `same-gvc` | private by default; public needs `initialized: true`; `workload-list` + `internalAccess.workloads` tested (allow AND deny) |

Prerequisite secret (static mode), exact form:
`printf '%s' "$(openssl rand -hex 32)" | cpln secret create-opaque --name my-openbao-unseal-key --encoding plain -f -`

## Availability posture
- **Single replica. No `replicas` knob.** Raft HA (multi-replica with quorum) IS supported in OSS, but peer join needs per-replica DNS, which has known platform routing flakiness — HA is a spike-gated follow-up. Recovery today = one container boot + auto-unseal: measured 104–126 s from a forced redeploy to unsealed-and-serving, zero manual steps, in every seal mode.

## Troubleshooting / considerations
- **Unseal key is WRITE-ONCE** (static mode): it decrypts the whole data store on every boot. Lost or rotated-in-place key = all data permanently unrecoverable. Same class as infisical's `ENCRYPTION_KEY`. The prerequisite secret must exist BEFORE install — a missing secret wedges the deployment and looks broken. Uninstall leaves the user's secret intact (verified).
- **One-time init is expected, and from 2.0.0 the server is NOT READY until it runs** (security ticket 5618: in 1.x the uninitialized server was ready, so any workload in the GVC — or the internet, if public — could `PUT /v1/sys/init` first and hold the root token). `bao operator init` through `cpln workload exec` prints the recovery keys + root token to the operator's terminal only — never stored by the template; close the window without saving and only wiping the volumeset recovers.
- **Probes**: readiness `?standbyok=true&sealedcode=200` (no `uninitcode`, so uninitialized = 501 = not ready; sealed stays ready while auto-unseal runs), `periodSeconds: 20`, so a never-ready server is restarted after ≈ 5 + 30 × 20 s ≈ 10 min — the window the user has to run init; an uninitialized server holds no state, so the restart loop is harmless. Liveness is TCP-only. Do not "fix" a 503 (sealed) by restarting.
- **Init inside the chart was rejected** (would need a policy that writes secrets, and a crash between init and the write loses the keys). Upstream 2.4+ declarative self-init was not used for the same reason (the root token would never reach the user).
- **`gcpckms` needs a POST-INSTALL key grant — the workload crash-loops until it exists.** The identity ships with **no `gcp.bindings`** (Cloud KMS resources are NOT a valid Control Plane identity binding target — every `//cloudkms.googleapis.com/...` form is rejected with `Unsupported resourceName`); the platform materializes the service account from `cloudAccountLink` alone. After install the user reads `status.objectName` from the identity and grants **BOTH** `roles/cloudkms.cryptoKeyEncrypterDecrypter` **and** `roles/cloudkms.viewer` on the ONE key to `{objectName}@{project}.iam.gserviceaccount.com`. Encrypt/decrypt alone is not enough — OpenBao calls `cloudkms.cryptoKeys.get` at startup and exits(1) without it. The workload self-heals ~30 s after the grant, no redeploy needed.
- **A broken gcpckms config installs "successfully".** The binding/permission failure surfaces asynchronously, so `cpln helm install` reports success while the workload crash-loops. Diagnose with `cpln identity get {release}-openbao-identity --gvc {gvc} -o yaml` → `status.gcp.usable` / `lastError`. Also a behavioral asymmetry worth knowing: in `awskms` a bad key still boots an uninitialized server (from 2.0.0 not ready, as every uninitialized server is) and the failure shows only at `bao operator init`, but `gcpckms` exits at seal configuration.
- **`awskms` needs no post-install step** — the identity carries `cloudAccountLink` + `policyRefs: [{policyName}]` (`cpln-connector` dropped in 1.1.0, ruling 2026-11-20; the KMS calls are authorized by the key-scoped policy alone) and is usable on first apply. Least privilege confirmed at the AWS layer: the materialized role held exactly `cpln-connector` + the key-scoped customer policy in 1.0.x; 1.1.0 attaches only the customer policy, zero inline policies, no `ReadOnlyAccess`.
- **Keyless is genuine in both KMS modes** — the container has no `AWS_*`, `GOOGLE_*`, or `GCLOUD_*` variable and no `BAO_UNSEAL_KEY`; init/unseal reach KMS through the cloud-account identity.
- **KMS seals are external plugins from 2.1.0 (OpenBao 2.7)**: `awskms`/`gcpckms` render a declarative `plugin "kms" "<seal>"` stanza with the official openbao-plugins OCI image pinned by index digest (`seal.aws.pluginImage` / `seal.gcp.pluginImage`, render fails without `@sha256:`), `plugin_auto_download = true`, `plugin_directory = /openbao/data/plugins`. First boot downloads it from `ghcr.io` (needs outbound HTTPS); later boots log `plugin is cached on disk, skipping download`. The volumeset allows exec. The static seal is built in and unchanged. Bumping the plugin = new digest in values (no image of ours).
- **Do not switch `seal.type` after initialization** — the seal wraps existing data; changing modes needs an OpenBao seal migration, not a values change.
- **Uninstall deletes the volumeset** (all stored secrets); the final snapshot (kept `retentionDuration`, 7 d) and, from 1.1.0, the daily ones are the only rollback for an accidental uninstall. A reinstall starts uninitialized.
- Cosmetic log noise that is not a fault: `raft FSM db file has wider permissions than needed` (setgid volumeset dir), and single-node-raft drain churn (`unlocking HA lock failed: cannot find peer`, `Raft RPC layer closed`) during replica replacement.

## What 1.1.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). 1.0.0 and earlier rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`openbao.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply. A snapshot restores only under the same seal key.
- E2E tests onboarded (`initialized-unsealed`, `kv-write-read`, `bad-token-refused`, `data-survives-upgrade`; static seal with a CI-generated key; the first check runs `bao operator init` and keeps the CI root token on the data volume; upgrade from 1.0.0).

## What 2.0.0 changed (security ticket 5618)

- Readiness drops `uninitcode=200`: a fresh server is not ready, so it takes no mesh or public traffic until `bao operator init` runs through `cpln workload exec`. New value `initialized: false`; `publicAccess.enabled: true` fails at render unless `initialized: true` (wizard rule mirrors it; a warning-severity rule warns against `initialized: true` on an install).
- Major version: a public 1.x release must add `initialized: true` or its upgrade fails at render (safe failure). A private or initialized release is otherwise unaffected; a 1.x release that never initialized goes not ready.
- E2E: a fresh 2.0.0 install cannot become ready without init, so CI needs a pre-ready exec step in the runner (see the PR); checks `uninitialized-not-ready` (before init the service address `{release}-openbao.{gvc}.cpln.local:8200/v1/sys/init` answers nothing for 120 s; after init it answers `{"initialized":true}`) and `reinit-refused` (second `PUT /v1/sys/init` → 400 `Vault is already initialized`). The public+uninitialized render refusal is a render gate, not an E2E row.

## What 2.1.0 changed

- OpenBao 2.6.1 → 2.7.4 (the 2.6 line ended at 2.6.6). Fixes the CRITICAL GHSA-rh46-vc3j-w2w3 (token creation) and GHSA-j6wc-jpvg-xfxq (RCE via raft snapshot-force) plus the 2026-12-17 batch fixed only in 2.7.4 (GHSA-6746-jjxj-w8mv ACL path canonicalization, GHSA-g232-fw5f-824v MySQL `allowAllFiles`, and mediums).
- KMS modes install the seal plugin (above). Behaviour change: `awskms` now calls `DescribeKey` at seal setup, so a wrong key or policy crash-loops at boot (2.0.0 booted and failed at `bao operator init`); `gcpckms` already behaved that way.
- `gcpckms` identity renders `bindings: []`: the API now rejects a `gcp` block with neither `bindings` nor `serviceAccount` (`"gcp" must contain at least one of [serviceAccount, bindings]`), which breaks `gcpckms` installs of 1.0.0-2.0.0 at apply. Stored as sent (drift clean). Those READMEs carry an Important Notes line pointing gcpckms users to 2.1.0 (in place, render byte-identical).
- Static mode renders byte-identical apart from the image; a 2.0.0 static release upgrades in place and auto-unseals with its data (E2E `data-survives-upgrade`). New E2E check `server-2-7`.
- KMS modes proven live on 2.1.0 with throwaway keys: `awskms` and `gcpckms` each initialized through the plugin, auto-unsealed after a forced redeploy (`plugin is cached on disk, skipping download` → `unsealed with stored key`), KV read back, and a KMS-mode 2.0.0 → 2.1.0 upgrade unsealed under 2.7.4 with the 2.0.0 data intact (gcpckms from 2.0.0 plus only the `bindings: []` fix, since 2.0.0 itself no longer installs). The README's gcloud grant commands were run as written.

