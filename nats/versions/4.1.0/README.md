# NATS

NATS is a high-performance, lightweight messaging system for pub/sub, queueing and request/reply, with an optional built-in persistence layer (JetStream). This template deploys a NATS cluster into an existing GVC — one cluster per location, joined into a cross-region super cluster over NATS gateways when you configure more than one.

## Architecture

- **Stateful NATS workload** — one cluster per configured location, `replicas` servers each; routes join servers within a location, gateways join the locations.
- **Volume set** *(optional)* — per-replica JetStream storage, created only when `jetstream.enabled` is true.
- **Secret** — the startup script that generates each server's `nats.conf` at boot.
- **Secret** *(optional)* — `nats_extra_config`, appended verbatim to the generated config.
- **Identity** — the workload's identity.
- **Policy** — `reveal` on this release's secrets, and on your credentials secret when authentication is on.
- **Policy** — `view` on the install GVC alone, so each server can check at boot that the GVC really has the locations it was configured for.

This chart does **not** create a GVC. It deploys into the one you install into.

## Prerequisites

None for a default install, beyond a GVC containing the location(s) you list in `locations`.

To require authentication, create a dictionary secret with the keys `username` and `password` **before** you install or upgrade, and set `auth.credentialsSecretName` to its name. Authentication is required for public access (`allowCIDR`):

```bash
cpln secret create-dictionary --name my-nats-credentials \
  --entry username=nats --entry password="$(openssl rand -hex 24)"
```

Store the plain password (any characters except a line break); a bcrypt hash is refused, because the servers also present the password to each other.

## Configuration

### Locations

```yaml
# Every location listed MUST already exist in the GVC you install into.
# One entry = one NATS cluster; `replicas` = servers in that cluster.
locations:
  - name: aws-us-east-1
    replicas: 3
```

The default is one location with three servers — the smallest shape that is both a real NATS cluster and installable on any single-location GVC. What cluster size buys you:

| Servers | Core NATS | JetStream |
|---|---|---|
| 1 | works | standalone; `R1` streams only, no fault tolerance |
| 2 | works | **refused by this chart** — quorum is 2 of 2, so losing either server takes JetStream down entirely; worse than one server |
| 3 | works | survives losing one server. NATS's recommended minimum |
| 5 | works | survives losing two servers |

Adding a **second location** does not change quorum arithmetic — it buys geographic locality. Each location is its own cluster, so clients connect to servers near them, and gateways forward only the traffic that has interested subscribers on the other side. JetStream's meta group spans the whole super cluster, so size the *total* server count against the table above, and give each location at least 3 servers if you want streams to survive losing a whole location.

### Image and resources

```yaml
image: nats:2.14.11-alpine # official NATS image tag — bump to upgrade NATS

resources:
  cpu: 100m
  memory: 256Mi
```

### Listeners

```yaml
nats_defaults:
  port: 4222 # client port
  cluster:
    port: 6222 # routes between replicas in the SAME location
  gateway:
    port: 7222 # gateways BETWEEN locations; unused with one location
  websocket:
    enabled: true # publishes the workload's public endpoint; Control Plane serves it on 443
    port: 8080
    compression: false
    noTls: true # Control Plane terminates TLS — leave true unless you supply certs
```

Monitoring is fixed on `8222` and is not published as a container port. The chart refuses at render time to bind a port Control Plane reserves, or to put two listeners on one port.

### Authentication

```yaml
auth:
  credentialsSecretName: "" # dictionary secret with `username` and `password`; empty = no authentication
```

When set, every connection must present these credentials: clients on 4222, WebSocket clients, and the route and gateway connections between the servers themselves. The credentials reach the servers at container start and never appear in the Helm release.

### Public access

```yaml
# Inbound public CIDRs for the WebSocket endpoint (Control Plane serves it on 443).
allowCIDR: []  # empty = no public access
```

The chart refuses to render a non-empty `allowCIDR` unless authentication is on: either `auth.credentialsSecretName`, or an `authorization` or `accounts` block in `nats_extra_config`. To open the WebSocket endpoint to your clients:

