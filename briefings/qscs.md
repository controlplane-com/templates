# QSCS — Maintainer Briefing

## What it is
- QSCS (QSCSCore 4.3.70 in chart 1.2.0, 4.3.69 in 1.1.0) by Spook Systems Ltd: a self-hosted CDN. An HTTP edge cache in front of an existing web application; nodes in several locations join one cluster ("substrate") and replicate the cache between them. Vendor image `docker.io/spooksystems/qscs`, pinned by tag and digest, amd64 only.
- **Contributed by the vendor** (templates PRs #773, #855, #930, #938); they maintain the image and send version bumps. We carry their commits on a same-repo branch so CI can run, and trim to what we can test.
- **License: proprietary, closed source.** Free for development and testing with no limit on nodes or origins; **production use requires an Enterprise license** (£300/month at the time of writing). Listed as a one-off partner exception to the license rule (maintainer ruling 2026-12-09); the README, catalog entry and docs state the requirement.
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

- No identity, policy or secret: the image's `auto-cpln` mode needs none. Replica 0 in `initialLocation` creates the cluster and becomes the master; other replicas prove themselves to it with a nonce callback and join as thin nodes.
- Thin nodes serve from their own cache and fetch misses **through the master**, so the master is on the path of every uncached request.
- Placement: `defaultOptions` min/max 0, one `localOptions` entry per listed location with its node count.
- **Enrollment (1.1.0):** `localEnrollment: true` is the default for a NEW install: replica 0 is the issuer (`Authority: local (issuer)`, `Account link: unlinked`) and admits the others with no call to `spooksystems.org`. `false` = hosted enrollment, as in 1.0.x (needed for control-panel management after claiming). The chart only sends `QSCS_LOCAL_ENROLLMENT=false`; it never sends `true`, so a 1.0.x cluster upgraded with default values keeps hosted enrollment (proven live and in CI).
- **Telemetry is OFF by default from 1.1.0** (maintainer ruling 2026-12-30; it was on in 1.0.x). The vendor states that locally enrolled nodes with telemetry on send visitor IPs and request paths. `telemetryEnabled` sets both `QSCS_DISABLE_TELEMETRY` and `QSCS_DISABLE_INVENTORY`.
- **InstantAuth (1.1.0, `instantAuth: true`, install-time):** every node answers 401 with a sign-in page until the visitor signs in. The reader directory lives on replica 0; `qscs instant-auth user add HOST USER` (password on stdin) works there by exec with no key or grant, and is refused on thin nodes (`run_on_directory_issuer`).

## Key knobs
`origin` · `allowPrivateBackend` · `initialLocation` · `additionalNodes` · `additionalOrigins` · `originRoutes` (with `failover_policy`) · `localEnrollment` · `instantAuth` · `identityGate` + `identityAuthUrl` · `browserNavigation` (adds two script tags to HTML pages; off for strict CSP) · `corsAllowedOrigins` · `telemetryEnabled` · `metrics.enabled` · `publicCIDRs` · `volumeset.capacity`

## Troubleshooting / considerations
- Node status, role and peers: `cpln workload exec {rel}-qscs --gvc GVC --location LOC --replica {rel}-qscs-0 --container qscs -- qscs status`.
- 503 with `x-qscs-mode: headless` → the node could not reach the origin (or the master) and has no saved copy of that URL. A few of these in the first two minutes after install are normal (seen on every test install); 30 of 30 requests succeeded once settled.
- New node stuck "Waiting to join" → the master is not ready; with hosted enrollment also check that `spooksystems.org` is reachable.
- Uninstall deletes the volumes and the node identities; a reinstall is a new, separate deployment. Node records may remain on the vendor's side.
- Adding a node after the deployment is claimed needs no invitation (vendor, 2026-12-10): add it to `additionalNodes` and upgrade; the first node authorizes it (must be running, `spooksystems.org` reachable) and it appears under the same domain in the vendor's control panel. Not exercised in testing (claim flow needs a vendor account).
- Other workloads in the GVC cannot reach the nodes internally (firewall is this workload only); use the public URL. QSCS itself can reach an internal origin (see `allowPrivateBackend`).
- `frontend` with a custom hostname also needs a Control Plane domain; not exercised in testing.
- The workload tag `cpln/publishNotReadyAddresses: "true"` is load-bearing: without it the master never listed the joined node as a peer (one install each way, 2026-12-09). Do not remove it.
- `metrics.enabled` proven end to end: `qscs_node_info{workload="{rel}-qscs"}` returns one series per replica from the org's metrics store.
- Origin down: a cached URL kept returning 200 until its 300 s lifetime ran out, then 503; uncached URLs return 503 at once (test report row 7).
- `initialLocation` not in the GVC: install succeeds, zero replicas, deployment message "deactivated because maxScale is set to 0".
- Slow origin (measured 2026-12-10): the node gives up after about 2.5 s waiting for the origin's first byte (503 `origin_unreachable`); that limit is inside QSCS, no chart setting. A response that has started is cut with a platform 504 at `requestTimeoutSeconds` (default 60; a 9 s response failed at 5 and passed at 60). QSCS buffers the whole response before sending it.
- The vendor's `QSCS_PUBLIC_TOPOLOGY` option is not exposed: no published URL could be found in testing.
- A request whose Host matches no configured frontend gets a 2-byte `ok` with `Access-Control-Allow-Origin: *`.
- Not tested: the claim flow, linking a locally enrolled cluster to an account, two-factor sign-in, and turning `instantAuth` on after install.
- **Internal origins work from 1.2.0 (QSCS 4.3.70) with `allowPrivateBackend: true`** on that site (measured 2026-12-31, three nodes): `origin: http://WORKLOAD.GVC.cpln.local:80` served from every node; the same origin on a site without the opt-in was refused. The origin workload's firewall must allow the QSCS workload. On 1.0.1 and 1.1.0 (4.3.69 and older) an internal origin returns 503 `origin_unreachable` whatever is set (mesh addresses are in 240.0.0.0/4). The key is YAML-only in the wizard.
- **Still left out** (vendor's PR #930, untested by us): federation, the management API, cookie/redirect mapping.
- **Identity Gate (1.2.0, `identityGate: true` + `identityAuthUrl`, YAML-only in the wizard):** sign-in against the application's own verifier. Proven by hand 2026-12-31 with an HTTPS verifier workload and a real browser: every path except `/` answers 401 to an anonymous visitor; **the root page `/` stays public by design** (the application's sign-in form loads there); a wrong password is refused; a right one makes QSCS POST `{uuid, origin, credentials: "user:password"}` to the verifier and opens the protected paths; sign-out closes them again. QSCS ships no sign-in page in this mode: the application calls the browser helper (`qscs.createSession().login()`), which also expects an account endpoint from the application (against a plain origin it reports "Account data is unavailable" although the session exists). A full application-side login form was not tested by us; the vendor's CI check covers session continuity across a failover.
- **1.2.0 adds `additionalOrigins` and `originRoutes`** (vendor commits d4b09e72 and PR #938): several sites on one cluster, and per-site primary and standby nodes with a health check. Both need local enrollment. Sign-in (InstantAuth or Identity Gate) works with one site only, and a route on that site needs a primary and a standby; the chart fails the render otherwise.
- **Both are read once, at the cluster's first start** (measured 2026-12-31, three nodes): an upgrade that added a third site and swapped a route's nodes rolled all nodes and changed nothing in `qscs status`. The wizard locks both on upgrade; the CLI cannot. Runtime changes exist in the vendor CLI (`qscs enrollment origin.put`, `origin.assign`) but are undocumented and untested.
- Measured on the same cluster: both sites served 200 from all three nodes; during the rolling restart the routed site moved to its standby (term 2) and stayed there (no fail-back).
- **`failover_policy` (4.3.70): `automatic`, `fenced`, `manual`.** Default is automatic when primary and standby share an origin, fenced when the standby has its own `fallback_backend` or the origin is loopback. Measured 2026-12-31 on three nodes with two internal origins and `failover_policy: automatic`: suspending the primary's origin moved the site to the standby node (term 2) and new pages came from the standby origin on all three nodes, with no manual step (time not measured; the vendor reports about 40 s). `fenced` (`qscs enrollment origin.fence`) and `manual` (`origin.approve`) are proven only by the vendor's CI checks. On 4.3.69 a separate standby origin always needed fencing and we could not reach that step by hand in three attempts. Without `fallback_backend`, stopping the serving node moved the site to the other node in about 49 s.
- Upgrade 1.0.1 → 1.1.0 (4.3.48 → 4.3.69), two nodes: thin node restarted first, master last, UUIDs and roles kept, public endpoint 200 throughout. A node added afterwards joined on both the upgraded (hosted) and a new (local) cluster.
- After a scale-out the first no-op upgrade reports the volumeset `Updated` once; the second is `Unchanged` and `drift-diff.py` is clean.
- A downgrade is not promised safe on state written by a newer release (vendor docs, Upgrades page).
