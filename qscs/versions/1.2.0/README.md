# QSCS

QSCS (QSCSCore, by Spook Systems) is a self-hosted CDN: an HTTP edge cache that sits in front of your application, serves its responses from nodes in the locations you choose, and replicates the cache between them. This template runs one or more QSCS nodes in an existing GVC and joins them into one cluster automatically.

**License:** QSCS is proprietary software. It is free for development and testing with no limit on nodes or origins; **production use requires an Enterprise license from Spook Systems** ([pricing](https://spooksystems.io/pricing/)).

## Architecture

- **`{release}-qscs`** — stateful workload, one replica per node. Port 8080 serves visitors through the workload's public endpoint; ports 4443 (replication) and 4444 (joining) accept traffic from this workload's own replicas only.
- **`{release}-qscs-data`** — volume set, one volume per node, holding the node's identity and its saved cache.
- **Cluster** — the first replica in `initialLocation` creates the cluster and becomes the master; every other node joins it as a thin node. Thin nodes serve from their local cache and fetch misses through the master. With local enrollment (the default) the first node enrolls the others itself, with no account and no enrollment call to Spook Systems.
- **InstantAuth** (optional) — every node shows a sign-in page and serves nothing from the origin until the visitor signs in. The first node holds the reader directory.
- **Prometheus metrics** (optional) — collected by the platform from every node.

## Prerequisites

- An application reachable over HTTP or HTTPS at a public address (the origin). A workload's internal `*.cpln.local` name does not work as an origin; use its public endpoint.
- A GVC whose locations have `linux/amd64` capacity (the image is amd64 only).

## Configuration

### Origin

```yaml
origin: https://origin.example.com # REQUIRED: http(s) URL or host[:port] (bare = HTTP); no path, query or credentials
frontend: "" # public hostname visitors use; empty = this workload's generated endpoint
upstream: "" # Host header sent to the origin; empty = the origin's own host
requestTimeoutSeconds: 60 # longest a single response may take end to end, 1-600
```

A custom `frontend` hostname also needs a Control Plane [domain](https://docs.controlplane.com/reference/domain) routed to this workload.

### Nodes

```yaml
initialLocation: aws-eu-central-1 # REQUIRED: a location of YOUR GVC; its first replica creates the cluster
additionalNodes: [] # one GVC location per extra node; repeat a location for several nodes there
```

Only the listed locations run nodes; other locations of the GVC run none. Two nodes in two locations:

```yaml
initialLocation: aws-us-east-1
additionalNodes: [aws-us-west-2]
```

### More sites and routing

```yaml
additionalOrigins: [] # more sites on the same cluster: frontend (hostname), origin, optional upstream
originRoutes: [] # per site: origin (its hostname), primary and optional fallback node as location/number
```

One cluster can serve several applications, each on its own hostname, and a route gives a site its own primary node and an optional standby:

```yaml
frontend: www.example.com
origin: https://www-origin.example.com
initialLocation: aws-eu-central-1
additionalNodes: [aws-us-east-1, aws-us-east-1]
additionalOrigins:
  - frontend: api.example.com
    origin: https://api-origin.example.com
originRoutes:
  - origin: api.example.com
    primary: aws-us-east-1/0
    fallback: aws-us-east-1/1
    healthcheck_uri: /ready # optional; expects 200, or set expected_status
```

- **Decide both lists before you install.** The cluster reads them once, when it first starts; a later `helm upgrade` that changes them has no effect. With additional sites the same holds for `origin`, `frontend` and `upstream`.
- Both need `localEnrollment: true` and `instantAuth: false`. With additional sites, `frontend` must be set, and every hostname needs a [domain](https://docs.controlplane.com/reference/domain) that routes to this workload.
- A node is `location/number`, counting from 0 within a location in the order the nodes are listed (the first node is `initialLocation/0`). The primary fetches the site from its origin; when it fails its health check the standby takes over and keeps the site. A standby needs at least three nodes in the cluster.
- A site without a route is served by every node through the first node, as in a single-site cluster. A request for a hostname that is not configured gets a plain `ok` page.
- `fallback_backend` (with optional `fallback_host`) gives the standby a different origin. That handover is not automatic: the site answers 503 until you confirm on the standby node that the first origin is isolated. Read the operation from `qscs status`, then run `printf '{"origin":"api.example.com","operation_id":"OPERATION","isolated":true}\n' | qscs enrollment origin.fence`.

### Image and resources

```yaml
image: docker.io/spooksystems/qscs:4.3.69@sha256:16d8a56d69429d78a6f69e44c5fb874f4e5900fbedc34ced1e16a4f44c424b6f # pinned by tag and digest
resources:
  cpu: 500m # per node
  memory: 512Mi # per node; size for response sizes and cached state
```

Local enrollment and InstantAuth need this exact digest; a registry mirror of the same digest also works.

### Enrollment and telemetry

```yaml
localEnrollment: true # set at install only; false = enroll with spooksystems.org
telemetryEnabled: false # true = send telemetry and node inventory to Spook Systems
```

- **Local enrollment** (`true`, the default for a new install): the first node enrolls and admits the other nodes. Keep it running and keep its volume.
- **Hosted enrollment** (`false`): nodes enroll with `spooksystems.org` at install and when a node is added. Choose it at install if you want to manage the deployment from the Spook Systems control panel after [claiming](#claiming-the-deployment) it.
- **Telemetry is off by default.** When you turn it on, nodes report to Spook Systems; **on a locally enrolled cluster the reports include visitor IP addresses and request paths**, and the inventory includes node and origin addresses.

### Sign-in (InstantAuth)

```yaml
instantAuth: false # set at install only; true = visitors must sign in before any page is served
```

With `instantAuth: true` every request gets a sign-in page until the visitor signs in. A new install has no readers, so add the first one on the first node. The password is read from standard input and must be at least 12 characters:

```bash
cpln workload exec {release}-qscs --gvc {gvc} --location {initialLocation} --replica {release}-qscs-0 --container qscs -- \
  sh -c 'printf "%s\n" "change-me-reader-password" | qscs instant-auth user add {frontend-host} alice'
```

`{frontend-host}` is the hostname of the public URL (the entry under `Origins` in `qscs status`). List readers with `qscs instant-auth user list {frontend-host}`. Signed-in readers change their password or sign out at `/.qscs/instant-auth/`. Restrict direct access to the origin so visitors cannot go around the sign-in. Two-factor sign-in and path-level rules: [InstantAuth setup](https://spooksystems.io/documentation/instantauth/).

### Behavior

```yaml
browserNavigation: true # false = serve HTML untouched (no QSCS scripts added to pages)
corsAllowedOrigins: [] # origins QSCS answers CORS for; empty = QSCS adds no CORS headers
```

With `browserNavigation: true`, QSCS adds two script tags to every HTML page (`/.qscs/helpers/client.js` and `/.qscs/browser/loader.js`) so repeat page loads transfer only what changed. Set it to `false` when your pages use a strict Content-Security-Policy.

### Metrics

```yaml
metrics:
  enabled: false # true = expose Prometheus metrics to the platform collector on port 9464
```

When enabled, query the workload's **Metrics** page or the org's Grafana, for example `qscs_node_info{workload="{release}-qscs"}`.

### Access

```yaml
publicCIDRs: ["0.0.0.0/0"] # client networks allowed to reach the public endpoint
```

### Storage

```yaml
volumeset:
  capacity: 10 # GiB PER NODE; two nodes allocate 20 GiB
  fileSystemType: xfs # xfs or ext4; cannot change after install
  snapshots:
    createFinalSnapshot: true # snapshot each volume when it is deleted
    retentionDuration: 7d
```

## Connecting

| What | Where |
|---|---|
| Public URL | `status.canonicalEndpoint` of the workload: `cpln workload get {release}-qscs --gvc {gvc} -o yaml` |
| Node status (role, peers, account handle) | `cpln workload exec {release}-qscs --gvc {gvc} --location {location} --replica {release}-qscs-0 --container qscs -- qscs status` |
| Other workloads in the GVC | Not reachable internally; use the public URL |

Responses carry an `x-qscs-cache` header (`HIT`, `PEER`, `PERSISTED`) when they were served from the cache.

## Claiming the deployment

A new install is not linked to any account. To manage a deployment installed with hosted enrollment (`localEnrollment: false`) from the Spook Systems control panel, create an account there, choose **Claim existing deployment**, enter the account handle that `qscs status` prints on the master, and run the approval command the panel shows on that same node. Linking a locally enrolled cluster to an account later is described in the [QSCS documentation](https://spooksystems.io/documentation/).

## Important Notes

- **Production use needs an Enterprise license** from Spook Systems; the free tier is licensed for development and testing.
- **Uninstalling deletes the volumes and the node identities.** A reinstall enrolls as a new, separate deployment.
- **`initialLocation` must be a location of your GVC.** With any other location the install succeeds but no node starts; the deployment shows "This workload location is deactivated because maxScale is set to 0".
- When the origin is down, nodes keep serving a saved response until its cache lifetime ends; requests for anything not saved return 503.
- **Never change `initialLocation` or the release name** of a running cluster, and never copy a volume to another node: each volume holds one node's identity.
- **`localEnrollment` and `instantAuth` are chosen at install.** A running cluster keeps the enrollment it started with.
- **Readers are managed on the first node only**; the other nodes refuse `qscs instant-auth user add`.
- **Upgrading from 1.0.x**: the cluster keeps hosted enrollment and its node identities, and nodes restart one at a time. Telemetry was on by default in 1.0.x and is off by default now: keep `telemetryEnabled: true` in your values if the Spook Systems control panel should keep showing live node health.
- **Add nodes with an upgrade**: add entries to `additionalNodes` and upgrade the same release with your complete values. The location must already be in the GVC. The first node admits the new one, so it must be running; with hosted enrollment it must also reach `spooksystems.org`.
- **Slow origins:** a node waits only a few seconds for the origin to start answering, then returns 503 if it has no saved copy. A response that has started may take up to `requestTimeoutSeconds` (default 60) to finish.
- Every cache miss on a thin node goes through the master, so the master's location needs access to the origin.
- Changes to `publicCIDRs` can take several minutes to apply.

## Links

- [QSCS documentation](https://spooksystems.io/documentation/)
- [QSCS Docker Hub](https://hub.docker.com/r/spooksystems/qscs)
- [Configuring origins](https://spooksystems.io/documentation/configuring-origins/)
- [Prometheus metrics and health](https://spooksystems.io/documentation/observability/)
- [Set up InstantAuth](https://spooksystems.io/documentation/instantauth/)
- [Pricing and licensing](https://spooksystems.io/pricing/)