```yaml
auth:
  credentialsSecretName: my-nats-credentials
allowCIDR:
  - 203.0.113.0/24   # your clients' egress range
```

With authentication on, `0.0.0.0/0` is accepted for WebSocket clients whose addresses you cannot predict; the credentials are then the only protection.

### JetStream

```yaml
jetstream:
  enabled: false # set to true for durable streams, consumers, K/V and object store

volumeset:
  capacity: 10 # initial capacity in GiB per replica (minimum is 10)
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots of every server's volume, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall, or turning JetStream off) takes a final snapshot whatever the schedule, kept for `retentionDuration`.

### Extra configuration

```yaml
# Appended verbatim to the generated server config at startup. Stored in the Helm release as plain text:
# never put credentials here — use auth.credentialsSecretName.
nats_extra_config: ""
```

With `auth.credentialsSecretName` set, the chart refuses an `authorization` or `accounts` block here, since it would replace the generated credentials.

### Internal access

```yaml
internalAccess:
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads: [] # only used when type is workload-list; the NATS workload is added automatically
  #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

This list governs the route and gateway connections between the servers themselves, not just client traffic, so the chart always includes its own workload. `none` is refused for any multi-server deployment, because it would leave every server running alone.

## Connecting

| From | Address | Credentials |
|---|---|---|
| Another workload in the same GVC | `nats://RELEASE-nats.GVC.cpln.local:4222` | with authentication on, the `username` and `password` from your secret; otherwise none |
| The internet, over WebSocket | `wss://RELEASE-nats-GVCALIAS.cpln.app` | the same |
| A specific server (clustering, debugging) | `replica-N.RELEASE-nats.LOCATION.GVC.cpln.local:4222` | the same |

Clients pass the credentials as options (`nats --user USERNAME --password PASSWORD`, or the user/password options of your client library), or in the URL as `nats://USERNAME:PASSWORD@host:4222` with the password URL-encoded. A workload can read them from the same secret with `cpln://secret/SECRET_NAME.username` and `.password` env vars, given `reveal` on the secret.

Read the real public hostname from `status.canonicalEndpoint` in `cpln workload get RELEASE-nats --gvc GVC -o yaml` — never assemble it from parts, as its shape varies between GVCs.

## Upgrading from 4.0.0

4.1.0 moves NATS Server from 2.11.6 to 2.14.11, the current patch of a supported release line. NATS 2.11 no longer receives fixes, and 2.14.11 includes the fixes for the critical and high NATS security advisories published in November 2026 (authorization callouts, leafnode and MQTT permissions, OCSP checks, route handling). Upgrade with the same values file; the servers restart one at a time on their existing data. Before you upgrade:

- **With JetStream on, take a volume snapshot first** (`cpln volumeset snapshot create RELEASE-nats-vs --snapshot-name before-nats-2-14 --gvc GVC`). Going back to 4.0.0 afterwards is not supported; restore the snapshot instead.
- **JetStream API requests are strict from NATS 2.12 on.** A request carrying a field the server does not know is now refused with an error, where 2.11 only logged a warning. Current client libraries are unaffected; update very old ones before upgrading.
- **Insecure TLS cipher suites are off by default from 2.12 on.** This matters only if you added a `tls` block in `nats_extra_config`; set `allow_insecure_cipher_suites` there if a client still needs one.
- **Move to NATS 2.15 only from this version.** NATS recommends upgrading to 2.15 from 2.14.7 or later, so do not set `image` to a 2.15 tag on a 4.0.0 release.

## Upgrading to 4.0.0

4.0.0 refuses public access without authentication. A release with `allowCIDR` empty, or with authentication already on, upgrades with no change. A release with a non-empty `allowCIDR` and no authentication fails at render with a message naming `auth.credentialsSecretName`, and nothing is changed until you pick one of these:

