# CDC Pipeline

> **Upgrading from 2.x:** the database members and etcd stop accepting connections from outside the release,
> and Patroni's REST API needs a password for changes — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** the database upgrades in place and keeps PostgreSQL 17 (new clusters run 18); no
> pin is needed — see [Upgrading from 1.x](#upgrading-from-1x).

A complete change data capture pipeline in one install: a highly available PostgreSQL cluster as the
source, Apache Kafka as the transport, and Debezium Server streaming every insert, update and delete
from the database into Kafka topics.

## Architecture

An umbrella chart. It deploys and wires together three existing templates rather than reimplementing them;
each component's own README is the reference for its knobs, storage and backups:

- **`postgres-highly-available`** (4.0.0) — the CDC source: three Patroni-managed PostgreSQL 18 members with
  `wal_level = logical`, etcd, and an HAProxy endpoint that always reaches the leader. A cluster created by
  1.x keeps PostgreSQL 17. The members and etcd accept connections only from the release's own database
  workloads; everything else, Debezium included, connects through HAProxy.
- **`kafka`** (5.0.0) — the transport: a three-broker KRaft cluster with SASL users, the `debezium` user among
  its super users, and a client workload. Its SASL passwords come from the credentials secret. Broker JMX
  answers only inside each broker, for the JMX exporter. Kafbat UI is available but off (optional).
- **`debezium-server`** — the connector: reads the replication stream through HAProxy and writes each
  change to the topic `<serverName>.<schema>.<table>`. Its offsets live on a volume set.

The chart itself creates one policy, letting the Kafka brokers read the credentials secret, and checks the
components' values against each other at render.

## Prerequisites

**One `dictionary` secret must exist BEFORE you install.** PostgreSQL initializes with it, the Kafka brokers
take their SASL passwords from it, and Debezium connects with it, so it holds eight keys:

```bash
DB_PASSWORD="$(openssl rand -hex 24)"
cpln secret create-dictionary --name RELEASE_NAME-cdc-credentials \
  --entry username=cdc_user \
  --entry password="$DB_PASSWORD" \
  --entry sourcePassword="$DB_PASSWORD" \
  --entry database=cdcdb \
  --entry kafkaSaslPassword="$(openssl rand -hex 24)" \
  --entry kafkaAdminPassword="$(openssl rand -hex 24)" \
  --entry kafkaInterBrokerPassword="$(openssl rand -hex 24)" \
  --entry kafkaControllerPassword="$(openssl rand -hex 24)"
```

- `sourcePassword` must equal `password` (Debezium reads that key), and `username`/`database` must equal
  `debezium-server.source.database.user`/`.name`. `database` is used unquoted, so keep it to lowercase
  letters, digits and underscores.
- `kafkaSaslPassword` is the password of Kafka's `debezium` user, on the broker side and in Debezium alike.
  `kafkaAdminPassword` is the Kafka `admin` user's; the other two secure the brokers' own connections. Keep
  the Kafka passwords to letters and digits, as generated above: they are placed inside Kafka's login
  configuration, where a `"` or `;` breaks it.
- The secret's name appears in six values: `postgres-highly-available.config.credentialsSecretName`,
  `debezium-server.credentialsSecretName` and the four `kafka.kafka.env` entries (see Kafka below). **All six
  must name the same secret**; the chart refuses anything else. Secret names are org-wide, so give each
  release its own, and do not use `RELEASE_NAME-debezium-credentials`, which Debezium creates itself.

**If the secret does not exist at install time, the deployment wedges silently.** `cpln logs` returns zero
lines — the containers never start. The only diagnostic is `status.versions[].message` in
`cpln workload get-deployments RELEASE_NAME-postgres-ha --gvc GVC_NAME -o yaml` (and `RELEASE_NAME-cluster`,
`RELEASE_NAME-debezium`);
plain `cpln workload get` has no `versions` key. Create the secret and it recovers on its own, but it can take
up to about 12 minutes to serve again — poll rather than giving up — or skip the wait with
`cpln workload force-redeployment`.

## Configuration

### Credentials

```yaml
postgres-highly-available:
  walLevel: logical # Debezium's pgoutput decoding needs it; the chart refuses anything else
  config:
    credentialsSecretName: my-cdc-pipeline-credentials # REQUIRED prerequisite secret, must exist BEFORE install
debezium-server:
  credentialsSecretName: my-cdc-pipeline-credentials # the SAME secret
kafka:
  kafka:
    env: # the SAME secret again, in all four entries; keep the variable names and keys
      - name: CDC_KAFKA_ADMIN_PASSWORD
        value: cpln://secret/my-cdc-pipeline-credentials.kafkaAdminPassword
      - name: CDC_KAFKA_DEBEZIUM_PASSWORD
        value: cpln://secret/my-cdc-pipeline-credentials.kafkaSaslPassword
      - name: CDC_KAFKA_INTER_BROKER_PASSWORD
        value: cpln://secret/my-cdc-pipeline-credentials.kafkaInterBrokerPassword
      - name: CDC_KAFKA_CONTROLLER_PASSWORD
        value: cpln://secret/my-cdc-pipeline-credentials.kafkaControllerPassword
```

### PostgreSQL highly available

```yaml
postgres-highly-available:
  replicas: 3
  resources: { minCpu: 500m, minMemory: 1Gi, maxCpu: 1, maxMemory: 2Gi }
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters; a 1.x cluster keeps 17; tags 0.1-0.7 are refused
  volumeset:
    capacity: 10 # GiB per member; a quarter of it caps the WAL a replication slot may hold back
    snapshots:
      schedule: "0 3 * * *" # snapshots of every member's volume, daily at 3am UTC; "" turns them off
  proxy:
    enabled: true # Debezium connects through the HAProxy leader endpoint; keep it on
  backup:
    enabled: false # logical dumps or WAL-G; see the postgres-highly-available README
```

### Kafka

Every Kafka password is a `${env:VAR}` reference, never the password: the broker resolves it from one of
the `CDC_KAFKA_*` variables above (Kafka's `EnvVarConfigProvider`). The chart refuses a plain password.

```yaml
kafka:
  kafka:
    replicas: 3
    listeners:
      client:
        sasl:
          admin: { username: admin, password: "${env:CDC_KAFKA_ADMIN_PASSWORD}" } # the secret's kafkaAdminPassword
          users: "debezium"
          passwords: "${env:CDC_KAFKA_DEBEZIUM_PASSWORD}" # the secret's kafkaSaslPassword
    acl:
      superUsers: "User:admin;User:debezium" # keep User:debezium: the chart cannot grant ACLs
      allowEveryoneIfNoAclFound: false
    secrets:
      kraft_cluster_id: "change-me-cdc-pipeline-kraft-cluster-id" # set to `kafka-storage.sh random-uuid` output; fixed after first start
      inter_broker_password: "${env:CDC_KAFKA_INTER_BROKER_PASSWORD}" # the secret's kafkaInterBrokerPassword
      controller_password: "${env:CDC_KAFKA_CONTROLLER_PASSWORD}" # the secret's kafkaControllerPassword
    extra_configurations:
      config.providers: env # keep both provider lines: they resolve the references
      config.providers.env.class: org.apache.kafka.common.config.provider.EnvVarConfigProvider
  kafka_orchestrator: false # keep off: needs the admin password as a plain value
  kafka_exporter: false # keep off: needs the admin password as a plain value
  kafbat_ui:
    enabled: false # see Kafbat UI below
```

To add another Kafka user, put its password in the credentials secret under a new key, add a `kafka.kafka.env`
entry reading it (`cpln://secret/SECRET_NAME.NEW_KEY`), and append the user and `${env:THAT_VARIABLE}` to
`users` and `passwords`.

### Debezium Server

```yaml
debezium-server:
  source:
    database:
      name: cdcdb # = the secret's database
      user: cdc_user # = the secret's username
    serverName: "dbserver1" # topic prefix: events go to dbserver1.<schema>.<table>
    tableIncludeList: "" # e.g. "public.orders,public.customers"; empty captures every table
    postgres:
      slotName: "debezium"
      slotFailover: true # replicas keep a synchronized copy, so the slot survives a database switchover
      heartbeatIntervalMs: 5000 # keeps a quiet database's slot advancing so it does not hold WAL back
  sink:
    kafka:
      saslUsername: "debezium" # must be a client-listener user and a Kafka super user
  volumeset:
    capacity: 10 # offsets; deleting it makes the connector snapshot every table again
    snapshots:
      schedule: "0 3 * * *" # snapshots of the offsets volume, daily at 3am UTC; at most hourly; "" turns them off
      retentionDuration: 7d # how long each snapshot is kept
```

### Kafbat UI (optional)

Off by default: it mounts a Kafbat configuration file from an opaque secret you create first, and it is
public when on. Write the config (see the kafka README's example, with
`bootstrapServers: RELEASE_NAME-cluster.GVC_NAME.cpln.local:9092` and the Kafka admin user; the admin
password is the credentials secret's `kafkaAdminPassword`, from `cpln secret reveal SECRET_NAME -o yaml`), then:

```bash
cpln secret create-opaque --name RELEASE_NAME-kafbat-ui-config --encoding plain -f kafbat-config.yaml
```

```yaml
kafka:
  kafbat_ui:
    enabled: true
    configuration_secret: RELEASE_NAME-kafbat-ui-config
    firewall:
      external_inboundAllowCIDR: "203.0.113.0/24" # default 0.0.0.0/0 is the whole internet
```

Keep the login (`auth:`) of the kafka README's example in the configuration file while the UI is reachable
from the internet: without it, anyone who finds the address can read and write every topic.

## Connecting

| What | Where | Credentials |
|---|---|---|
| Change events | Kafka topics `<serverName>.<schema>.<table>` at `RELEASE_NAME-cluster.GVC_NAME.cpln.local:9092` (SASL_PLAINTEXT, PLAIN) | `admin` with the secret's `kafkaAdminPassword`, or another user of `kafka.kafka.listeners.client.sasl` |
| Source database | `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` | `username`/`password`/`database` of the credentials secret |

## Upgrading from 2.x

3.0.0 moves the database to `postgres-highly-available` 4.0.0 and Kafka to `kafka` 5.0.0, which close parts
of the pipeline that were open to every workload in the GVC. No new secret or value is needed, the data,
credentials and connection endpoints are unchanged, and Debezium keeps streaming. What changes:

- **The database members and etcd accept connections only from the release's own database workloads**
  (the members, HAProxy and, when on, PgBouncer and the logical backup). Anything else that connected to a
  member directly (`replica-N.RELEASE_NAME-postgres-ha…:5432`, for example to read from a replica) or to
  etcd stops working: point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you
  upgrade. Debezium already connects through HAProxy. `postgres-highly-available.internal_access` now
  governs only HAProxy (and PgBouncer), and `postgres-highly-available.etcd.internal_access` is set by the
  chart; a value you set there is ignored. A firewall change takes from about 30 seconds to 10 minutes to
  apply everywhere.
- **Patroni's REST API on port 8008 needs basic auth for every change** (user `patroni`, the `password` key
  of the credentials secret): switchover, restart, reinitialize and configuration changes. Reads such as
  `/cluster` stay open. Inside a member, `patronictl -c /tmp/patroni_config.yml` uses those credentials for
  you; the commands in this README use it.
- **The brokers' JMX port 5557 answers only inside each broker.** The JMX exporter's metrics on 5556 are
  unchanged; an external JMX tool on 5557 stops working.
- **The upgrade restarts the database members and the Kafka brokers, one after another.** Writes pause
  briefly while the database leader changes; Debezium reconnects and resumes from its failover replication
  slot, so changes around the leader change can be delivered twice. Debezium retries while a broker
  restarts.

The Kafka chart's new refusal of its own published example passwords does not apply to this template: its
Kafka passwords are references to your credentials secret, never values.

## Upgrading from 1.x

2.0.0 moves the database to the `postgres-highly-available` 3.1.0 template. New clusters run PostgreSQL 18;
an existing cluster keeps PostgreSQL 17 in place, because the new image
(`controlplanecorporation/patroni-postgres:0.9`) bundles PostgreSQL 14 to 18 and each member runs the version
of its data directory. The upgrade needs no pin. What changes:

- The database members restart one after another onto the new image (and the latest 17 minor release), so
  writes pause briefly while the leader changes. Debezium reconnects and resumes from its failover replication
  slot, which every replica holds a synchronized copy of; changes around the leader change can be delivered
  twice. Kafka and Debezium are not redeployed.
- If your values set `postgres-highly-available.image`, use the `0.9` tag (`0.8` also keeps a 17 cluster
  running); tags `0.1` to `0.7` are refused at render.
- With backups on, the default logical backup image moves to `postgres-backup:18.2.0`, which backs up 17 and
  18 clusters. With AWS backups, the backup identity no longer attaches `cpln-connector`, which a backup does
  not need; your bucket IAM policy needs no change.

### Moving to PostgreSQL 18

PostgreSQL cannot change major version inside a running Patroni cluster, so the move is a copy into a new
release of this template: a whole new pipeline, with its own database, Kafka cluster and Debezium. The new
Debezium delivers every copied row to the new Kafka as an insert event, then streams changes as usual. The
change history already in the old Kafka topics stays there, so let your consumers finish reading it first.
What changes for your clients:

- **Endpoints:** the database is `NEW_RELEASE-postgres-ha-proxy.GVC_NAME.cpln.local:5432` and Kafka is
  `NEW_RELEASE-cluster.GVC_NAME.cpln.local:9092`. With Kafbat UI on, its configuration secret names the
  Kafka address, so create one for the new release.
- **Debezium's offsets and the replication slot are not copied:** the new Debezium creates its own slot.

1. **Install this version as a NEW release** in the same GVC with the same values as the old one, the same
   credentials secret (all six references) and its own `kafka.kafka.secrets.kraft_cluster_id`. Leave
   `postgres-highly-available.image` at the `0.9` default. With WAL-G backups, give the new release a different
   `backup.*.prefix`. Wait until `NEW_RELEASE-debezium` is ready.
2. **Stop the applications that write to the old database**, so nothing changes during the copy. Leave both
   Debezium workloads running: the old one delivers the last changes to the old Kafka, and the new one streams
   the copy as it arrives, so its slot holds back little WAL.
3. **Copy the database** from inside a new Patroni member, through both releases' HAProxy endpoints:

   ```bash
   cpln workload exec NEW_RELEASE-postgres-ha --gvc GVC_NAME --container patroni-postgres -- bash -c \
     'pg_dump -h OLD_RELEASE-postgres-ha-proxy.GVC_NAME.cpln.local -d "$APP_DATABASE" |
        psql -h NEW_RELEASE-postgres-ha-proxy.GVC_NAME.cpln.local -d "$APP_DATABASE" -q >/dev/null'
   ```

   `psql` reports that `debezium_heartbeat` and `dbz_publication` already exist, and a duplicate key in
   `debezium_heartbeat`: the new Debezium created them, and those lines are expected. Any other error means
   the copy is incomplete.
4. **Check the copy:** compare the row counts of your main tables on both releases, and check that the new
   Kafka has the events, for example in Kafbat UI or with `kafka-console-consumer.sh` from
   `NEW_RELEASE-client`.
5. **Point your applications and Kafka consumers at the new endpoints** and start the applications.
6. **Uninstall the old release** once you are satisfied. Uninstalling deletes its volumes (database, Kafka
   topics, Debezium offsets), so take a backup of the database first if you want one to fall back on.

## Upgrading from 1.1.1 or earlier

1.1.2 moves the database to `controlplanecorporation/patroni-postgres:0.8`, which carries pgvector 0.8.7
(CVE-2026-103484). The database members restart and nothing limits that rollout, so expect a brief
interruption of writes while the leader changes. The upgrade does not redeploy Debezium; it restarts once when the database leader changes
and resumes from its failover replication slot, so changes around the leader change may be delivered twice. Upgrade in a quiet window. Existing data needs nothing. If you pinned
`postgres-highly-available.image`, set it to the `0.9` tag (2.0.0's default): tags `0.1` to `0.7` are refused at render. The
pipeline does not use the `vector` extension; if you created it in your database, run
`ALTER EXTENSION vector UPDATE;` there, which only updates the version `\dx` reports.

## Upgrading from 1.0.4

1.0.4 never delivered change events (`wal_level` was `replica` and Debezium had no Kafka permissions), so
**a fresh install of 1.1.0 is the simplest path**: install it as a new release, move any data the database
holds, then uninstall the old release. To upgrade in place instead:

1. 1.0.4 created the database secret itself, and **this upgrade deletes it**; it also kept Kafka's passwords
   as values, which 1.1.0 reads from the secret instead. **Before upgrading**, create the new secret under a
   **new** name holding the values the database and the Kafka cluster run with today, not new ones — the
   running cluster keeps its passwords, and nothing changes on it:

   ```bash
   cpln secret reveal my-cdc-pipeline-db-credentials -o yaml   # database: username, password, database (postgres-highly-available.config.credentialsSecretName)
   cpln secret reveal RELEASE_NAME-secrets -o yaml             # Kafka: client-admin-password, inter-broker-password, controller-password
   cpln secret reveal RELEASE_NAME-debezium-credentials -o yaml # Debezium's Kafka password: kafka-sasl-password
   cpln secret create-dictionary --name RELEASE_NAME-cdc-credentials \
     --entry username=YOUR_CURRENT_USERNAME --entry password=YOUR_CURRENT_PASSWORD \
     --entry sourcePassword=YOUR_CURRENT_PASSWORD --entry database=YOUR_CURRENT_DATABASE \
     --entry kafkaSaslPassword=CURRENT_KAFKA_SASL_PASSWORD \
     --entry kafkaAdminPassword=CURRENT_CLIENT_ADMIN_PASSWORD \
     --entry kafkaInterBrokerPassword=CURRENT_INTER_BROKER_PASSWORD \
     --entry kafkaControllerPassword=CURRENT_CONTROLLER_PASSWORD
   ```

2. In your values, delete the `database:` block, `debezium-server.source.database.password` and
   `debezium-server.sink.kafka.saslPassword`; set both `credentialsSecretName` keys to the new name; and if
   you changed `kafka.kafka.acl.superUsers`, add `User:debezium`. Replace every Kafka password with its
   reference and add the `kafka.kafka.env` entries and provider lines exactly as in [Kafka](#kafka) and
   [Credentials](#credentials), naming the new secret; delete any `kafka.kafka_exporter` block (1.1.0 runs no
   Kafka exporter or health sidecar). The chart refuses the old keys and any plain Kafka password at render.
3. **Before upgrading**, switch the running cluster to `wal_level = logical` — 1.0.4 created it with
   `replica`, and 1.1.0's replicas refuse to start on a `replica` cluster, which stalls the upgrade. The same
   command tells Patroni to leave logical slots alone and removes the install-time password 1.0.4 stored in
   the cluster configuration (`"authentication":null`; without it this command prints that password back to
   you). Then restart the members in place, the replicas first and the leader last (`patronictl` does not
   work on 1.0.4's cluster, so this uses Patroni's API; `LOCATION` is your GVC's location):

   ```bash
   pgx() { cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --location LOCATION \
     --container patroni-postgres --replica "RELEASE_NAME-postgres-ha-$1" -- "${@:2}"; }
   pgx 0 curl -s -XPATCH -d '{"postgresql":{"parameters":{"wal_level":"logical"},"authentication":null},"ignore_slots":[{"type":"logical"}]}' localhost:8008/config
   # wait until every member shows "pending_restart": true; note which one is the "leader"
   pgx 0 curl -s localhost:8008/cluster
   # for each replica N, then the leader last:
   pgx N curl -s -XPOST -d '{"restart_pending": true}' localhost:8008/restart
   ```

   Run the `cluster` call again: every member should be `running` or `streaming` with no `pending_restart`.
4. Upgrade. The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so Debezium can
   briefly lose its database; it reconnects by itself. The Kafka brokers restart as well, now reading their
   passwords from the secret. The new version of a workload can also wait about
   10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret
   propagates; the previous version keeps serving meanwhile, and it clears by itself.
5. Confirm Debezium's slot is a failover slot: `pgx N psql -h 127.0.0.1 -d postgres -c "SELECT slot_name, failover FROM
   pg_replication_slots"` on the leader shows `failover = t`. If it shows `f` (1.0.4's Debezium created it), convert it
   with the `ALTER_REPLICATION_SLOT` command in the debezium-server README.

The bundled components move too: postgres-highly-available 2.5.0 → 2.8.0 (its README's notes on the
Patroni timeouts and the password stored in the cluster configuration apply), Kafka 4.0.1 → 4.3.0 (the
brokers roll, which also applies the new super user), and Kafbat UI keeps the setting your release runs with.

## Rotating the database password in HA mode

The HA database (`postgres-highly-available`) needs its own order. The replication role `repl` shares the password, and a member that restarts with the old password can be promoted to leader, which splits the cluster. Move the leader to member `-0` first, so it restarts last, after every other member already has the new password. `pgx` runs a command in one member (`LOCATION` is your GVC's location, `DB_USERNAME` the secret's `username`):

```bash
pgx() { cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --location LOCATION \
  --container patroni-postgres --replica "RELEASE_NAME-postgres-ha-$1" -- "${@:2}"; }
# 1. Find the leader (Role "Leader"); the other two must be "streaming" on the same TL (timeline)
pgx 0 patronictl -c /tmp/patroni_config.yml list
# 2. If the leader is not RELEASE_NAME-postgres-ha-0, move it there (N = current leader), then repeat step 1
pgx 0 patronictl -c /tmp/patroni_config.yml switchover RELEASE_NAME \
  --leader RELEASE_NAME-postgres-ha-N --candidate RELEASE_NAME-postgres-ha-0 --force
# 3-5. Back to back: change BOTH roles on -0, put the new password in the secret as BOTH password and sourcePassword, restart the members
pgx 0 psql -h 127.0.0.1 -d postgres -c "ALTER ROLE DB_USERNAME PASSWORD 'NEW_PASSWORD'; ALTER ROLE repl PASSWORD 'NEW_PASSWORD';"
cpln secret edit SECRET_NAME
cpln secret reveal SECRET_NAME -o yaml   # confirm password AND sourcePassword hold the new value BEFORE redeploying
cpln workload force-redeployment RELEASE_NAME-postgres-ha --gvc GVC_NAME
# 6. After ~5-7 minutes, confirm one leader and two "streaming" replicas on one timeline (repeat step 1).
#    -0 restarts last, so the leader moves once more, to another member.
# 7. Optional, for a release upgraded from 1.0.4 that skipped "authentication":null in its upgrade:
#    remove the install-time password Patroni kept in its cluster config
pgx 0 patronictl -c /tmp/patroni_config.yml edit-config RELEASE_NAME --force -s postgresql.authentication=null
```

The procedure moves the leader twice (step 2 and step 5). Debezium's replication slot is a failover slot that
every replica keeps a synchronized copy of, so it resumes on each new leader from where it stopped; changes
around a leader change can be delivered twice. The database drops connections for roughly 10–60 s at each
leader change. Debezium fails to authenticate from the `ALTER ROLE` until you have edited the secret: its
container then restarts by itself and reads the new `sourcePassword`, so it needs no redeploy of its own. If
it still logs `password authentication failed` a few minutes after the edit, run
`cpln workload force-redeployment RELEASE_NAME-debezium --gvc GVC_NAME`.

**Any `helm upgrade` after the secret has been edited restarts `RELEASE_NAME-postgres-ha`,
`RELEASE_NAME-cluster` and `RELEASE_NAME-debezium` again** (one more rolling restart of the database, with
its leader changes), even when no value changed, because they are rolled whenever the secret they read has
changed since the last upgrade. Plan the next upgrade into the same window. If a member stays `starting`, or `running` without `streaming` for several minutes, re-copy it from the leader. This copies the whole database, so it costs network traffic in proportion to its size:

```bash
pgx 0 patronictl -c /tmp/patroni_config.yml reinit RELEASE_NAME RELEASE_NAME-postgres-ha-N --force
```

## Rotating the Kafka passwords

All four Kafka passwords live only in the credentials secret, so a rotation is a secret edit and two
redeployments, with no `helm upgrade`. The brokers and Debezium keep the passwords they started with until
they restart, so run the steps back to back: a broker that restarts on its own in between comes back with
passwords its peers do not have yet.


```bash
cpln secret edit SECRET_NAME                    # 1. new values for any of kafkaSaslPassword, kafkaAdminPassword, kafkaInterBrokerPassword, kafkaControllerPassword
cpln secret reveal SECRET_NAME -o yaml          # 2. confirm the new values BEFORE redeploying
cpln workload force-redeployment RELEASE_NAME-cluster --gvc GVC_NAME    # 3. the brokers restart with the new passwords
cpln workload force-redeployment RELEASE_NAME-debezium --gvc GVC_NAME   # 4. only when kafkaSaslPassword changed; right after step 3
```

The brokers restart one at a time. When `kafkaInterBrokerPassword` or `kafkaControllerPassword` changed, a
restarted broker cannot rejoin the brokers still on the old passwords, so partway through the roll Kafka
refuses writes for several minutes until the last broker has restarted; rotate those two in a quiet window.
Debezium is refused from step 3 until step 4, then resumes from its replication slot, so nothing is lost and
events around the switch can be delivered twice. Any other client that logs in as `admin` or `debezium`
needs the new password too.

## Important Notes

- **Upgrading from 2.x cuts off direct connections to the database members and to etcd.** Move such clients to the HAProxy endpoint first (see [Upgrading from 2.x](#upgrading-from-2x)).
- **Patroni REST API changes need the credentials secret's password** (user `patroni`). Inside a member, `patronictl -c /tmp/patroni_config.yml` reads it from the configuration; with `curl`, pass it on stdin (`curl -K -`), never on the command line.
- **A release first installed with 1.0.x may still run the passwords 1.0.x shipped as defaults** (`change-me-cdc-pipeline-…`), if its upgrade copied them into the credentials secret. They are published, so change them: [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode) and [Rotating the Kafka passwords](#rotating-the-kafka-passwords).
- **Upgrading from 2.0.0 or earlier turns on daily snapshots of the etcd volumes** of its highly available database, kept 7 days; its database volumes already snapshot daily. Set `postgres-highly-available.etcd.volumeset.snapshots.schedule: ""` to keep them off.
- **Never turn `postgres-highly-available.multiZone`, `postgres-highly-available.etcd.multiZone` or `kafka.kafka.multiZone` off once it has been on.** Each replica's volume stays in the zone it was created in, so with multi-zone off a replica whose volume is in another zone cannot be scheduled and the rollout stops at it. Turning one on later is safe. `cpln helm upgrade` does not reuse earlier values, so keep the setting in your values file on every upgrade. To recover, upgrade again with it on, then force a redeployment of the affected workload.
- **Rotating the database password in HA mode needs a leader switchover first** — follow [Rotating the database password in HA mode](#rotating-the-database-password-in-ha-mode). A plain redeploy can promote a member still holding the old password and split the cluster.
- **Rotating a Kafka password needs both redeployments** — edit the secret, then redeploy `RELEASE_NAME-cluster` and `RELEASE_NAME-debezium` as in [Rotating the Kafka passwords](#rotating-the-kafka-passwords), straight after the edit.
- **This template runs no Kafka exporter, health sidecar or REST Proxy** (`kafka.kafka_exporter`, `kafka.kafka_orchestrator` stay `false`, `kafka.kafka_rest_proxy.enabled` stays `false`); broker metrics come from the JMX exporter. Kafka Connect (`kafka.kafka_connectors`) is refused at render: its worker login and plugin configs take credentials inline, and Debezium Server is this pipeline's connector — install the `kafka` template on its own to run Kafka Connect.
- **A replication slot is left behind when the connector is removed.** PostgreSQL retains WAL for it until `max_slot_wal_keep_size` (a quarter of the volume) invalidates it; drop it explicitly (`SELECT pg_drop_replication_slot('debezium');`).
- **A 1.x database stays on PostgreSQL 17 after the upgrade; new clusters run 18.** Moving to 18 is a copy into a new release — see [Moving to PostgreSQL 18](#moving-to-postgresql-18).
- **Debezium's replication slot follows a database switchover.** It is a PostgreSQL 17+ failover slot (`debezium-server.source.postgres.slotFailover`), so every replica holds a synchronized copy and Debezium resumes on the new leader; changes around a leader change can be delivered twice, so consumers must tolerate duplicates.
- **Dependency versions are pinned in `Chart.yaml`** and move only with a new version of this template.
- **The database and Debezium offsets volumes are snapshotted daily at 03:00 UTC** and each snapshot is kept seven days (`postgres-highly-available.volumeset.snapshots`, `debezium-server.volumeset.snapshots`; `schedule: ""` turns one off). Upgrading from 1.x turns these schedules on.
- **Uninstalling deletes every volume set** (database, Kafka topics, Debezium offsets); final snapshots are kept for seven days.

## Links

- [Debezium PostgreSQL connector](https://debezium.io/documentation/reference/stable/connectors/postgresql.html)
- [Debezium Server](https://debezium.io/documentation/reference/stable/operations/debezium-server.html)
- [PostgreSQL logical decoding](https://www.postgresql.org/docs/current/logicaldecoding.html)
- [Apache Kafka documentation](https://kafka.apache.org/documentation/)
