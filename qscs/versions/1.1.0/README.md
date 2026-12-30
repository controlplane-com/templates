# QSCS

QSCS by Spook Systems is a self-hosted CDN that replicates cached application responses across the Control Plane locations you choose. The template creates one stateful workload and a separate volume for each node. Nodes join automatically.

You can deploy without a Spook Systems account. **Local enrollment requires no connection to Spook Systems.** Telemetry is on by default and can be disabled.

QSCS is proprietary and free for development and testing. **Production use requires an [Enterprise license](https://spooksystems.io/pricing/).**

## Deploy

1. Select the QSCS template and an existing Global Virtual Cloud (GVC) with `linux/amd64` capacity.
2. Enter your **Origin address**. Use an HTTP or HTTPS URL without a path, query or credentials, or a bare `host:port` for HTTP.
3. Choose an **Initial location** that can reach the origin. Its first node creates the cluster and handles cache misses. Add one location per extra node. Repeat a location to run several nodes there.
4. Choose enrollment, telemetry and InstantAuth settings below, then deploy.

For example, these values deploy two nodes in two locations. Use locations in your GVC. Omit `additionalNodes` to run a single node.

```yaml
origin: https://origin.example.com
initialLocation: aws-eu-central-1
additionalNodes: [aws-us-east-1]
```

## Configuration

### Enrollment and telemetry

- **Hosted enrollment** (default) uses `spooksystems.org` at installation and when adding nodes. You can [claim the deployment](https://spooksystems.io/documentation/subscription/#claim-deployment) later to manage it in the Spook Systems control panel.
- **Local enrollment** (`localEnrollment: true`) lets the first node enroll and renew the others offline. Keep that node and its volume available. Local clusters cannot be claimed.
- **Send telemetry** (`telemetryEnabled: true`) enables operational reports for hosted clusters. In local mode, the first node attempts to send deployment inventory, including node and upstream addresses, in the background. Reporting never blocks startup or serving.

To run without contacting Spook Systems, use both settings together.

```yaml
localEnrollment: true
telemetryEnabled: false
```

### InstantAuth

Select **Require InstantAuth sign-in** (`instantAuth: true`) at installation to protect the whole site. Restrict direct access to the origin so visitors cannot bypass sign-in.

After deployment, manage the edge directory with the `qscs` CLI on the first node, or enable the signed management API and use `qscsCfgr` or your own client. For control panel access, claim a hosted deployment before adding users. See the [InstantAuth guide](https://spooksystems.io/documentation/instantauth/).

### Other options

| Setting | Default | Purpose |
|---|---|---|
| `frontend` | Generated endpoint | Use a custom [Control Plane domain](https://docs.controlplane.com/reference/domain) routed to the workload. |
| `upstream` | Origin hostname | Override the HTTP Host header sent to the origin. |
| `requestTimeoutSeconds` | `60` | Set the request timeout from 1 to 600 seconds. |
| `browserNavigation` | `true` | Set to `false` to skip script injection and navigation deltas on application pages. |
| `corsAllowedOrigins` | `[]` | List origins QSCS should answer CORS requests for. |
| `metrics.enabled` | `false` | Enable per-node [Prometheus metrics](https://spooksystems.io/documentation/observability/) on port 9464, independently of telemetry. |
| `publicCIDRs` | `["0.0.0.0/0"]` | Restrict public access to selected client networks. |
| `resources.cpu`, `resources.memory` | `500m`, `512Mi` | Size each node. |
| `volumeset.capacity`, `volumeset.fileSystemType` | `10` GiB, `xfs` | Set storage per node. Choose `xfs` or `ext4` at installation. |
| `volumeset.snapshots` | Final snapshot, 7 days | Set `createFinalSnapshot` and `retentionDuration`. |

## Connecting

Open the public endpoint of `{release}-qscs` under **Workloads**. On large installs, wait for every node to join before sending traffic. Check membership with `qscs status` and confirm `/serving` on port 8081 returns `serving` inside each replica.

## Important notes

- Keep the pinned QSCS 4.3.64 image for local enrollment and InstantAuth. Both are install-time options and default to off.
- To add nodes, append locations to `additionalNodes` and upgrade the same release. Keep `initialLocation` and the original volumes. With InstantAuth, add one node at a time.
- Before [upgrading](https://spooksystems.io/documentation/upgrades/) from 1.0.x, back up the volumes and check the [legacy authenticator migration](https://spooksystems.io/documentation/two-factor-authentication/#legacy-issuer).
- **Uninstalling deletes the volumes and node identities.** Reinstalling creates a new cluster.

## Links

- [QSCS documentation](https://spooksystems.io/documentation/)
- [QSCS Docker Hub](https://hub.docker.com/r/spooksystems/qscs)
- [Configuring origins](https://spooksystems.io/documentation/configuring-origins/)
