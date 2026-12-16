# QSCS

QSCS (QSCSCore, by Spook Systems) is a self-hosted CDN: an HTTP edge cache that sits in front of your application, serves its responses from nodes in the locations you choose, and replicates the cache between them. This template runs one or more QSCS nodes in an existing GVC and joins them into one cluster automatically.

**License:** QSCS is proprietary software. It is free for development and testing with no limit on nodes or origins; **production use requires an Enterprise license from Spook Systems** ([pricing](https://spooksystems.io/pricing/)).

## Architecture

- **`{release}-qscs`** — stateful workload, one replica per node. Port 8080 serves visitors through the workload's public endpoint; ports 4443 (replication) and 4444 (joining) accept traffic from this workload's own replicas only.
- **`{release}-qscs-data`** — volume set, one volume per node, holding the node's identity and its saved cache.
- **Cluster** — the first replica in `initialLocation` enrolls with Spook Systems and becomes the master; every other node joins it as a thin node. Thin nodes serve from their local cache and fetch misses through the master.
- **Prometheus metrics** (optional) — collected by the platform from every node.

## Prerequisites

- An application reachable over HTTP or HTTPS from the nodes (the origin).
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

### Image and resources

```yaml
image: docker.io/spooksystems/qscs:4.3.47@sha256:78563485cfaecfd8d452d2a3877cabe903c5f1577607a18d5bb4c9ac70124d2f # pinned by tag and digest
resources:
  cpu: 500m # per node
  memory: 512Mi # per node; size for response sizes and cached state
```

### Behavior

```yaml
browserNavigation: true # false = serve HTML untouched (no QSCS scripts added to pages)
corsAllowedOrigins: [] # origins QSCS answers CORS for; empty = QSCS adds no CORS headers
telemetryEnabled: true # false = send no operational telemetry to Spook Systems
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

A new install is anonymous. To manage it from the Spook Systems control panel, create an account there, choose **Claim existing deployment**, enter the account handle that `qscs status` prints on the master, and run the approval command the panel shows on that same node. See the [QSCS documentation](https://spooksystems.io/documentation/).

## Important Notes

- **Production use needs an Enterprise license** from Spook Systems; the free tier is licensed for development and testing.
- **Uninstalling deletes the volumes and the node identities.** A reinstall enrolls as a new, separate deployment.
- **`initialLocation` must be a location of your GVC.** With any other location the install succeeds but no node starts; the deployment shows "This workload location is deactivated because maxScale is set to 0".
- When the origin is down, nodes keep serving a saved response until its cache lifetime ends; requests for anything not saved return 503.
- **Never change `initialLocation` or the release name** of a running cluster, and never copy a volume to another node: each volume holds one node's identity.
- **Nodes enroll with `spooksystems.org`** when the release is installed and when a node is added. Running and restarted nodes keep serving if it is unreachable.
- **Telemetry is on by default**: nodes send operational reports to Spook Systems. Set `telemetryEnabled: false` to stop them. Nodes keep serving, but the Spook Systems control panel can no longer show their live health.
- **Add nodes with an upgrade**: add entries to `additionalNodes` and upgrade the same release with your complete values. The location must already be in the GVC. This works the same after the deployment is claimed: the first node authorizes the new one, so it must be running and able to reach `spooksystems.org`.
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
