# Apache ZooKeeper

Apache ZooKeeper is a coordination service for distributed applications: configuration storage, leader election, distributed locks, service discovery and group membership, kept consistent by a quorum of servers. This template runs either an independent ensemble of 3 or 5 servers in each location (`perLocation`) or one ensemble spread across 3, 5 or 7 locations with one server in each (`global`). Clients and servers authenticate with SASL.

## Architecture

- **Workload** — a `stateful` workload running the official `zookeeper` image. Every server has a stable address, `replica-N.RELEASE-zookeeper.LOCATION.GVC.cpln.local`, which the servers use to find each other and clients use to connect.
- **`perLocation` (default)** — each location runs its own ensemble of `replicas` servers. Ensembles in different locations share nothing: a znode written in one location does not exist in another. With `locations: []` every GVC location runs an ensemble; list locations to run only in those.
- **`global`** — one server in each listed location, together forming one ensemble that survives the loss of a minority of locations (1 of 3, 2 of 5, 3 of 7). Every write is confirmed by a majority of locations, so it takes at least one cross-region round trip.
- **Volume set** — one volume per server at `/data`, holding snapshots and the transaction log, with daily volume snapshots.
- **Authentication** — clients must log in with the `username` and `password` from your credentials secret (SASL DIGEST-MD5; unauthenticated sessions are closed). Servers authenticate to each other with `quorumPassword`.
- **Identity + policies** — `reveal` on exactly your credentials secret; with `global`, also `view` on the install GVC, so each server can check at start that every listed location exists.
- **Network** — internal only: ports 2181 (clients), 2888 and 3888 (servers). Nothing is published to the internet, and the servers make no outbound internet connections.

## Prerequisites

**A `dictionary` secret with the login and the server-to-server password.** Create it **before you install**, with hex passwords (no spaces, quotes or backslashes):

```bash
cpln secret create-dictionary \
  --name my-zookeeper-credentials \
  --entry username=app \
  --entry password="$(openssl rand -hex 24)" \
  --entry quorumPassword="$(openssl rand -hex 24)"
```

Read it back with `cpln secret reveal my-zookeeper-credentials -o yaml`.

**For `global`, a GVC with at least 3 locations.** List 3, 5 or 7 of them in `locations`. A server whose GVC is missing a listed location stops at its first start with `FATAL: listed locations are not in GVC '…'`.

## Configuration

### Credentials

```yaml
credentialsSecretName: my-zookeeper-credentials
```

### Ensemble

```yaml
# Choose at install: topology, replicas and locations cannot be changed on a running release.
topology: perLocation  # perLocation: an independent ensemble in each location; global: one ensemble across locations
replicas: 3            # perLocation only: servers per location, 3 (survives 1 down) or 5 (survives 2)
locations: []          # perLocation: [] runs in every GVC location, or list the ones to use
                       # global: REQUIRED, 3, 5 or 7 locations of your GVC, one server each, in a fixed order
#  - name: aws-us-east-1
multiZone: false       # spread each location's servers across its availability zones; check every location supports it first; NEVER turn it off once on
```

**`multiZone`** (off by default) spreads each location's servers and their volumes across that location's availability zones, so one zone failing takes down at most a minority of a location's ensemble. Not every Control Plane location supports it yet: before turning it on, check that every location the release runs in does. In a location without support, the deployment does not start and reports `Workload is misconfigured (multizone enabled in an incompatible cluster)`. Turn it on at install, or at any later upgrade. **Never turn it off once it has been on**: each server's volume stays in the zone it was created in, and with `multiZone: false` a server whose volume is in another zone cannot be scheduled and stays `initializing`. `cpln helm upgrade` does not reuse earlier values, so keep `multiZone: true` in your values file on every upgrade. If it was turned off, upgrade again with `multiZone: true`, then run `cpln workload force-redeployment RELEASE-zookeeper --gvc GVC`.

For one ensemble across three regions:

```yaml
topology: global
locations:
  - name: aws-us-east-1
  - name: aws-us-east-2
  - name: aws-us-west-2
```

### Image and resources

```yaml
image: zookeeper:3.9.7  # official image; the start script drops to the image's zookeeper user (uid 1000)

resources:
  cpu: 500m
  memory: 1Gi  # per server, Mi or Gi, at least 512Mi; the JVM heap is half of this
```

### Storage

```yaml
volumeset:
  capacity: 10              # GiB per server (minimum 10)
  snapshots:
    schedule: "0 3 * * *"   # daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d   # how long each snapshot is kept
```

### Network access

```yaml
internalAccess:
  type: same-gvc  # options: same-gvc, same-org, workload-list
  workloads: []   # workload-list only: //gvc/GVC_NAME/workload/NAME — the ensemble itself is added automatically
```

