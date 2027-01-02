# NATS — maintainer briefing

**What it is.** A NATS cluster — one cluster per location, joined into a super cluster by NATS gateways
when more than one location is configured — with optional JetStream persistence. NATS is Apache-2.0;
clustering, gateways and JetStream are all in the free product, nothing is enterprise-gated.

**3.0.0 is the GVC-removal conversion.** 2.x created its own GVC; 3.0.0 deploys into the GVC you install
into and refuses to render if the 2.x `gvc` key is still present. It is standalone — nothing vendors it,
and it vendors nothing.

**3.1.0 adds optional authentication** (`auth.credentialsSecretName`, default off). One username/password
from a user-created dictionary secret guards clients, WebSocket, routes and gateways; the credential never
reaches the Helm release. Auth off renders byte-identical to 3.0.0 apart from the chart-version tags.

**4.0.0 refuses public access without authentication (work item 5622).** `nats.validatePublicAccess`
fails the render when `allowCIDR` is non-empty and neither `auth.credentialsSecretName` nor an
`authorization`/`accounts` block in `nats_extra_config` is set (same case-insensitive pattern as
`nats.validateAuth`); the wizard mirrors it as an error rule on install AND upgrade (3.x only warned on
install, advised on upgrade). `/0` is not refused once auth is on. MAJOR because a 3.x release that is
public without auth stops upgrading until it adds a secret or empties `allowCIDR` (README "Upgrading to
4.0.0"). Default render is byte-identical to 3.2.0 apart from the version tags. First version with
`tests/` (baseline = public-with-auth shape, plus a `noauth` variant for the default; checks: authenticated
pub/sub across servers, anonymous and wrong-password CONNECT refused, anonymous pub/sub on the default).
Comments (`#`, `//`) in `nats_extra_config` are stripped before the auth match, so a commented-out block
does not count.

**4.1.0 is a security update (work item 6103): NATS Server 2.11.6 → 2.14.11.** 2.11 is end of life
(last patch 2.11.17); 2.14.11 carries every fix from the November 2026 advisory batch (the newest
`patched` entries there are 2.14.10 / 2.15.3). 2.14, not 2.15: the 2.15 upgrade guide recommends arriving
from 2.14.7+ and warns that `js_raft_delete_range` (on by default in 2.15) "may cause problems" when
upgrading directly from 2.12 or earlier; 4.1.0 puts every release on 2.14, so a later bump to 2.15 is the
supported hop. The 2.14.x alpine Dockerfile is unchanged from 2.11.x (same entrypoint, busybox wget, root),
so the start script is untouched. Behaviour changes users may see: JetStream API strict mode (2.12), TLS
insecure ciphers off by default (2.12; only matters with a `tls` block in `nats_extra_config`). No values
key changed; the render differs only in the image and chart-version tags. Rollback to 4.0.0 is not
supported (NATS documents downgrades from 2.12 only to 2.11.9+); the README says snapshot first. New check
`server-version` (since 4.1.0) reads `/varz` on 8222 and must report `2.14.11`.

**Common use cases.** Low-latency service-to-service messaging, request/reply between services, and
durable streams via JetStream where a full Kafka deployment is more than the workload needs.

## Architecture on cpln

| Resource | Notes |
|---|---|
| `workload` (stateful) `{release}-nats` | One NATS cluster per location; `replicaDirect: true`, which the peer DNS depends on |
| `volumeset` `{release}-nats-vs` | `/data/nats` JetStream store, per replica. Only when `jetstream.enabled` |
| `secret` `{release}-nats-secret` | `start.sh` — generates each server's `nats.conf` at boot |
| `secret` `{release}-nats-extra-data` | Only when `nats_extra_config` is non-empty |
| `identity` + `policy` `{release}-nats-policy` | `reveal` on this release's secrets, plus the user's credentials secret when auth is on |
| `policy` `{release}-nats-gvc-policy` | **New in 3.0.0.** `view` on exactly the one install GVC, for the boot-time location check. Never `target: all` |

- **No `kind: gvc`.** `createsGvc: false`; every resource lands in `.Values.global.cpln.gvc`.
- Ports: `4222` clients, `6222` routes (within a location), `7222` gateways (between locations, published
  only for a multi-location release), `8080` WebSocket, `8222` monitoring (bound but not published).
  All TCP — NATS clustering is not gossip, so the platform's no-UDP limit never comes into it.
- Peers are addressed as `replica-N.{workload}.{location}.${CPLN_GVC}.cpln.local`. **The GVC comes from
  the runtime built-in now, not from Helm**, so it cannot drift from where the workload actually runs.
- **No probes**, as in 2.x. Note the consequence: `ready: true` says nothing about whether routes formed.

## Key knobs (shipped defaults)

| Knob | Default | Notes |
|---|---|---|
| `locations[]` | 1 × `aws-us-east-1`, `replicas: 3` | **Was `gvc.locations`, 3 locations × 2, in 2.x.** Must already exist in the GVC |
| `image` | `nats:2.14.11-alpine` | Pinned. **No curl in this image** — the boot GVC check uses busybox wget |
| `resources` | `100m` / `256Mi` | Small; raise for real throughput |
| `nats_defaults.*.port` | 4222 / 6222 / 7222 / 8080 | Validated at render against reserved ports and collisions |
| `allowCIDR` | `[]` | Closed by default. From 4.0.0 a non-empty list without auth fails at render (`nats.validatePublicAccess`) |
| `jetstream.enabled` | `false` | Off means in-flight only; an unsubscribed message is gone |
| `volumeset.capacity` | `10` GiB per replica | Only used when JetStream is on |
| `volumeset.snapshots.schedule` / `.retentionDuration` | `"0 3 * * *"` / `7d` | From 3.2.0; `""` = no scheduled snapshots; more often than hourly fails at render (`nats.validateSnapshots`, mirrored in the wizard). Final snapshot on delete either way |
| `auth.credentialsSecretName` | `""` | Off. A dictionary secret with `username`, `password`; prerequisite, created by the user |
| `nats_extra_config` | `""` | Injected verbatim; stored in the release, so never credentials |
| `internalAccess.type` | `same-gvc` | Also governs how servers reach each other |

## The three-layer GVC defence (3.0.0)

1. **Render-time `fail`** if `.Values.gvc` is present — makes the destructive 2.x→3.0.0 upgrade impossible.
2. **`defaultOptions.minScale/maxScale: 0`**, with `localOptions` supplying the real per-location counts,
   so an undeclared GVC location starts nothing.
3. **Boot-time GVC read** (`$CPLN_ENDPOINT/org/$CPLN_ORG/gvc/$CPLN_GVC`) for the direction the platform
   does not validate at all — a `localOptions` location the GVC lacks is stored and inert.

## How authentication is wired (3.1.0)

- The secret's keys arrive as env vars `NATS_AUTH_USER`/`NATS_AUTH_PASSWORD` (`cpln://secret/...`); `start.sh`
  writes them into `nats.conf` as **escaped double-quoted strings**, then unsets them. **Not `$VAR` config
  references**: nats-server re-parses a referenced env value as config — measured on 2.11.6, `123456` and `12k`
  crash it (nil pointer), a space or `}` fails to parse, and `#` silently truncates the password.
- The same credential goes in the top-level, `cluster` and `gateway` `authorization` blocks, AND
  percent-encoded into every route and gateway URL. **Routes do not fall back to the cluster block's
  credentials** — with bare URLs every route was refused `Authentication Failure` (measured). Without route
  auth, a rogue server dialling 6222 received published messages (measured with auth off; refused with it on).
- WebSocket inherits the top-level authorization (no separate block needed; measured).
- A key MISSING from the secret never reaches the script: the platform refuses the container
  (`CreateContainerConfigError: couldn't find key password`, only in `status.versions[].message`, no logs).
- Boot refuses (FATAL) an empty key, a newline, or a bcrypt-looking (`$2…$`) password — servers must
  present the plain password to each other.
- Render-time `fail` (`nats.validateAuth`) refuses an `authorization`/`accounts` block in `nats_extra_config`
  while auth is on, case-insensitively (nats-server
  reads `AUTHORIZATION {}` as `authorization {}` — measured overriding the chart's credentials). With auth off such a block still works (pre-3.1.0 behaviour) — the wizard only advises.
- Single user by design for v1: one shared credential, full permissions. Per-user permissions/accounts (or
  nkeys/JWT) would be the next step and need an accounts design, not a list knob.

## Troubleshooting traps

- **Never `helm upgrade` a 2.x release onto 3.0.0.** The upgrade drops `kind: gvc` and Helm prunes it,
  destroying the GVC and everything in it — measured at 6 s on a sibling template, while printing
  `upgraded successfully`. The render-time guard blocks the normal path; migrate to a new release instead.
- **In-place path (2026-10-29, proven live 2.0.0 → 3.1.0):** `scripts/keep-gvc.py` marks the GVC `keep`, then
  `helm upgrade --gvc <old GVC>` with the translated values updates every resource in place; README "Upgrading in place from 2.0.0".
- **`internalAccess` governs route and gateway traffic, not just clients.** A `workload-list` naming only
  clients cuts the cluster off from itself: routes never establish, JetStream loses its meta group, and
  every replica still reports `ready: true`. The chart adds its own workload to the list automatically.
  `internalAccess: none` is refused outright for any multi-server deployment.
- **JetStream on exactly 2 servers is refused at render.** Quorum is 2 of 2, so losing either takes
  JetStream down completely — strictly worse than one standalone server. Use 1, or 3 or more.
  A 3-server roster with one location missing from the GVC becomes this shape at runtime; the startup
  script warns when it sees exactly 2 servers present.
- **The boot check is asymmetric by design.** With JetStream ON, a *fresh* server exits on a missing
  location and an *initialised* one only warns. With JetStream OFF it only ever warns — a stateless server
  is rescheduled routinely, and exiting would take a live, working bus offline the next time a replica
  moved. Check A (running in a location that is not configured at all) always exits.
- **Auth is off and `allowCIDR` is `[]` by default**, so a default install is closed. Adding ranges without
  auth would publish an unauthenticated bus — measured handing an anonymous client the cluster name, every
  server name and their private IPs. Through 3.2.0 the wizard only warned; from 4.0.0 the chart refuses it.
- **Missing credentials secret = silent wedge** (no logs); `get-deployments` → `status.versions[].message`.
  Turning auth on during an upgrade adds a new reveal grant, so the CLAUDE.md edge-cache stall may apply
  (wait ~5 min, then `force-redeployment`). Measured once on nats: no stall, rollout done in 4m59s.
- **Rotating the password needs `cpln workload force-redeployment`**; until then the old one keeps working.
  **During that rollout the cluster is split**: new-password and old-password servers refuse each other's
  routes (~40k `Authentication Failure` lines over 2 min, measured) and messages do not cross the split
  until every server has restarted. A two-user overlap (NATS `users` list) would remove it; not built.
- **`nats_extra_config` is injected verbatim.** A syntax error there is a container that will not start,
  not a render failure, so it is easy to mistake for an infrastructure problem.
- **Cross-region gateway traffic is billed.** A single-location install is the default for that reason.

## Resolved: the public-access default

2.x shipped `allowCIDR: [0.0.0.0/0]` with no NATS authentication, so a default install published an open
message bus. 3.0.0 ships `allowCIDR: []` (the shipped `values.yaml`); the README and the `values.yaml`
comment tell users to add ranges only with authentication on — since 3.1.0 via `auth.credentialsSecretName`
(earlier versions pointed at an `authorization` block in `nats_extra_config`, which put the password in the release).

**Volume snapshots (3.2.0, work item 5219):** through 3.1.0 the JetStream volume set had no `snapshots` block, so no snapshot was ever taken, not even on uninstall. 3.2.0 renders a whole block: `createFinalSnapshot: true`, a daily schedule and 7-day retention. Upgrading turns them on.
