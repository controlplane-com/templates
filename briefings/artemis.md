# Apache Artemis — Maintainer Briefing

Latest: 2.0.0 (replication pairs with a bundled ZooKeeper, mirror credential, queues, external TCP; `ha.enabled` retired). 1.1.0 (application users) and 1.0.0 are unchanged.

## What it is
- Apache Artemis 2.57.0, the JMS / AMQP 1.0 / MQTT / STOMP / OpenWire broker that succeeds ActiveMQ Classic. Apache-2.0 (permissive open-source license, nothing paid or gated). It speaks AMQP 1.0, not RabbitMQ's 0-9-1.
- Image: the official `apache/artemis:2.57.0` (uid 1001, bash + perl, no curl/nc). ZooKeeper (a small coordination service, our `zookeeper` 1.0.0 template) is bundled only with replication.

## Common use cases
- A JMS broker for Java services that must not lose an acknowledged message when a broker dies (replication pairs).
- Disaster recovery (a standby copy in another region): the two-location mirror.
- Per-region work queues, or an MQTT ingest bridged to AMQP.
- Brokers reachable from outside Control Plane over TLS (`externalAccess`).

## Architecture on cpln
| Resource | Purpose |
|---|---|
| `{rel}-artemis` stateful | 1 broker per listed location, or 2×`pairs` brokers in one location |
| `{rel}-artemis-vs` | one block volume per broker, daily snapshots |
| `{rel}-zookeeper` (subchart, replication only) | 3 servers (perLocation); the lock that picks which broker of a pair serves |
| identity + policies | reveal on the admin, application-user, mirror and ZooKeeper secrets; GVC view (two locations / externalAccess) |
| domain (externalAccess) | `{publicAddress}`, port 61616 tcp, per-broker hostnames via the dedicated load balancer |

