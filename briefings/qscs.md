# QSCS — Maintainer Briefing

## What it is
- QSCS (QSCSCore 4.3.41) by Spook Systems Ltd: a self-hosted CDN. An HTTP edge cache in front of an existing web application; nodes in several locations join one cluster ("substrate") and replicate the cache between them. Vendor image `docker.io/spooksystems/qscs`, pinned by tag and digest, amd64 only.
- **Contributed by the vendor** (templates PR #773); they maintain the image and bump the pin after testing new releases.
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

- No identity, policy or secret: the image's `auto-cpln` mode needs none. Replica 0 in `initialLocation` enrolls with `spooksystems.org` and becomes the master; other replicas prove themselves to it with a nonce callback and join as thin nodes.
- Thin nodes serve from their own cache and fetch misses **through the master**, so the master is on the path of every uncached request.
- Placement: `defaultOptions` min/max 0, one `localOptions` entry per listed location with its node count.
- Vendor dependency: enrollment at install and when adding nodes needs `spooksystems.org`. Running and restarted nodes keep serving without it on their last verified membership (fixed in 4.3.41 after our test; on 4.3.40 a restarted master did not start).
- Telemetry to `monitoring.spooksystems.org` is on by default (`telemetryEnabled`).

## Key knobs
`origin` · `initialLocation` · `additionalNodes` · `browserNavigation` (adds two script tags to HTML pages; off for strict CSP) · `corsAllowedOrigins` · `telemetryEnabled` · `metrics.enabled` · `publicCIDRs` · `volumeset.capacity`

## Troubleshooting / considerations
- Node status, role and peers: `cpln workload exec {rel}-qscs --gvc GVC --location LOC --replica {rel}-qscs-0 --container qscs -- qscs status`.
- 503 with `x-qscs-mode: headless` → the node could not reach the origin (or the master) and has no saved copy of that URL. Seen once on the first request right after install.
- New node stuck "Waiting to join" → the master is not ready, or `spooksystems.org` is unreachable.
- Uninstall deletes the volumes and the node identities; a reinstall is a new, separate deployment. Node records may remain on the vendor's side.
- After a deployment is claimed in the vendor's control panel, new nodes join by invitation, not by adding `additionalNodes` entries.
- Other workloads in the GVC cannot reach the nodes internally (firewall is this workload only); use the public URL.
- `frontend` with a custom hostname also needs a Control Plane domain; not exercised in testing.
- Not tested: nodes in two different locations joining (test slots have one location each; CI covers it), the claim flow, the platform scraping the metrics port.
