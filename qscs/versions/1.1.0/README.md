# QSCS

QSCS by Spook Systems is a self-hosted State Delivery Network. **One cluster can serve multiple applications and origins through any node.** Nodes replicate eligible responses across your Control Plane locations and forward cache misses to the primary for each origin.

The template starts with one or more origins and creates one stateful workload with a separate volume for each node. Nodes join automatically.

**New deployments use local enrollment by default.** You can start and serve traffic without an account or a connection to Spook Systems. Telemetry is on by default. Review [what it sends](#enrollment-and-telemetry) before deploying.

QSCS is proprietary and free for development and testing. **Production use requires an [Enterprise license](https://spooksystems.io/pricing/).**

## Deploy

1. Select the QSCS template and an existing Global Virtual Cloud (GVC) with `linux/amd64` capacity.
2. Enter your **Origin address**. Use an HTTP or HTTPS URL without a path, query or credentials, or a bare `host:port` for HTTP.
3. Choose an **Initial location** that can reach the origin. Its first node creates the cluster and serves as the default primary. Add one location per extra node. Repeat a location to run several nodes there.
4. Choose enrollment, telemetry and sign-in settings, then deploy.

For example, these values deploy two nodes in two locations. Use locations in your GVC. Omit `additionalNodes` to run a single node.

```yaml
origin: https://origin.example.com
initialLocation: aws-eu-central-1
additionalNodes: [aws-us-east-1]
browserNavigation: true
```

## Configuration

### Browser navigation

With **Browser navigation deltas** enabled (`browserNavigation: true`, the default), QSCS adds two scripts to eligible HTML pages so it can send only what changed on repeat visits. Set `browserNavigation: false` for an API or a site whose Content Security Policy blocks these scripts. This disables both scripts and navigation deltas. InstantAuth still uses its own sign-in scripts.

The top-level setting controls the main frontend. Setting it to `false` sets `QSCS_DISABLE_BROWSER_NAVIGATION=1`. Each entry in `additionalOrigins` has its own `browserNavigation` setting.

### Enrollment and telemetry

- **Local enrollment** (`localEnrollment: true`) lets the first node enroll and renew the others. Keep it running and preserve its volume. You can link the cluster later for SpookVis, admission controls and pausing or resuming ordinary origins. The first link includes up to 30 days of retained telemetry. The issuer shares configuration even when reporting is off.
- **Hosted enrollment** (`localEnrollment: false`) uses `spooksystems.org` at installation and when adding nodes. Choose this at installation for full control panel management, managed DNS and automatic HTTPS after you [claim the deployment](https://spooksystems.io/documentation/subscription/#claim-deployment).
- **Send telemetry** (`telemetryEnabled: true`) enables background reporting to Spook Systems. **Locally enrolled nodes send visitor IP addresses and request paths even before linking.** Inventory includes node and upstream addresses. Turning this off stops telemetry and inventory on all replicas.

To avoid any Spook Systems connection, use both settings and leave the deployment unlinked.

```yaml
localEnrollment: true
telemetryEnabled: false
```

### Sign-in and management

Select **Require InstantAuth sign-in** (`instantAuth: true`) at installation to protect the whole site. Restrict direct access to the origin so visitors cannot bypass sign-in.

After deployment, add readers on the first node with the `qscs` CLI. For control panel management, claim a hosted deployment first. For [`qscsCfgr` or API access](https://spooksystems.io/documentation/instantauth-api/), set `enableMgmtApi: true` and grant a publisher key. Keep private keys and passwords out of chart values. See [InstantAuth setup](https://spooksystems.io/documentation/instantauth/).

To use application accounts instead, enable [Identity Gate](https://spooksystems.io/documentation/gated-identity/) with `identityGate: true` and set `identityAuthUrl` to your HTTPS verifier. For [federated access](https://spooksystems.io/documentation/federation/), configure `federatedIdentityAudiences` on the issuer and `trustedAuthOrigins` on the receiving API.

### Other options

| Setting | Default | Purpose |
|---|---|---|
| `frontend` | Generated endpoint | Use a custom [Control Plane domain](https://docs.controlplane.com/reference/domain) routed to the workload. |
| `upstream` | Origin hostname | Override the HTTP Host header sent to the origin. |
| `allowPrivateBackend` | `""` | Keep the existing policy. New installs block private addresses. Use `"true"` for a trusted private backend or `"false"` to revoke access. |
| `requestTimeoutSeconds` | `60` | Set the request timeout from 1 to 600 seconds. |
| `corsAllowedOrigins` | `[]` | List origins QSCS should answer CORS requests for. |
| `deltaRegistry`, `variantLimit` | `auto`, `16` | Respect upstream caching and keep 1–128 variants per URL. Use `force` only for responses safe to share publicly. |
| `headlessCookies` | `"off"` | Use `anonymous` to serve a matching public copy to visitors with cookies during outages. |
| `cookieDomainMapping`, `redirectMapping` | `false` | Map backend cookies or redirects to the frontend. Both require a matching `QSCS-Frontend` response header. |
| `trustedProxyHeaders` | `"off"` | Use `http` or `https` to forward the public host, scheme and port to a backend that trusts only QSCS. |
| `managementHost`, `customerDirectoryZone` | Empty | Override the management hostname or set the DNS zone for publisher-managed directories. |
| `metrics.enabled` | `false` | Enable per-node [Prometheus metrics](https://spooksystems.io/documentation/observability/) on port 9464, independently of telemetry. |
| `publicCIDRs` | `["0.0.0.0/0"]` | Restrict public access to selected client networks. |
| `resources.cpu`, `resources.memory` | `500m`, `512Mi` | Size each node. |
| `volumeset.capacity`, `volumeset.fileSystemType` | `10` GiB, `xfs` | Set storage per node. Choose `xfs` or `ext4` at installation. |
| `volumeset.snapshots` | Final snapshot, 7 days | Set `createFinalSnapshot` and `retentionDuration`. |

#### Per-origin primary and fallback

For a fresh local deployment, use YAML to set `additionalOrigins`, `fallbackReplica` and `originRoutes` before first boot. Route each frontend hostname to the workload and keep the startup configuration unchanged on upgrades. These settings are for sites without Identity Gate, InstantAuth or a directory zone.

This example nominates Frankfurt for the website and US Central for the API, with US East as the standby for both.

```yaml
frontend: app.example.com
origin: https://web-origin.example.com
browserNavigation: true
additionalOrigins:
  - frontend: api.example.com
    origin: https://api-origin.example.com
    browserNavigation: false
initialLocation: aws-eu-central-1
additionalNodes: [azure-centralus, aws-us-east-1]
fallbackReplica: aws-us-east-1/0
originRoutes:
  - origin: api.example.com
    primary: azure-centralus/0
    fallback: aws-us-east-1/0
    healthcheck_uri: /ready
    expected_status: 204
```

- Use `location/ordinal`, starting at `0` in each location. The chart expands these into the replica names for `QSCS_FALLBACK_REPLICA` and `QSCS_ORIGIN_ROUTES`.
- `fallbackReplica` supplies the default standby. An explicit route overrides it for one **frontend hostname**. Omit `fallback` in that route to pin the origin to its primary.
- **Automatic failover requires at least three nodes.** Both candidates must reach the backend. Here, the API must return `204` to `GET /ready`. For a separate `fallback_backend`, [isolate the previous writer](https://spooksystems.io/documentation/master-election/#independent-backends) before switching.

A standby can take over while a primary is starting and remain active when it returns. Check `qscs enrollment status` for the active route.

For [manual local assignments](https://spooksystems.io/documentation/master-election/#local-routing), use `qscs enrollment origin.assign` on the issuer. For a claimed hosted deployment, open **Infrastructure → Manage**, select the origin and choose [Primary & fallback](https://spooksystems.io/documentation/master-election/#origin-routing).

## Connecting

Open your configured frontend or the public endpoint of `{release}-qscs` under **Workloads**. On large installs, wait for every node to join before sending traffic. Check membership with `qscs status` and confirm `/serving` on port 8081 returns `serving` inside each replica.

## Important notes

- Keep the pinned QSCS 4.3.69 image for local enrollment and advanced options. Choose the sign-in method at installation. InstantAuth defaults to off.
- To add nodes, append locations to `additionalNodes` and upgrade the same release. Keep `initialLocation` and the original volumes. Reopen local admission if you closed it. With InstantAuth, add one node at a time.
- Before [upgrading](https://spooksystems.io/documentation/upgrades/) from 1.0.x, back up the volumes and check the [legacy authenticator migration](https://spooksystems.io/documentation/two-factor-authentication/#legacy-issuer). The wizard keeps hosted enrollment. For CLI upgrades, include `localEnrollment: false` in your values file. Changing the setting cannot convert an existing cluster.
- **Uninstalling deletes the volumes and node identities.** Reinstalling creates a new cluster.

## Links

- [QSCS documentation](https://spooksystems.io/documentation/)
- [QSCS Docker Hub](https://hub.docker.com/r/spooksystems/qscs)
- [Configuring origins](https://spooksystems.io/documentation/configuring-origins/)