The access rule covers every port; this release's servers can always reach each other.

## Connecting

Clients log in with SASL DIGEST-MD5 using the secret's `username` and `password`, through a JAAS `Client` section:

```text
Client {
  org.apache.zookeeper.server.auth.DigestLoginModule required
  username="app"
  password="PASSWORD";
};
```

Pass it to a Java client with `-Djava.security.auth.login.config=/path/to/jaas.conf -Dzookeeper.fips-mode=false` (ZooKeeper 3.9 clients disable DIGEST-MD5 unless FIPS mode is off). `RELEASE` is your release name, `GVC` your GVC and `LOCATION` a location running servers.

| What | Connect string |
|---|---|
| `perLocation`, 3 servers | `replica-0.RELEASE-zookeeper.LOCATION.GVC.cpln.local:2181,replica-1.RELEASE-zookeeper.LOCATION.GVC.cpln.local:2181,replica-2.RELEASE-zookeeper.LOCATION.GVC.cpln.local:2181` |
| `global` | `replica-0.RELEASE-zookeeper.LOCATION_1.GVC.cpln.local:2181,…` — one entry per listed location |
| One application's subtree | append a chroot: `…:2181/myapp` |
| Shell inside a server | `cpln workload exec RELEASE-zookeeper --gvc GVC --location LOCATION --container zookeeper --stdin --tty -- zkCli.sh -server 127.0.0.1:2181` |

Each server logs the exact connect string for its location at start (`clients connect with: …`). In `perLocation`, point each client at its own location's servers. Never use the workload address `RELEASE-zookeeper.GVC.cpln.local`: it can route a client to another location's separate ensemble, where its data does not exist.

The shell inside a server is already logged in. Check a server's role with `echo srvr | nc 127.0.0.1 2181` (`Mode: leader` or `Mode: follower`); a server that answers `This ZooKeeper instance is not currently serving requests` is not in a quorum.

## Important Notes

- **Create the credentials secret first.** Without it the deployment waits and `cpln logs` is empty; `cpln workload get-deployments RELEASE-zookeeper --gvc GVC -o yaml` shows the missing secret in `status.versions[].message`. After creating the secret, run `cpln workload force-redeployment RELEASE-zookeeper --gvc GVC`.
- **`topology`, `replicas` and `locations` are fixed at install; changing them is not supported.** The servers' list of ensemble members comes from them, and running servers do not change membership safely. Only one change is refused at start: in `global`, reordering `locations` changes a server's id, and that server stops with `FATAL: /data/myid is …`. Any other change is not stopped, so do not make it: install a new release and move your data instead.
- **Never turn `multiZone` off once it has been on** — servers whose volumes are in another zone stop scheduling. Keep `multiZone: true` on every `helm upgrade`; see [Ensemble](#ensemble).
- **Ready does not mean in quorum.** A server reports ready as soon as it answers on port 2181; check `srvr` as above before relying on a fresh ensemble.
- **In `global`, an upgrade that changes the workload restarts every location's server at the same time**, so the ensemble is unavailable until a majority is back. In `perLocation`, servers in a location are replaced one at a time.
- **SASL authenticates; it does not authorize.** Any client with the login can read and change every znode. Set ACLs on your znodes (`setAcl /path sasl:app:cdrwa`) for per-application restrictions.
- **Rotating `username` or `password`:** update the secret, then run `cpln workload force-redeployment RELEASE-zookeeper --gvc GVC`; servers read it only at start. **Rotating `quorumPassword`** uses the same two steps, but expect an outage partway through: servers restart one at a time, and servers on the old and new passwords cannot form an ensemble together, so the ensemble stops serving until a majority runs on the new password. Writes that were acknowledged are kept. Do not use `cpln workload stop` and `start` for this: they replace the chart's per-location server counts.
- **Restoring from a volume snapshot is manual:** every server of an ensemble must be restored from snapshots taken at the same time.
- **Changing `volumeset.capacity` does not resize an existing volume**; it only sizes new ones. Grow a live volume with `cpln volumeset expand RELEASE-zookeeper-vs --gvc GVC --location LOCATION --volume-index 0 --new-size 20`.

## Links

- [ZooKeeper documentation](https://zookeeper.apache.org/doc/current/zookeeperOver.html)
- [Administrator's guide](https://zookeeper.apache.org/doc/current/zookeeperAdmin.html)
- [Programmer's guide (ACLs, sessions, watches)](https://zookeeper.apache.org/doc/current/zookeeperProgrammers.html)
- [ZooKeeper CLI](https://zookeeper.apache.org/doc/current/zookeeperCLI.html)
- [Official Docker image](https://hub.docker.com/_/zookeeper)
