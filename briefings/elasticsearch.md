# Elasticsearch — maintainer briefing

**What it is.** An Elasticsearch 8 cluster with security always on (login + TLS transport) from 2.0.0, an
optional Kibana UI and optional snapshot backups to S3 or GCS. Deploys into an existing GVC.

**Common use cases.** Application and log search, analytics dashboards through Kibana, and any workload
already written against the Elasticsearch API rather than OpenSearch's.

## Architecture

| Resource | Notes |
|---|---|
| workload `-elasticsearch` (stateful) | `replicas` nodes, **must be odd** for master quorum; REST on 9200 (plain HTTP in the GVC, mesh mTLS), TLS transport on 9300 |
| workload `-kibana` *(optional, on)* | the UI; connects as `kibana_system`; users log in as `elastic` |
| volumeset | per-node data directory; daily volume snapshots kept 7 d from 1.1.0 |
| secret `-startup` | node startup script: signs the transport cert from the user's CA, loads `bootstrap.password`, sets `kibana_system`'s password |
| workload `-backup-setup` *(optional)* | one-time job registering the snapshot repository and SLM policy, as `elastic` |
| identity + policy (nodes) | `reveal` on startup, credentials and CA secrets; bucket-scoped cloud binding when backups are on |
| client identity + policy (2.0.0) | Kibana and the backup job; `reveal` on the credentials secret only, never the CA key; rendered only while Kibana or the setup job is on |

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `image` | `docker.elastic.co/elasticsearch/elasticsearch:8.17.0` | |
| `replicas` | `3` | must be odd |
| `jvmHeap` | `3g` | leave headroom below the container memory limit for off-heap |
| `security.credentialsSecretName` | `my-elasticsearch-credentials` | prerequisite dictionary: `password` (elastic), `kibanaPassword` (kibana_system) |
| `security.caSecretName` | `my-elasticsearch-ca` | prerequisite dictionary: `keystore` (base64 PKCS#12 CA + key), `passphrase` |
| `kibana.enabled` | `true` | UI, private (port-forward) |
| `backup.enabled` | `false` | `aws` or `gcp` |

## Design decisions (2.0.0, ticket 5632)

- **No switch to turn security off** (maintainer decision). Both secret names fail at render when empty, mirrored in the wizard.
- **Transport TLS from a user CA, cert signed per node at every start** with `elasticsearch-certutil cert --pass ""` (blank-password PKCS#12, file 0600), `verification_mode: certificate`, so no per-node SANs. Same CA shape as opensearch 2.x, so CI reuses the `pkcs12` generator; a chart-generated CA (Helm `genCA`) was rejected: it changes on every render and would split the cluster on upgrade.
- **`elastic` password = keystore `bootstrap.password`, rebuilt from the secret at every start.** That makes the secret authoritative (rotation = update secret + force-redeployment) as long as nobody sets elastic's password through the API; README says not to. `kibana_system` is set through the API by a background loop on every node at every start.
- **HTTP layer stays plain** inside the GVC: mesh mTLS covers the wire and no client needs a CA.

## Troubleshooting traps

- **A missing prerequisite secret wedges the nodes silently** (`get-deployments` → `status.versions[].message`).
- **Upgrade from 1.x is a full-cluster restart in effect:** TLS and non-TLS nodes cannot talk, so the cluster serves nothing from when the old nodes lose quorum until enough new nodes join. README offers snapshot → new install → restore as the outage-free path. New reveal grants on upgrade may need a force-redeployment after a few minutes.
- **multiZone is one-way:** true → false strands replicas whose volumes are in another zone. Wizard blocks it; README says so.
- **`jvmHeap` is not derived from `resources`.** A heap above about half the limit gets the node OOM-killed.
- **Snapshot caveats as opensearch:** enabling backups on a running cluster fails until every node has rolled; the IAM policy needs both bucket ARNs.
- `curlimages/curl:latest` (backup job) is an unpinned tag inherited from 1.x.

## What 2.0.0 changed

- Security on with no escape hatch; two required prerequisite secrets; separate client identity; every internal caller (preStop shutdown call, backup setup, Kibana) authenticates.
- README restructured to the seven sections; restore guidance now names indices instead of restoring `*`.
- E2E: baseline `2.0.0` (CI-generated secrets), upgrades from 1.1.0 and 1.0.0 with new values; new checks `auth-required`, `neighbour-needs-credentials`, `transport-tls`; older baselines gained `curl_auth: ""`.

## Follow-ups

- Kibana encryption keys (`xpack.security.encryptionKey`, `xpack.encryptedSavedObjects.encryptionKey`) are not set, so sessions end on a Kibana restart and alerting/connectors stay limited; out of scope for 5632.

## Earlier versions

- **1.1.0:** daily volume snapshots (work item 5219); `cpln-connector` dropped from the AWS identity.
