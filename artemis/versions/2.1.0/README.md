# Apache Artemis

Apache Artemis, the successor to ActiveMQ Classic, is a message broker for JMS, AMQP 1.0, MQTT, STOMP and OpenWire clients. This template runs one broker in one location, or replication pairs (each write copied to a backup broker, a bundled ZooKeeper ensemble deciding which serves); with two locations, one broker or one pair in each, kept in sync by a two-way AMQP mirror (asynchronous, or synchronous with `mirror.sync`), active-passive or active-active.

## Architecture

- **Workload** — a `stateful` workload running the official `apache/artemis` image in the locations listed in `locations` (the GVC's other locations run nothing). Each broker has a stable address, `replica-N.RELEASE-artemis.LOCATION.GVC.cpln.local`.
- **Volume set** — one volume per broker with daily snapshots.
- **Replication (`replication.enabled`)** — in each listed location `2 × replication.pairs` brokers (one pair with two locations); replica `2p` and `2p+1` form pair `p`. In each pair one broker serves and the other is its backup, which receives every write before the client is told it is stored. A bundled `zookeeper` ensemble (`RELEASE-zookeeper`, 3 servers per location) holds a lock per pair: when the serving broker stops, its backup takes the lock and serves. Pairs form one cluster that moves messages to the pair where their consumer is connected.
- **Mirror (two locations)** — each location's serving broker copies every message, acknowledgement and queue change to the other location over port 61617, logging in with the mirror's own secret. `active-passive` (default): the primary location serves clients and the other opens when the primary has been unreachable for `mirror.takeoverSeconds`; `active-active`: both serve. With replication, a `mirror-proxy` sidecar (HAProxy) in each broker sends the mirror to whichever broker of the other location's pair serves; the pair's backup holds the mirror's unsent queue too, so the mirror resumes after a failover on either side.
- **External access (optional)** — a domain that gives every broker its own TLS hostname on port 61616 through the GVC's dedicated load balancer.
- **Identity + policies** — `reveal` on exactly the secrets the brokers read; `view` on the GVC with two locations or external access.
- **Web console** — the Artemis console on port 8161, published over HTTPS only with `publicAccess.enabled`.

## Prerequisites

Create every secret **before you install**, with hex passwords (no spaces, quotes or backslashes). Read one back with `cpln secret reveal NAME -o yaml`. If a secret is missing, the deployment waits with no log lines; `cpln workload get-deployments RELEASE-artemis --gvc GVC -o yaml` names it under `status.versions[].message`. If you create it after installing, the deployment recovers on its own within about 10 minutes; `cpln workload force-redeployment RELEASE-artemis --gvc GVC` skips the wait.

```bash
# Always: the broker admin (web console, management, clients)
cpln secret create-dictionary --name my-artemis-credentials \
  --entry username=admin --entry password="$(openssl rand -hex 24)"

# Two locations: the mirror's own login (its own username, not the admin's)
cpln secret create-dictionary --name my-artemis-mirror-credentials \
  --entry username=mirror --entry password="$(openssl rand -hex 24)"

# replication.enabled: the ZooKeeper login and the servers' shared password
cpln secret create-dictionary --name my-artemis-zookeeper-credentials \
  --entry username=artemis --entry password="$(openssl rand -hex 24)" \
  --entry quorumPassword="$(openssl rand -hex 24)"
```

**Set `locations` (and, with replication, `zookeeper.locations`) to your GVC's location.** A listed location the GVC does not have runs nothing, and the deployment message reads `maxScale is set to 0`.

## Configuration

```yaml
credentialsSecretName: my-artemis-credentials   # REQUIRED

locations:            # one entry: one broker (or the replication pairs); two: one broker (or one pair) each, mirrored
  - name: aws-us-east-1

applicationUsers: []  # per-application logins, limited to their addresses
#  - secretName: my-orders-producer   # dictionary secret: username, password
#    send: [orders.#]
#  - secretName: my-orders-worker
#    consume: [orders.#]

queues: []            # anycast queues created at start, e.g. [orders, invoices]

# set replication.enabled: true for zero-loss in-location failover and rolling upgrades without an outage
replication:
  enabled: false      # choose at install: it cannot be turned on or off later
  pairs: 1            # 1 to 4 in one location, exactly 1 with two; add pairs later, remove one only as in "Removing a pair"
zookeeper:            # used with replication only
  credentialsSecretName: my-artemis-zookeeper-credentials
  locations:
    - name: aws-us-east-1   # the same location(s) as `locations`; each runs its own ensemble
  replicas: 3         # per location: 3 (survives 1 server down) or 5 (survives 2)
  multiZone: false    # spread the ZooKeeper servers across zones; never turn it off once on

mirror:               # two locations only
  credentialsSecretName: ""   # REQUIRED with two locations, e.g. my-artemis-mirror-credentials
  mode: active-passive        # or active-active (consume each queue in one location only)
  primary: ""                 # active-passive: the serving location; "" = the first entry
  takeoverSeconds: 60
  catchUpTimeoutSeconds: 180
  sync: false                 # true: every send waits for the other location (see Important Notes)
  proxyImage: haproxy:3.2.28  # with replication: the mirror-proxy sidecar

multiZone: false      # spread the brokers across the location's zones; never turn it off once on

externalAccess:
  enabled: false      # needs the GVC's dedicated load balancer
  publicAddress: ""   # a domain you control, e.g. artemis.example.com
  inboundAllowCIDR: [0.0.0.0/0]

image: apache/artemis:2.57.0
resources: {cpu: 1000m, memory: 2Gi}   # Mi or Gi, at least 1Gi; the JVM heap is half of it
volumeset:
  capacity: 10        # GiB per broker, new volumes only; with replication size for about 3x your largest backlog
  autoscaling: {enabled: false, maxCapacity: 100, minFreePercentage: 10, scalingFactor: 1.2}   # grows volumes as they fill
  snapshots: {schedule: "0 3 * * *", retentionDuration: 7d}
internalAccess: {type: same-gvc, workloads: []}   # same-gvc, same-org or workload-list
publicAccess: {enabled: false}  # publishes the web console only; not with replication
```

Application user patterns are words separated by dots: `*` matches one word and `#` any number. An application user may create the queues it uses (with `consume`, also durable topic subscriptions) and is refused everything else, including the web console.

## Connecting

Log in with an application user's secret, or the admin's. `RELEASE`, `GVC` and `LOCATION` are your release, GVC and location.

| What | Address |
|---|---|
| Single broker, all protocols | `RELEASE-artemis.GVC.cpln.local:61616` (AMQP also `:5672`, STOMP `:61613`, MQTT `:1883`) |
| Replication, AMQP (qpid-jms) | `failover:(amqp://replica-0.RELEASE-artemis.LOCATION.GVC.cpln.local:61616,amqp://replica-1.…:61616,…)?failover.maxReconnectAttempts=-1` listing every broker |
| Replication, Core | `tcp://replica-N.RELEASE-artemis.LOCATION.GVC.cpln.local:61616`, the serving broker only; Core clients do not fail over across a pair, so use the AMQP URL above for failover |
| Two locations | `failover:(amqp://replica-0.RELEASE-artemis.LOCATION_A.GVC.cpln.local:61616,amqp://replica-0.RELEASE-artemis.LOCATION_B.GVC.cpln.local:61616)?failover.maxReconnectAttempts=-1`, primary first (active-active: the client's own location first) |
| Two locations with replication | the same, listing `replica-0` and `replica-1` of both locations (primary's first), with `&failover.amqpOpenServerListAction=IGNORE` added, which keeps the client on the URLs you gave it |
| External access | `amqps://RELEASE-artemis-N-LOCATION.PUBLIC_ADDRESS:61616` (one hostname per broker; `PUBLIC_ADDRESS` itself serves no TLS) |
| Web console (private) | `cpln port-forward RELEASE-artemis 8161:8161 --gvc GVC`, then `http://localhost:8161/console`; with replication add `--replica RELEASE-artemis-N` for the serving broker |
| Web console (public) | `status.canonicalEndpoint` from `cpln workload get RELEASE-artemis --gvc GVC -o yaml` |

With replication, **do not connect to `RELEASE-artemis.GVC.cpln.local`**: it also reaches the backups, which refuse clients. Port 61617 carries the mirror; do not point clients at it.

Clients do not fail back: one that connected to the other location (for example because it started before its own brokers were ready) stays there until it reconnects. Other AMQP 1.0 libraries (rhea, qpid-proton) take the same list as their reconnect hosts, own location's brokers first. List queues on a serving broker (a backup refuses the connection); delete one with `queue delete --name QUEUE --removeConsumers` and the same options:

```bash
cpln workload exec RELEASE-artemis --gvc GVC --location LOCATION --replica RELEASE-artemis-0 --container artemis -- \
  bash -c '/opt/artemis/bin/artemis queue stat --url tcp://127.0.0.1:61616 --user "$ARTEMIS_USER" --password "$ARTEMIS_PASSWORD" --silent'
```

### Topics across two locations

The mirror copies durable queues only. A non-durable topic subscription is not copied, so each location's subscribers see only that location's messages, with no error. For publish-subscribe across locations (rhea example below):

- Send to the address with the AMQP `topic` capability (without it the address is anycast).
- Subscribe **durably** under a stable name that includes the location, such as container id `app-LOCATION-REPLICA` from a `stateful` workload (its replica names are stable). The subscription queue is `CONTAINER_ID.LINK_NAME`; the location keeps each one consumed in one location only.
- A random container id leaves a subscription queue behind at every restart, collecting every message. Find them in the web console (Queues) or with `queue stat` above, and delete them in one location: the mirror deletes them in the other.

```js
const c = rhea.create_container({ id: `app-${LOCATION}-${REPLICA}` }).connect({ host, port: 61616, username, password });
c.open_sender({ target: { address: 'chat', capabilities: ['topic'] } });
c.open_receiver({ name: 'sub', source: { address: 'chat', capabilities: ['topic'], durable: 2, expiry_policy: 'never' } });
```

### External access

1. Enable the GVC's dedicated load balancer (Configure domain → dedicated load balancing) and verify your domain's apex in Control Plane.
2. Install with `externalAccess.enabled: true` and `publicAddress`. The chart creates a domain resource with one hostname per broker; clients connect with TLS to those hostnames only.
3. At your DNS provider, create the two records the domain's status lists (`cpln domain get PUBLIC_ADDRESS -o json | jq '.status.dnsConfig'`): `PUBLIC_ADDRESS` CNAME `GVCALIAS.cpln.app` and `_acme-challenge.PUBLIC_ADDRESS` CNAME `_acme-challenge.cpln.app`.
4. Create one CNAME per broker, `RELEASE-artemis-N-LOCATION.PUBLIC_ADDRESS`, pointing at **its own location's** endpoint, `RELEASE-artemis-GVCALIAS.LOCATION.controlplane.us`. Do not point brokers at `GVCALIAS.cpln.app`: that name routes to one location's load balancer, and the other location's brokers then reset at TLS. Print the targets:

   ```bash
   W=$(cpln workload get RELEASE-artemis --gvc GVC -o json | jq -r '.status.canonicalEndpoint | ltrimstr("https://") | split(".")[0]')
   for L in LOCATION_1 LOCATION_2; do echo "RELEASE-artemis-N-$L.PUBLIC_ADDRESS -> $W.$L.controlplane.us"; done
   ```

External access opens the workload's firewall to `inboundAllowCIDR`, so the web console at the canonical endpoint is reachable from those ranges too (login required). For a few minutes after enabling the load balancer or changing `inboundAllowCIDR`, it can answer 421 or 403. Uninstall deletes the domain resource; your DNS records stay.

### Removing a pair

Two locations need exactly one pair, so remove pairs before adding a second location. The wizard refuses fewer pairs, because the last pair's messages would be stranded on its volumes. To remove pair `p` (always the highest), stop sending to it, let its consumers drain its queues (web console of its serving broker), then `cpln helm upgrade` with `replication.pairs` one lower. Its volumes are kept; delete them before adding the pair back if they still hold messages you no longer want.

### Rotating the admin password (replication)

The brokers of a release log in to each other with the admin credentials, so during a rollout a restarted broker with the new password cannot reach a broker still on the old one, and the rollout stops. To rotate:

1. Update the password in the admin secret, then run `cpln workload force-redeployment RELEASE-artemis --gvc GVC`.
2. When the rollout stops (a restarted replica logs `AMQ224058` and is not ready), stop the replica still on the old password, usually `RELEASE-artemis-0`: `cpln workload replica stop RELEASE-artemis --replica-name RELEASE-artemis-0 --location LOCATION --gvc GVC`. It starts again with the new password and the brokers re-sync.
3. Check that the new password logs in and the old one is refused.

With two locations, while they hold different passwords a standby broker logs `WARN: ... different admin passwords` and keeps its current role (no takeover, no failback) until every broker runs the new password.

Stored messages are kept.

### Moving from ha.enabled

1.x's shared-volume primary and backup (`ha.enabled`) was removed in 2.0.0, and an upgrade of such a release is refused. Keep it on 1.x, or install 2.0.0 as a **new** release with `replication.enabled: true`, move producers to it, let consumers drain the old release, then uninstall it.

## Important Notes

- **Fixed at install, or one-way:** `replication.enabled` cannot be turned on or off (a broker started on the other layout stops with a `FATAL` naming the volume; set the value back); `replication.pairs` only grows (see "Removing a pair"); never turn `multiZone` or `zookeeper.multiZone` off once on (the wizard refuses it: the servers would move away from the zones that hold their volumes). Control Plane offers no command that lists which locations support zones: ask support before turning them on. In a location without them the deployment does not start and reports `Workload is misconfigured (multizone enabled in an incompatible cluster)`; on a first install, uninstall and install again with them off.
- **Upgrades:** single and mirrored brokers restart at the same time, so clients are refused until they are back. With replication the brokers restart one at a time and each serving broker hands its clients to its backup, waiting up to 45 s first for a backup still copying its journal. Changing `replication.pairs` restarts every broker in turn (and the ZooKeeper servers), so clients are briefly interrupted. A two-location 1.x release needs the mirror secret created and `mirror.credentialsSecretName` set in the same upgrade.
- **ZooKeeper:** a broker waits for the ensemble at start (logging `waiting for ZooKeeper quorum`, normal on a first install) and stops after 300 s without it. A serving broker that loses the ZooKeeper majority stops serving rather than risk two brokers of a pair serving, and its pair resumes when the majority is back. A change that restarts the ZooKeeper servers (a `zookeeper` setting, rotating `quorumPassword`, a ZooKeeper upgrade) makes each pair's serving broker hand over to its backup; acknowledged messages are kept and clients on the AMQP `failover:` URL reconnect on their own. Each broker also keeps up to two copies of an older journal after it re-syncs; size `volumeset.capacity` for them.
- **A message sent to an address with no queue is dropped.** List queues under `queues`, or let clients create them. Removing a name from `queues` leaves the queue and its messages in place.
- **Secrets and volumes:** the brokers apply secrets on every start, so after rotating one run `cpln workload force-redeployment RELEASE-artemis --gvc GVC` (with replication, follow "Rotating the admin password" below); rotate the admin password and keep the username (a new username adds a second admin). Changing `volumeset.capacity` does not resize an existing volume: set `volumeset.autoscaling.enabled: true` to grow volumes as they fill, or grow one with `cpln volumeset expand RELEASE-artemis-vs --gvc GVC --location LOCATION --volume-index 0 --new-size 20`.
- **Two locations:** a broker (with replication, a pair) that starts cold refuses clients until it has caught up from the other location, or until `mirror.catchUpTimeoutSeconds`; with replication a backup taking over within its pair opens at once. The mirror is asynchronous and delivery is at least once, so consumers must tolerate a redelivered message; while one location is down, the other broker's volume grows with the messages it keeps for it. Adding a second location later does not copy existing messages: make the installed location the primary. If a location is lost for good, upgrade with only the survivor; before adding one back, delete its old volume (`cpln volumeset volume delete RELEASE-artemis-vs --location LOCATION --volume-index 0 --gvc GVC`) and set `mirror.primary` to the survivor. With replication, the removed location's pair and ZooKeeper servers stop; before adding it back, delete its broker volumes (`--volume-index 0` and `1`) and its `RELEASE-zookeeper-vs` volumes.
- **Adding a second location to a replication release:** create the mirror secret, set `mirror.credentialsSecretName`, both `locations` and both `zookeeper.locations` (and `mirror.primary` to the installed location) in one upgrade. The installed location's ZooKeeper servers restart, so its pair stops serving once and refuses clients until it has caught up from the other location, at most `mirror.catchUpTimeoutSeconds` after its brokers are back; with active-passive the new location may open meanwhile and hand back afterwards. No message is lost.
- **Synchronous mirror (`mirror.sync: true`):** a send (and a transaction commit) returns only once the other location holds the message, so losing a location loses no confirmed send; each send takes one round trip between the locations longer. While the other location is unreachable, **sends block in both locations**, including after an active-passive takeover. To write again without it, set `mirror.sync: false` and `cpln helm upgrade`: held sends complete once the brokers restart.

## Links

- [Apache Artemis documentation](https://artemis.apache.org/components/artemis/documentation/latest/)
- [High availability and failover](https://artemis.apache.org/components/artemis/documentation/latest/ha.html)
- [Broker connections and mirroring](https://artemis.apache.org/components/artemis/documentation/latest/amqp-broker-connections.html)
- [Qpid JMS failover configuration](https://qpid.apache.org/releases/qpid-jms-2.7.0/docs/index.html#failover-configuration-options)
- [apache/artemis on Docker Hub](https://hub.docker.com/r/apache/artemis)