- **Replication = "peers":** both brokers of a pair are `<primary>` with the same coordination id (`sha256("{wl}/{loc}/{pair}")[:16]`, a cross-version invariant), `group-name p{pair}`, Curator lock manager (`session-ms` 18000 + `session-percent` 100 = an effective 18 s session; with the default percent (33) 18000 became 5940 ms and a ZooKeeper rolling restart still forced a failover; namespace `{wl}-{loc}`). The lock holder serves; the other is a synchronous backup. Replica `2p`/`2p+1` = pair `p`. Pairs are clustered (static connectors, ON_DEMAND, redistributionDelay 0). The instance is rebuilt in `/tmp` each boot; the volume holds only data (`/var/lib/artemis-data/broker`). ZooKeeper login is SASL via a JAAS `Client` block + `-Dzookeeper.fips-mode=false`.
- **Replication start:** waits for a ZooKeeper `srvr` answer (leader/follower) over `/dev/tcp`, logs every 30 s, FATAL at 300 s. Readiness = exec `ready.sh` (Jolokia `Active` or `Backup`). Stop trap: a serving broker whose backup is still syncing waits up to 45 s (`STOP:` log lines). `OrderedReady`, `maxSurgeReplicas 0%`, no liveness probe.
- **Mirror (two locations):** unchanged from 1.1.0 (gate on catch-up, active-passive takeover/failback, `HOLDING`), except the AMQP connection now logs in with `mirror.credentialsSecretName` (role `mirror`, broker.properties `securityRoles."#".mirror.*`, merged with broker.xml's `amq` rights).
- **Layout guard:** single/mirror brokers mount at `/var/lib/artemis-instance`, replication at `/var/lib/artemis-data`; each refuses the other's volume with a FATAL.

**Key knobs:** `credentialsSecretName` · `applicationUsers` · `locations` (1–2; exactly 1 with replication) · `queues` ([]) · `replication.enabled` (false; fixed at install) · `replication.pairs` (1–4, scale up only) · `zookeeper.credentialsSecretName` / `.locations` (= broker location) / `.replicas` · `mirror.credentialsSecretName` (required with two locations) + `mirror.*` · `multiZone` (one-way) · `externalAccess.*` · `resources` · `volumeset.*` · `internalAccess` · `publicAccess` (refused with replication) · `ha.enabled` (retired, must stay false).

**Availability:** single broker = a restart is a short outage. Replication = in-location failover with no acknowledged loss (a dead serving broker is detected after the 18 s ZooKeeper session expires, then the backup takes over) and rollouts one broker at a time. Changing `pairs` restarts every broker in turn and rolls ZooKeeper (brief client interruption; measured ~1.5 min for 1→2, 0 lost). Two locations = survives a region loss (async mirror). Replication + mirror together is refused in 2.0.0.

## Troubleshooting / considerations
- Nothing Active with replication: check ZooKeeper first (`echo srvr` to 2181 on a server shows Mode). `waiting for ZooKeeper quorum` in the broker log = the ensemble or its secret.
- `Quorum UNAVAILABLE` = ZooKeeper lost its majority; the broker stops by design (no split brain) and returns with ZooKeeper.
- **Known limitation (R9, accepted for 2.0.0; 2.1.0 follow-up):** a ZooKeeper rolling restart (force-redeployment, `zookeeper.*` change, `quorumPassword` rotation, subchart upgrade) fails every pair over. Evidence (round 3, effective session 18 s confirmed): both brokers' Curator clients sat SUSPENDED for the full 18 s and never reconnected, although the ensemble had already re-elected; the live then logged `Quorum UNAVAILABLE` and stopped, the backup took over. 0 lost (8367/8367), ~37 s client gap. One ZooKeeper server down (R7) causes NO failover. Hypotheses to test: Curator `connection-ms` (default 8000, `connection-ms` property exists in 2.57) vs the roll, connect-string handling (service vs per-replica names while servers restart), or how the platform rolls the servers. `session-ms` 18000 + `session-percent` 100 stay.
- Clients must use the AMQP `failover:(amqp://replica-0…:61616,amqp://replica-1…:61616)?failover.maxReconnectAttempts=-1` URL listing every broker (proven 400/400 through a kill); the service name can land on a backup. A Core `(…,…)?ha=true` list never connects to 2.57 pairs (`AMQ219014`, packet -4 unanswered); single-URL Core works against the serving broker with no failover. OpenWire failover is unproven and not documented.
- Never turn `replication.enabled` on/off on an existing release (layout FATAL); never lower `pairs` without draining (README "Removing a pair"); never turn `multiZone` off.
- `ha.enabled: true` 1.x releases: `helm upgrade` is refused (render `fail`) and the wizard blocks it; migrate side by side (README "Moving from ha.enabled").
- Two-location 1.x upgrade: create the mirror secret first and set `mirror.credentialsSecretName` (default `""`); the render fails without it.
- External access needs the GVC's dedicated load balancer (billed), a verified domain, a CNAME per broker plus `_acme-challenge`; without the LB the broker logs a `WARNING` at boot. It also opens the console login at the canonical endpoint to `inboundAllowCIDR`.
- Disk: each replication broker keeps up to 2 old journals (`oldreplica.N`) after re-syncs; size for ~3× the backlog.
- Removing a name from `queues` leaves the queue in place.
- Missing secret: no logs; `get-deployments -o yaml` names it under `status.versions[].message`. Once created, the deployment recovers on its own within about 10 minutes; force-redeployment skips the wait.
- Plain internal name does not fall back to the other location (two locations); failover URL or repoint clients until internal routing (5354) ships.
- Admin password rotation with replication: the cluster/replication login IS the admin, so force-redeployment deadlocks (new-password replica gets `AMQ224058`, never ready; the old-password replica-0 never gets its turn). Recovery (tested): `cpln workload replica stop RELEASE-artemis --replica-name RELEASE-artemis-0 --location LOCATION --gvc GVC`, then the new password works, the old is refused, no messages lost. README "Rotating the admin password". One-broker / mirror rotation not separately tested.
- Never test with `suspend` on brokers; use `force-redeployment`, not `cpln workload stop/start`.
- Runtime > Threads monitoring returns 403 (Hawtio ACL), accepted.
