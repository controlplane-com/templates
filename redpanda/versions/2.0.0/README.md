# Redpanda

> **Upgrading from 1.x:** the Admin API now requires a superuser login, and the public firewall
> lists refuse whole-internet ranges. See [Upgrading from 1.x](#upgrading-from-1x) before you upgrade.

Redpanda is a Kafka-compatible streaming platform written in C++. It implements the Kafka wire protocol natively, so any Kafka client, SDK, or tool works with it without modification. This template deploys a stateful Redpanda broker cluster with SASL authentication, Schema Registry, an optional HTTP Proxy, and an optional web console.

## Architecture

- **Broker cluster** — a `stateful` workload of 1, 3, or 5 Redpanda brokers forming a Raft quorum, each with its own persistent volume
- **Volume set** — one block volume per broker, holding the topic data directory
- **Startup-script secret** — assembles `redpanda.yaml` and the first-boot cluster properties inside the container from the injected SASL credentials
- **Console** (optional, on by default) — Redpanda Console web UI, closed to the internet by default
- **Console startup-script secret** (optional) — assembles the console config inside the container
- **Identity + policy** — grants the workloads `reveal` on exactly the secrets they mount
- **Domain** (optional) — created only when external Kafka access or a console domain is configured

## Prerequisites

**Create the SASL credential secrets BEFORE you install.** Every entry in `redpanda.auth.users` names a `dictionary` secret holding the keys `username` and `password`. If a named secret does not exist, the deployment wedges silently — see Important Notes for how to diagnose that.

The first entry is the cluster superuser: the console, the Schema Registry client, (when enabled) the HTTP Proxy and the brokers' own hooks authenticate as it, to the Kafka API and to the Admin API.

```sh
cpln secret create-dictionary \
  --name my-redpanda-admin-credentials \
  --entry username=admin \
  --entry password='CHOOSE-A-STRONG-PASSWORD'
```

Add one secret per additional user, and one `credentialsSecretName` entry per secret.

Read a secret back in plaintext with `-o yaml` — without it the values are redacted:

```sh
cpln secret reveal my-redpanda-admin-credentials -o yaml
```

Use `printf`, not `echo`, if you pipe a generated password in from elsewhere: `echo` appends a newline, which Redpanda cannot carry in a config value. The startup script detects that and fails with a message naming the secret and key, rather than starting a cluster that rejects every login.

Nothing else is required for a default install. External Kafka access over the internet additionally needs a domain you control and a dedicated load balancer — see External Kafka Access.

## Configuration

**Cluster size and resources** — `smp` is the number of Seastar reactor threads and must match the floor of the CPU limit:

```yaml
redpanda:
  name: cluster              # broker workload is named {release}-{name}
  image: redpandadata/redpanda:v26.1.9
  env: []                    # extra environment variables for the broker container
  replicas: 3                # 1, 3, or 5 — Raft needs an odd number for quorum
  maxCpu: 1500m
  maxMemory: 4Gi
  minCpu: 500m
  minMemory: 2Gi
  smp: 1                     # Seastar reactor threads; floor of the cpu limit
  reserveMemory: 1G          # held back for the OS; Redpanda uses (memory - reserveMemory)
  multiZone: false
```

**Storage** — each broker gets its own persistent volume. For high-throughput production workloads switch to `high-throughput-ssd` (minimum 200 GiB):

```yaml
redpanda:
  volume:
    initialCapacity: 10                     # in GB
    performanceClass: general-purpose-ssd   # or high-throughput-ssd
    fileSystemType: xfs                     # xfs / ext4
    # customEncryption:                     # optional AWS KMS volume encryption
    #   enabled: true
    #   region: aws-us-east-2
    #   keyId: arn:aws:kms:us-east-2:1234567890:key/your-key-id
```

After deploying with custom encryption enabled, open each created volume in the Control Plane console, click `spec`, and follow the **AWS Custom Encryption Instructions** to finish the setup.

**Authentication** — SASL is always enabled. Each user's credentials are a prerequisite secret (see Prerequisites); the first entry becomes the cluster superuser:

```yaml
redpanda:
  auth:
    saslMechanism: SCRAM-SHA-256          # SCRAM-SHA-256 / SCRAM-SHA-512
    users:
      - credentialsSecretName: my-redpanda-admin-credentials
      # - credentialsSecretName: my-redpanda-app-credentials
    superusers: []                        # extra usernames created outside this chart
```

A user that is not a superuser is denied on every topic until you grant it ACLs with `rpk security acl create`.

**Listeners** — the Kafka, Admin API, Schema Registry and (optional) HTTP Proxy ports. The Admin API requires HTTP basic auth as a superuser:

```yaml
redpanda:
  listeners:
    kafka:
      internal:
        port: 9092
      # external:                          # see External Kafka Access below
      #   directReplicaRouting:
      #     containerPort: 9094
      #     publicAddress: redpanda.example.com
    adminApi:
      port: 9644
    schemaRegistry:
      port: 8081
    pandaproxy:
      enabled: false                       # HTTP Proxy (REST) for produce/consume
      port: 8082
```

**Cluster identity and extra cluster properties** — `extra_configurations` and the chart's own cluster properties (superusers, SASL, the Admin API login, default replication) are re-applied on every start of broker 0, so a value you change takes effect on upgrade, and a change made with `rpk cluster config set` to one of them is reset:

```yaml
redpanda:
  secrets:
    cluster_id: ""                         # empty = generated on first boot
  extra_configurations: {}
    # auto_create_topics_enabled: false
    # log_retention_ms: '604800000'        # quote numbers of a million or more
```

**Broker firewall** — comment a rule out to disable that traffic entirely. `external_inboundAllowCIDR` is for external Kafka access only; without it, a `/0` range is refused:

```yaml
redpanda:
  firewall:
    internal_inboundAllowType: "same-gvc"  # same-org / same-gvc / workload-list / none
    # external_inboundAllowCIDR: "203.0.113.10/32"   # your Kafka clients' ranges, comma-separated
    # inboundAllowWorkload:
    #   - //gvc/my-gvc/workload/my-app
    # external_outboundAllowCIDR: "0.0.0.0/0"
```

**Console** — the web UI. External inbound is closed by default; see Redpanda Console:

```yaml
redpanda_console:
  enabled: true
  name: console
  image: redpandadata/console:v3.7.4
  maxCpu: 200m
  maxMemory: 256Mi
  minCpu: 50m
  minMemory: 64Mi
  replicas: 1
  timeoutSeconds: 30
  # domain: console.example.com               # requires opening external inbound below
  firewall:
    # internal_inboundAllowType: "same-gvc"
    # external_inboundAllowCIDR: "203.0.113.10/32"  # specific ranges only; see Redpanda Console
    external_outboundAllowCIDR: "0.0.0.0/0"
```

## Connecting

| What | Address | Credentials |
|---|---|---|
| Kafka API | `{release}-cluster.{gvc}.cpln.local:9092` | SASL, from your credentials secret |
| Admin API | `{release}-cluster.{gvc}.cpln.local:9644` | HTTP basic as a superuser (the first SASL user); `/v1/cluster/health_overview`, `/v1/status/ready` and `/public_metrics` stay open |
| Schema Registry | `{release}-cluster.{gvc}.cpln.local:8081` | HTTP basic, same SASL credentials |
| HTTP Proxy (if enabled) | `{release}-cluster.{gvc}.cpln.local:8082` | HTTP basic, same SASL credentials |
| Console (if enabled) | tunnel with `cpln port-forward` — see below | none — see Redpanda Console |

Bootstrap Kafka clients from the service address above. Each broker then advertises itself to clients as `{release}-cluster-N.{release}-cluster:9092` (N = 0, 1, 2…), so clients connect to the brokers under those names after the first metadata request. To reach one broker yourself, use its per-replica address:

```
replica-0.{release}-cluster.{location}.{gvc}.cpln.local:9092
replica-1.{release}-cluster.{location}.{gvc}.cpln.local:9092
```

Connect with `rpk` from a workload in the same GVC:

```bash
rpk topic list \
  -X brokers={release}-cluster.{gvc}.cpln.local:9092 \
  -X sasl.mechanism=SCRAM-SHA-256 \
  -X user=admin \
  -X pass=YOUR-PASSWORD
```

`rpk` sends the same `-X user` / `-X pass` to the Admin API as HTTP basic auth, so admin commands take them too (`rpk cluster health -X admin.hosts={release}-cluster.{gvc}.cpln.local:9644 -X user=admin -X pass=YOUR-PASSWORD`). Any other client of the Admin API sends an `Authorization: Basic` header for a superuser.

## Redpanda Console

Console has **no login of its own in this build**: authentication (OIDC and basic login) and role-based authorization are Redpanda Enterprise features, so an unlicensed console runs in "static service account" mode — there is no login screen, all users share the same access level, and that session carries the cluster superuser's SASL credentials. Anyone who can reach the console can browse and publish messages, create and delete topics, and manage consumer groups and ACLs.

External inbound is therefore closed by default. Reach the UI through a tunnel:

```bash
cpln port-forward {release}-console 8080:8080 --gvc {gvc}
# then open http://localhost:8080
```

To publish it to addresses you control, list them in `redpanda_console.firewall.external_inboundAllowCIDR` (comma-separated, such as your office or VPN egress `/32`). Because the console has no login, that list is its only protection: a `/0` range, an IPv4 range broader than `/8`, an IPv6 range broader than `/32` or an entry without a prefix length is refused at install. Setting `redpanda_console.domain` also needs that list. Firewall changes take up to a few minutes to apply.

## External Kafka Access

Brokers can be exposed over the internet with TLS via a public domain. Each broker advertises a per-replica subdomain and Control Plane routes clients to the correct broker using SNI.

**Requirements**

1. **A domain you control**, with DNS at your registrar.
2. **Dedicated Load Balancer** enabled on the GVC — required for external TCP routing. See [Configure Domain](https://docs.controlplane.com/guides/configure-domain#dedicated-load-balancing).
3. **DNS records added before deploying.** Disable proxying (e.g. Cloudflare's orange cloud) — TCP traffic must pass through directly:

| Type | Name | Value |
|------|------|-------|
| TXT | `_cpln.your-domain.com` | your Control Plane org name or org ID |
| CNAME | `@` | `{gvcAlias}.cpln.app` |
| CNAME | `_acme-challenge` | `_acme-challenge.cpln.app` |
| CNAME | `{release}-cluster-0-{location}` | `{gvcAlias}.cpln.app` |
| CNAME | `{release}-cluster-N-{location}` | `{gvcAlias}.cpln.app` |

Add one CNAME per broker replica, pointing at the GVC gateway rather than at a direct replica address. The `_acme-challenge` record lets Control Plane issue the certificate via DNS-01. The GVC alias is under GVC settings in the Control Plane console.

```yaml
redpanda:
  listeners:
    kafka:
      external:
        directReplicaRouting:
          containerPort: 9094
          publicAddress: your-domain.com
  firewall:
    external_inboundAllowCIDR: "203.0.113.0/24"   # your Kafka clients; any range is accepted here (SASL over TLS)
```

Each broker advertises `{release}-cluster-{ordinal}-{location}.{domain}`; use them all as the bootstrap list:

```bash
rpk topic list \
  -X brokers=my-cluster-0-aws-us-east-1.your-domain.com:9094,my-cluster-1-aws-us-east-1.your-domain.com:9094 \
  -X tls.enabled=true \
  -X sasl.mechanism=SCRAM-SHA-256 \
  -X user=admin \
  -X pass=YOUR-PASSWORD
```

For Kafka clients: `security.protocol=SASL_SSL`, `sasl.mechanism=SCRAM-SHA-256`, and the same bootstrap list.

## Upgrading from 1.x

`cpln helm upgrade` does not reuse earlier values: pass your values file on every upgrade. The checks below run against the values you pass.

- **The Admin API requires a login.** 2.0.0 turns on `admin_api_require_auth`: every Admin API request (port 9644) needs HTTP basic auth as a superuser, except the health and readiness status endpoints and `/public_metrics`. The brokers' hooks and the console already send the first SASL user's credentials. Your own tools that call the Admin API from other workloads — `rpk` with `-X admin.hosts`, scripts, operators — must add `-X user=… -X pass=…` (or an `Authorization: Basic` header) for a superuser, or they get `403`. The login is turned on by broker 0 as it restarts during the upgrade; there is no data migration.
- **Public firewall ranges are checked.** An upgrade is refused at render when the values you pass list `0.0.0.0/0`, `::/0` or a too-broad range in `redpanda_console.firewall.external_inboundAllowCIDR`, or a `/0` range in `redpanda.firewall.external_inboundAllowCIDR` without external Kafka access. Replace them with specific ranges, or remove them and use `cpln port-forward` for the console.
- **Cluster properties now follow your values.** Before 2.0.0, `auth.superusers`, `extra_configurations` and the other cluster properties were read only when the cluster first formed, so later changes did nothing. From 2.0.0 broker 0 re-applies them on every start, which also resets them if they were changed with `rpk`. Before upgrading, add any superuser you granted with `rpk cluster config set superusers` to `auth.superusers`, or it loses superuser rights.
- **`redpanda.acl.allowEveryoneIfNoAclFound` was removed.** It was never a Redpanda setting, so it had no effect: a user without a matching ACL has always been denied. `false` is still accepted; `true` is refused. Grant access with `rpk security acl create`.
- **From 1.0.x:** each `auth.users[]` entry takes a `credentialsSecretName` naming a `dictionary` secret with `username` and `password` (the plaintext keys are refused), created with the credentials the cluster already uses. From 1.1.x: the resource limits are `maxCpu`/`maxMemory` (the old `cpu`/`memory` keys are refused).

## Important Notes

- **Never turn `redpanda.multiZone` off once it has been on.** Each replica's volume stays in the zone it was created in, so with multi-zone off a replica whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning it on later is safe. `cpln helm upgrade` does not reuse earlier values, so keep the setting in your values file on every upgrade. To recover, upgrade again with it on, then force a redeployment of the affected workload.
- A missing prerequisite secret wedges the deployment **silently**: `cpln logs` returns zero lines because the container never starts. The only diagnostic is `cpln workload get-deployments {release}-cluster --gvc {gvc} -o yaml` → `status.versions[].message`, which names the missing secret. After you create it, the deployment recovers on its own after several minutes, or at once with `cpln workload force-redeployment {release}-cluster --gvc {gvc}`.
- Anyone who can reach the console acts as the cluster superuser — there is no login. Keep external inbound closed unless the console sits behind your own authenticating proxy.
- The console may restart a few times on a cold install, logging `Invalid credentials`, until the brokers are up; it recovers with no action needed.
- The Admin API login is the first SASL user's credentials. If that user's username or password contains `:`, a new cluster turns the login on from broker 0's start hook shortly after it forms, rather than from its first start; choose credentials without `:` to avoid that window.
- SASL users are created by broker 0 when it starts and then live in the cluster's metadata. Editing a credentials secret afterwards does not rotate the user — update the user with `rpk security user update` and change the secret to match.
- `replicas` must be 1, 3, or 5; an even count cannot form a Raft quorum and is rejected at install. Changing it changes broker membership, so treat it as a deliberate cluster operation.
- The topic-data volume set is snapshotted daily by default (`volume.snapshots.schedule: 0 0 * * *`), kept 7 days, with a final snapshot on delete. Set `schedule: ""` to keep only the final-on-delete snapshot.
- A rolling upgrade is not serialized by the platform for a stateful workload, so brokers may restart together. Configure producers and consumers to retry.

## Links

- [Redpanda documentation](https://docs.redpanda.com/)
- [Redpanda Console documentation](https://docs.redpanda.com/current/console/)
- [Console authentication (Enterprise)](https://docs.redpanda.com/current/console/config/security/authentication/)
- [rpk CLI reference](https://docs.redpanda.com/current/reference/rpk/)
- [Redpanda cluster configuration properties](https://docs.redpanda.com/current/reference/properties/cluster-properties/)
