# QSCS

QSCS (QSCSCore, by Spook Systems) is a self-hosted CDN: an HTTP edge cache that sits in front of your application, serves its responses from nodes in the locations you choose, and replicates the cache between them. This template runs one or more QSCS nodes in an existing GVC and joins them into one cluster automatically.

**Local enrollment requires no connection to Spook Systems.** Select **Enroll nodes locally** (`localEnrollment: true`) at install time. The first node enrolls the others, even when Spook Systems is unreachable. Keep the default hosted enrollment if you want to claim the cluster later.

**Telemetry is on by default in both modes.** Locally enrolled clusters try to send deployment details in the background, including node and upstream addresses. To prevent contact with Spook Systems, turn off **Send telemetry** and use local enrollment.

```yaml
localEnrollment: true
telemetryEnabled: false
```

QSCS is proprietary software. It is free for development and testing with no license limit on nodes or origins. **Production use requires an Enterprise license from Spook Systems** ([pricing](https://spooksystems.io/pricing/)).

## Architecture

- **`{release}-qscs`** — stateful workload, one replica per node. Port 8080 serves visitors through the workload's public endpoint; ports 4443 (replication) and 4444 (joining) accept traffic from this workload's own replicas only.
- **`{release}-qscs-data`** — volume set, one volume per node, holding the node's identity and its saved cache.
- **Cluster** — the first replica in `initialLocation` creates the cluster and becomes the master. Every other node joins it as a thin node. Thin nodes serve from their local cache and fetch misses through the master.
- **Prometheus metrics** (optional) — collected by the platform from every node.

## Prerequisites

- A public HTTP or HTTPS upstream (the origin) reachable from the master. If you use InstantAuth, restrict direct access to the origin so visitors cannot bypass sign-in.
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

### Enrollment

Choose once, before the first start on fresh volumes. Keep this setting and the original volumes on upgrades.

| Setting | Joining and management |
|---|---|
| `localEnrollment: false` (default) | The first node uses `spooksystems.org` to enroll and admit new nodes. You can claim the deployment later. |
| `localEnrollment: true` | The first node issues and renews membership credentials locally. Local clusters cannot be claimed and do not use hosted archiving. |

Keep the first node available and back up its volume securely. In [local enrollment](https://spooksystems.io/documentation/configuration/#local-enrollment), membership credentials last up to 24 hours and need the original issuer to renew.

### Image and resources

```yaml
image: docker.io/spooksystems/qscs:4.3.64@sha256:8488c5508e6d3b26208fe6afd09922ff7f89ec38d07c63396aeffaa5cab15053 # pinned by tag and digest
resources:
  cpu: 500m # per node
  memory: 512Mi # per node; size for response sizes and cached state
```

Keep the pinned image digest when using local enrollment or InstantAuth. Older images may ignore these settings.

### Behavior

```yaml
instantAuth: false # enable at installation to require sign-in for the whole site
browserNavigation: true # false = serve HTML untouched (no QSCS scripts added to pages)
corsAllowedOrigins: [] # origins QSCS answers CORS for; empty = QSCS adds no CORS headers
telemetryEnabled: true # false stops the reports described below
```

With `browserNavigation: true`, QSCS adds two script tags to every HTML page (`/.qscs/helpers/client.js` and `/.qscs/browser/loader.js`) so repeat page loads transfer only what changed. Set it to `false` to skip injection on application pages. InstantAuth uses its own sign-in scripts and service worker.

### Telemetry

- **Local enrollment.** The first node sends a signed deployment inventory to `spooksystems.org` when reachable. It includes cluster and node identifiers, node addresses and versions, origin hostnames, upstream addresses and selected settings. The issuer reports changes and refreshes the inventory about every six hours. It retries in the background without blocking startup or serving. No visitor traffic, reader credentials or per-node health reports are included.
- **Hosted enrollment.** Nodes send operational reports to `monitoring.spooksystems.org`. Turning telemetry off stops live health and traffic reports in the Spook Systems control panel. Hosted enrollment, management and archiving still use Spook Systems services.

The optional Control Plane Prometheus collector works independently of this setting.

### InstantAuth

To put a sign-in page in front of the entire site, select **Require InstantAuth sign-in** at install time. You do not need to modify the application or put passwords in Helm values. Sign-in uses the QSCS reader directory. Protect the node volumes like credentials.

Once all nodes are serving, create the first reader on the initial node. If you plan to claim a hosted deployment, [claim it](#claiming-the-deployment) before creating readers because claiming changes the directory ownership. Open a shell on replica zero in `initialLocation`, substituting your release, GVC and location.

```sh
cpln workload exec {release}-qscs --gvc {gvc} --location {location} --replica {release}-qscs-0 --container qscs --stdin --tty -- sh
```

Inside the shell, use the hostname printed under **Origins** by `qscs status`, without `https://` or a trailing slash. Choose a temporary password of at least 12 characters.

```sh
qscs status
host=app.example.com
IFS= read -rs -p 'Temporary password: ' pw && printf '%s\n' "$pw" | qscs instant-auth user add "$host" alice --must-change-password
unset pw
qscs instant-auth user list "$host"
```

Open the public URL in a private browser window and sign in as `alice`. The first sign-in prompts for a new password. Use `/.qscs/instant-auth/` to change it or sign out. See [InstantAuth](https://spooksystems.io/documentation/instantauth/) for directory and publisher access.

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

On larger installs, replicas can report ready while still joining. Wait for the expected peer count in `qscs status` and check that `wget -qO- http://127.0.0.1:8081/serving` returns `serving` on each replica before sending traffic. A protected site returns HTTP 401 with the sign-in page until you sign in.

Responses carry an `x-qscs-cache` header (`HIT`, `PEER`, `PERSISTED`) when they were served from the cache.

## Claiming the deployment

A new hosted install starts unclaimed. To manage it from the Spook Systems control panel, create an account there, choose **Claim existing deployment**, enter the account handle that `qscs status` prints on the master, and run the approval command the panel shows on that same node. See the [QSCS documentation](https://spooksystems.io/documentation/).

## Upgrading from 1.0.x

Keep the release name, `initialLocation`, original volumes and hosted enrollment. Leave `localEnrollment` and `instantAuth` off. Both are install-time options. Check that the new chart's pinned image replaces any old image override.

Back up each stopped node's volume first. If the old issuer has `authenticator.sqlite3`, follow the [legacy issuer export steps](https://spooksystems.io/documentation/two-factor-authentication/#legacy-issuer) **before** replacing the image, even if no reader enrolled. Restore the matching volumes and image together if you need to roll back.

Wait for the upgrade to finish on every replica before adding nodes. Verify the cluster with `qscs status` and test a request at the public URL.

## Important Notes

- **Uninstalling deletes the volumes and the node identities.** A reinstall enrolls as a new, separate deployment.
- **`initialLocation` must be a location of your GVC.** With any other location the install succeeds but no node starts; the deployment shows "This workload location is deactivated because maxScale is set to 0".
- When the origin is down, nodes keep serving a saved response until its cache lifetime ends; requests for anything not saved return 503.
- **Never change `initialLocation` or the release name** of a running cluster, and never copy a volume to another node: each volume holds one node's identity.
- **Add a node** by appending its GVC location to `additionalNodes` and upgrading the same release with your complete values. The first node must be running. Claimed deployments follow the same process, with no extra invitation. A cluster supports up to 200 nodes. When expanding an existing InstantAuth directory, add one node at a time and verify a fresh sign-in after each join.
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