- **Keep public access and turn authentication on.** Create the secret (see Prerequisites):

  ```bash
  cpln secret create-dictionary --name my-nats-credentials \
    --entry username=nats --entry password="$(openssl rand -hex 24)"
  ```

  Add it to your values file, next to your existing `allowCIDR` (an upgrade applies only the values you pass, so keep every setting in that file):

  ```yaml
  auth:
    credentialsSecretName: my-nats-credentials
  ```

  Then upgrade:

  ```bash
  cpln helm upgrade RELEASE_NAME oci://ghcr.io/controlplane-com/templates/nats --version 4.0.0 --gvc GVC -f values.yaml
  ```

  Every server restarts, and clients that send no credentials are disconnected: give every client (internal ones on 4222 included) the username and password in the same window. If the servers wait on the new secret, give it about 5 minutes, then run `cpln workload force-redeployment RELEASE-nats --gvc GVC`.
- **Close public access.** Set `allowCIDR: []` and reach the cluster from your machine with `cpln port-forward RELEASE-nats 4222:4222 --gvc GVC`.

Upgrading from 3.1.0 or earlier also turns on daily volume snapshots, and deleting the volume set takes a final snapshot. Set `volumeset.snapshots.schedule: ""` to keep scheduled ones off.

## Upgrading in place from 2.0.0

A plain `helm upgrade` from 2.x deletes the GVC the old release created, with everything in it, including your JetStream data. These steps keep the GVC, the servers and their streams:

```bash
cpln helm get values RELEASE_NAME > values-old.yaml
curl -fsSLO https://raw.githubusercontent.com/controlplane-com/templates/main/scripts/keep-gvc.py
python3 keep-gvc.py RELEASE_NAME            # shows what it will change
python3 keep-gvc.py RELEASE_NAME --apply
# write values-new.yaml from values-old.yaml (below)
cpln helm upgrade RELEASE_NAME oci://ghcr.io/controlplane-com/templates/nats --version 3.1.0 --gvc OLD_GVC_NAME -f values-new.yaml
```

The steps target 3.1.0, the version this path was verified against. From there, upgrade to this version as described in "Upgrading to 4.0.0".

- **`--gvc` is the GVC the old release created** (`gvc.name` in `values-old.yaml`, `nats-gvc` if you never set it), not the GVC you ran the original install against.
- **The upgrade output must include `Skipped deletion of /org/ORG_NAME/gvc/OLD_GVC_NAME`.** If it does not, stop: the GVC was not protected.

Write `values-new.yaml` from `values-old.yaml`. `cpln helm get values` returns only what you set, so also write in any 2.x default you relied on:

```yaml
locations:            # was gvc.locations: same names and replicas (2.x default shown)
  - name: aws-us-east-1
    replicas: 2
  - name: aws-us-west-2
    replicas: 2
  - name: aws-eu-central-1
    replicas: 2
allowCIDR: []         # the 2.x default was 0.0.0.0/0 with no authentication; 3.x defaults to [] (no public access).
                      # From 4.0.0 public access needs auth.credentialsSecretName: see "Upgrading to 4.0.0"
# delete: gvc, nats_defaults.cluster.listen, nats_defaults.gateway.listen,
#   nats_defaults.cluster.noAdvertise (the chart refuses them), volumeset.autoscaling (no longer used)
```

- **With JetStream on, 3.x refuses a total of exactly 2 servers.** A 2.x release with one location and `replicas: 2` must change it to `replicas: 3`, which adds one server.
- Remove any location with `replicas: 0`; the chart refuses it.
- Keep `image`, `resources`, `jetstream`, `volumeset.capacity`, `internalAccess` and `nats_extra_config` as they are.

The servers restart one at a time.

