# QSCS — Maintainer Briefing

## What it is
- QSCS by Spook Systems is a self-hosted State Delivery Network. Nodes in one cluster replicate cached application responses across locations. Chart 1.1.0 pins the amd64 image `docker.io/spooksystems/qscs` by tag (4.3.69) and digest.
- **Contributed by the vendor** (templates PR #773); they maintain the image and bump the pin after testing new releases (1.0.1 = image bump from #855, no chart setting changed).
- **License: proprietary, closed source.** Free for development and testing with no per-node or per-origin license limit; **production use requires an Enterprise license** (from £300/month at the time of writing). Listed as a one-off partner exception to the license rule (maintainer ruling 2026-12-09); the README, catalog entry and docs state the requirement.
- Replaces: a hosted CDN (Cloudflare, CloudFront, Fastly) or a self-run Varnish tier.

## Common use cases
- Cache a web application's responses on nodes close to visitors in several regions.
- Keep serving saved pages while the origin is down.
- Cut origin bandwidth and load by answering repeat requests from the cache.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{rel}-qscs` (stateful, one replica per node) | `qscs` container: HTTP :8080 (public endpoint), replication :4443 and join :4444 (this workload's own replicas only), health :8081 (probe only), optional metrics :9464 |
| `{rel}-qscs-data` volumeset (xfs, 10 GiB per node) | node identity (UUID, keys) and saved cache at `/var/lib/qscs`; `filesystemGroupId: 10001` |

- No identity, policy or secret: the image's `auto-cpln` mode needs none. Replica 0 in `initialLocation` becomes the master. Other replicas prove themselves to it with a nonce callback and join as thin nodes.
- Any replica can serve each configured frontend. Uncached requests use the active primary for that origin, which defaults to the cluster master. A standby that wins an election can remain active after the preferred node returns.
- Placement: `defaultOptions` min/max 0, one `localOptions` entry per listed location with its node count.
- **Local enrollment (default on new installs)** runs without a connection to Spook Systems. Replica 0 issues and renews membership. Preserve that replica and its volume. Linking later enables SpookVis, admission controls and pausing or resuming ordinary origins. The issuer shares configuration when linked even if telemetry is off.
- **Hosted enrollment** (`localEnrollment: false`) requires `spooksystems.org` for setup and node additions. Claim a hosted deployment for full control panel management, managed DNS and automatic HTTPS. Running or restarted nodes can serve using their last verified membership.
- **Telemetry** defaults to on. Before linking, local clusters send visitor IP addresses, request paths and inventory including node and upstream addresses. To avoid connections to Spook Systems, use local enrollment, set `telemetryEnabled: false` and leave the cluster unlinked. Prometheus works independently.
- **InstantAuth** is an optional site-wide sign-in gate. Set `instantAuth: true` at install, then follow the [InstantAuth guide](https://spooksystems.io/documentation/instantauth/) to add readers. Keep passwords out of values. Claim hosted deployments first if needed, as claiming changes the directory ownership.

- **Advanced YAML settings.** For new, locally enrolled sites without a sign-in gate, `additionalOrigins` seeds a validated list of public sites. The chart uses the image's initial configuration file instead of `ORIGIN` in this mode. Keep the seed unchanged across upgrades. Each hostname needs a domain route.
- **Primary and fallback.** Use `location/ordinal` in `originRoutes` and `fallbackReplica`. The chart derives the release-specific replica names. A standby needs at least three voting nodes. Configure a read-only health path and ensure independent writers are fenced.
- **Application accounts.** Choose Identity Gate or InstantAuth. Federation settings apply to the application gate. The optional management API requires a publisher grant. No private key is stored in values.

## Key knobs
`origin` · `initialLocation` · `additionalNodes` · `localEnrollment` · `instantAuth` · `browserNavigation` (adds two script tags to HTML pages; off for strict CSP) · `corsAllowedOrigins` · `telemetryEnabled` · `metrics.enabled` · `publicCIDRs` · `volumeset.capacity`

## Troubleshooting / considerations
- Node status, role and peers: `cpln workload exec {rel}-qscs --gvc GVC --location LOC --replica {rel}-qscs-0 --container qscs -- qscs status`.
- 503 with `x-qscs-mode: headless` → the node could not reach the origin (or the master) and has no saved copy of that URL. A few of these in the first two minutes after install are normal (seen on every test install); 30 of 30 requests succeeded once settled.
- New node stuck "Waiting to join" → check the first node and peer connectivity on 4443/4444. Also check access to `spooksystems.org` for hosted enrollment.
- Uninstall deletes the volumes and the node identities; a reinstall is a new, separate deployment. Hosted deployments may leave records on the vendor's side.
- To add nodes, append locations to `additionalNodes` and upgrade with the first node running. Reopen local admission if closed. Hosted clusters also need access to `spooksystems.org`. A claimed hosted cluster adds the new nodes under the same domain without a separate invitation.
- Other workloads in the GVC cannot reach the nodes internally (firewall is this workload only); use the public URL.
- `frontend` with a custom hostname also needs a Control Plane domain; not exercised in testing.
- The workload tag `cpln/publishNotReadyAddresses: "true"` is load-bearing: without it the master never listed the joined node as a peer (one install each way, 2026-12-09). Do not remove it.
- `metrics.enabled` proven end to end: `qscs_node_info{workload="{rel}-qscs"}` returns one series per replica from the org's metrics store.
- Origin down: a cached URL kept returning 200 until its 300 s lifetime ran out, then 503; uncached URLs return 503 at once (test report row 7).
- `initialLocation` not in the GVC: install succeeds, zero replicas, deployment message "deactivated because maxScale is set to 0".
- Slow origin (measured 2026-12-10): the node gives up after about 2.5 s waiting for the origin's first byte (503 `origin_unreachable`); that limit is inside QSCS, no chart setting. A response that has started is cut with a platform 504 at `requestTimeoutSeconds` (default 60; a 9 s response failed at 5 and passed at 60). QSCS buffers the whole response before sending it.
- The vendor's `QSCS_PUBLIC_TOPOLOGY` option is not exposed: no published URL could be found in testing.
- A request whose Host matches no configured frontend gets a 2-byte `ok` with `Access-Control-Allow-Origin: *`.
- In an earlier 4.3.64 rehearsal with local enrollment, InstantAuth enabled and reporting disabled, 40 nodes across 13 locations reported the same membership, challenged anonymous requests with HTTP 401 and exposed private metrics. Platform readiness preceded full membership. Check `/serving` on port 8081 on each replica before testing sign-in. The public URL can return 503 while nodes join. That test did not cover claiming or upgrades.
- For an existing InstantAuth cluster with readers, add one node at a time and verify a new sign-in after each join. The daemon accepts at most 200 members.
- Chart 1.1.0 adds install-time local enrollment and InstantAuth. InstantAuth defaults to off. For upgrades from 1.0.x, the wizard keeps hosted enrollment. CLI users must set `localEnrollment: false`. Keep the pinned digest for local enrollment or InstantAuth. The chart does not configure API Boost or expose the signed management API.
- Before upgrading, check for a legacy authenticator store on the issuer and follow the export steps linked in the README.
- Upgrade the local issuer first on locally enrolled clusters. For hosted enrollment, upgrade thin nodes before the master. Downgrades may be unsafe for state written by newer versions.
