# Apache ZooKeeper — Maintainer Briefing

Latest: 1.0.0 (new template).

## What it is
- Apache ZooKeeper 3.9.7: the coordination service (znodes, watches, ephemeral nodes, ZAB consensus) behind SolrCloud, HBase, Curator recipes and older Kafka/Hadoop tooling. Apache-2.0 (permissive open-source license, nothing paid or gated).
- Image: the official Docker Hub `zookeeper:3.9.7` (Temurin JRE, root with `gosu`, user `zookeeper` uid 1000; has `nc`, `wget`, `timeout`, no curl). The chart depends on the binary, not the image's `docker-entrypoint.sh`: it writes its own `zoo.cfg`, `myid` and JAAS files and runs `gosu zookeeper zkServer.sh start-foreground`.
- Icon: the zookeeper figure cropped from https://www.apache.org/logos/res/zookeeper/zookeeper_highres.png, padded to 512×512 transparent RGBA.

## Common use cases
- The ensemble an application requires (SolrCloud, HBase, NiFi, Pulsar-style tooling) — replaces a self-run or Bitnami-chart ZooKeeper.
- Leader election, distributed locks and config watches with Apache Curator.
- One ensemble across three regions that survives a region loss (`global`).

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{release}-zookeeper` stateful workload | the servers; `replicaDirect` gives each a stable address `replica-N.{release}-zookeeper.{loc}.{gvc}.cpln.local` |
| `{release}-zookeeper-vs` volumeset | `/data` (snapshots) + `/data/datalog` (transaction log), one volume per server, daily snapshots |
| identity + `-policy` | `reveal` on exactly `credentialsSecretName` |
| `-gvc-policy` (global only) | `view` on the install GVC (`targetKind: gvc`), for the boot location check |

- **`perLocation` (default):** `replicas` (3 or 5) servers per location, each location an independent ensemble; myid = replica index + 1. `locations: []` = every GVC location (`defaultOptions` min/max = replicas); a list = only those (`defaultOptions` 0 + `localOptions` per location).
- **`global`:** 3/5/7 listed locations, one server each, one ensemble; myid = 1-based position in `locations` (so the order is fixed). Boot GVC read (wget, HTTP/1.1 to `$CPLN_ENDPOINT`, ≤4 attempts): FATAL on fresh data if a listed location is missing or a majority is impossible, WARN on existing data, fail-open if the read fails.
- **Auth:** SASL DIGEST-MD5 for clients (`enforce.auth.enabled`, unauthenticated sessions closed) and between servers (`quorum.auth.*`, fixed username `zkquorum` + `quorumPassword`). `-Dzookeeper.fips-mode=false` on server AND client JVMs: 3.9 defaults to FIPS mode, which disables DIGEST-MD5, and the ensemble silently never forms (spike finding). `CLIENT_JVMFLAGS` is preset, so `zkCli.sh` in `cpln workload exec` is logged in.
- `quorumListenOnAllIPs=true`; AdminServer off; 4lw whitelist `ruok,srvr,mntr`; autopurge 3 snapshots, hourly; heap = half of `resources.memory`.
- Readiness + liveness = `ruok` on loopback (process up, NOT in quorum: a quorum-gated readiness would deadlock a full restart because not-ready replicas are unreachable).
- myid guard: a stored `/data/myid` that differs from the derived one is FATAL. Only a `global` reorder changes a stored id; a perLocation replicas/locations change keeps ids and is NOT caught. Credentials guard: username `[A-Za-z0-9._-]`, passwords without space/quote/backslash.
- Exported helper `zookeeper.connectString` (dict release/gvc/topology/replicas/locations/location) for consumer charts; the server also writes it to `/tmp/zk-connect` and logs `clients connect with: …`.

**Key knobs:** `credentialsSecretName` (required dictionary `username`/`password`/`quorumPassword`) · `topology` (perLocation/global) · `replicas` (3/5) · `locations` ([]) · `multiZone` (false; never off once on) · `resources` (500m/1Gi, ≥ 512Mi) · `volumeset.capacity` (10) · `volumeset.snapshots` · `internalAccess` (same-gvc/same-org/workload-list; own workload auto-added). Shape knobs are fixed at install: the wizard blocks changing them (`oldSelf` rules); the chart itself refuses only a `global` reorder (myid guard), so a CLI resize/relocation is unsupported and unguarded.

**Availability:** perLocation survives 1 (of 3) or 2 (of 5) servers down per location; OrderedReady replaces one server at a time (rolling-upgrade continuity to be measured live, spec row A2). global survives a minority of locations, but an upgrade restarts every location's single server at once (each location is its own 1-replica deployment).

## Troubleshooting / considerations
- Missing secret: no logs at all; `cpln workload get-deployments … -o yaml` → `status.versions[].message`; create it, then force-redeployment.
- READY ≠ quorum: check `echo srvr | nc 127.0.0.1 2181` (`Mode: leader/follower`; "not currently serving requests" = no quorum).
- Never hand out the workload address `RELEASE-zookeeper.GVC.cpln.local`: in perLocation the mesh may route to another location's separate ensemble.
- SASL is authentication only; any logged-in client can change any znode unless ACLs are set (`setAcl /path sasl:USER:cdrwa`, verified locally).
- Rotating `quorumPassword` = update the secret + `force-redeployment` (tested twice live 11-30, perLocation 3 servers): mixed passwords cannot form a quorum, so writes stop for ~75-110 s mid-rollout (after the 2nd restart, until 2 new-password servers elect); every acknowledged write kept (21/21, 40/40); `localOptions` untouched. Never `cpln workload stop`/`start`: it rewrites `localOptions` to autoscaling 1-5 and the location comes back with 1 server. A no-outage rotation would need a second accepted quorum password (JAAS `user_` entries) — not built.
- **Never turn `multiZone` off once on** (default false, ruling 11-30: not every location supports it yet, e.g. aws-us-west-2 rejects it with "multizone enabled in an incompatible cluster"; the spike found all 3 servers + volumes in us-east-1a without it, so the README tells users to turn it on where supported): volumes stay in their zone, and a server whose volume is in another zone stays `initializing`. Wizard blocks turning it off; recovery = upgrade with `multiZone: true` + force-redeployment.
- Not offered: dynamic reconfig, TLS (the mesh encrypts in transit), Prometheus metrics provider, changing the shape after install.