Afterwards the GVC belongs to you rather than to the release: `helm uninstall` leaves it in place, and you delete it with `cpln gvc delete OLD_GVC_NAME` when you no longer need it. Details: [scripts/README.md](https://github.com/controlplane-com/templates/blob/main/scripts/README.md).

## Migrating from 2.x

**Never run a plain `helm upgrade` from 2.x onto this version** — follow "Upgrading in place from 2.0.0" above, or migrate to a new release as described here. 2.x created its own GVC; 3.x and later do not. A plain upgrade drops `kind: gvc` from the manifest, and Helm deletes what a chart no longer declares — which destroys that GVC and **every workload, volume set and identity inside it**, including your JetStream data. Helm prints `upgraded successfully` while it deletes them.

The chart refuses to render if your values still carry the 2.x `gvc` key, so the usual path fails safely. To migrate to a new release instead:

1. Install this version as a **new release** against an existing GVC, with `locations` set to that GVC's locations.
2. Point publishers and subscribers at the new release, or mirror the streams across with `nats stream ...` if you are using JetStream.
3. `cpln helm uninstall` the old release once nothing depends on it.

Values that moved or were removed in 3.0.0 — the chart names each one at render time rather than ignoring it:

| 2.x | 3.0.0 |
|---|---|
| `gvc.name` | gone; the chart deploys into the GVC you install into |
| `gvc.locations` | `locations` (top level) |
| `nats_defaults.cluster.listen` / `gateway.listen` | gone; derived as `0.0.0.0:<port>` |
| `nats_defaults.cluster.noAdvertise` | gone; it was never wired to anything |
| `locations[].replicas: 0` | not allowed; remove the location instead |

## Important Notes

- **`allowCIDR` is empty by default, so there is no public access, and the chart refuses to open it without authentication.** Without it the endpoint would be an open message bus: an anonymous client can publish, subscribe and read the cluster name, every server name and their private IPs. Reach a closed deployment with `cpln port-forward`.
- **Create the credentials secret before turning authentication on.** If it is missing the deployment waits silently and `cpln logs` shows nothing; `cpln workload get-deployments RELEASE-nats --gvc GVC -o yaml` names the secret under `status.versions[].message`. A secret without a `username` or `password` key waits the same way, and the same message names the missing key; an empty value stops each server at boot with a `[nats] FATAL` line.
- **Turning authentication on for a running release** restarts every server and disconnects clients that send no credentials, so update your clients in the same window. If the servers then wait on the new secret, give it about 5 minutes, then run `cpln workload force-redeployment RELEASE-nats --gvc GVC`.
- **Rotating the password does not apply by itself.** After updating the secret, run `cpln workload force-redeployment RELEASE-nats --gvc GVC`; until then the old password keeps working. Clients need the new password once the servers restart. While the redeploy rolls (a few minutes), restarted and not-yet-restarted servers refuse each other's routes, so messages published on one side do not reach subscribers on the other until every server has restarted; rotate in a quiet window.
- **Every location in `locations` must already exist in the GVC.** The platform accepts a location a GVC does not have without any error — the servers there simply never start. Each server checks this against the live GVC at boot: with JetStream enabled a fresh server refuses to start, and an already-initialised one warns and keeps serving rather than taking a live cluster down. Look for `[nats]` lines in the workload log.
- **Locations in the GVC that are not in `locations` run nothing.** Their deployment reads `This workload location is deactivated because maxScale is set to 0`. That is intended, not a failure.
- **JetStream state lives on the volume set.** Uninstalling deletes it, after a final volume snapshot kept for `volumeset.snapshots.retentionDuration`. Streams default to `num_replicas: 1`, so a stream only survives a server loss if you set `num_replicas` to 3 or more when you create it — that is per-stream, in your application, not a setting in this template.
- **`nats_extra_config` is injected verbatim and stored in the Helm release.** A syntax error there is a container that will not start, not a render failure; never put credentials in it.
- **Cover your whole egress range in `allowCIDR`, not a single `/32`.** Corporate proxies and NAT pools move clients between addresses, and a client outside the list gets 403 from a healthy workload. List the full range your clients leave from.
- **A firewall change takes up to ~10 minutes to propagate.** After changing `allowCIDR` or `internalAccess`, keep re-testing rather than concluding the knob is broken.

## Links

- [NATS documentation](https://docs.nats.io/)
- [JetStream](https://docs.nats.io/nats-concepts/jetstream)
- [Clustering](https://docs.nats.io/running-a-nats-service/configuration/clustering)
- [Super clusters and gateways](https://docs.nats.io/running-a-nats-service/configuration/gateways)
- [Configuration reference](https://docs.nats.io/running-a-nats-service/configuration)
