# CDC Pipeline — maintainer briefing

**What it is.** An umbrella chart that deploys change-data-capture end to end: a Patroni-managed Postgres
source with `wal_level = logical`, Kafka as the transport, and Debezium Server as the connector between them.
It reimplements none of them — all three are existing catalog templates pulled in as dependencies.

**Common use cases.** Streaming database changes into an event bus for downstream consumers — cache
invalidation, search index updates, analytics ingestion, and service-to-service eventing off a relational
database.

## Architecture (3.0.0)

| Component | Source | Role |
|---|---|---|
| `postgres-highly-available` | dependency **4.0.0** (image `patroni-postgres:0.9`: new clusters PG 18, 1.x clusters stay PG 17) | the CDC source (`walLevel: logical`), automatic failover; members admit only `[postgres-ha, postgres-ha-proxy]`, etcd only `[etcd, postgres-ha]`; Patroni REST writes need user `patroni` + the secret's `password` |
| `kafka` | dependency **5.0.0**, inline mode (`kafka.kafka.credentialsSecretName: ""`) | the transport; `User:debezium` is a super user; SASL passwords are `${env:CDC_KAFKA_*}` references to the credentials secret; health sidecar and Kafka exporter off; JMX 5557 loopback-only |
| `debezium-server` | dependency **1.4.1** (`quay.io/debezium/server:3.0.8.Final`) | reads through `<rel>-postgres-ha-proxy`, writes to Kafka; creates its slot as a PG 17+ failover slot |
| `validation.yaml` | this chart | cross-component checks at render |
| `policy-kafka-credentials.yaml` | this chart | its only resource: `reveal` on the credentials secret for the kafka identity (`cdc.kafka.identityName`) |

## Key knobs

| Knob | Default | Notes |
|---|---|---|
| `postgres-highly-available.config.credentialsSecretName` | `my-cdc-pipeline-credentials` | REQUIRED dictionary secret: `username`, `password`, `database`, `sourcePassword` (= `password`), `kafkaSaslPassword`, `kafkaAdminPassword`, `kafkaInterBrokerPassword`, `kafkaControllerPassword` |
| `debezium-server.credentialsSecretName` + the four `kafka.kafka.env` entries | same name | all six must match (render `fail`); never `<release>-debezium-credentials` (debezium-server creates that) |
| `postgres-highly-available.walLevel` | `logical` | render `fail` on anything else |
| `kafka.kafka.acl.superUsers` | `User:admin;User:debezium` | render `fail` if Debezium's user is missing (the kafka chart cannot declare ACLs) |
| Kafka passwords (`sasl.admin.password`, `.passwords`, `secrets.inter_broker_password`, `controller_password`) | `${env:CDC_KAFKA_*}` | references, never values (render `fail`); resolved by `config.providers: env` + `EnvVarConfigProvider` |
| `kafka.kafka_orchestrator` / `kafka.kafka_exporter` | `false` (not `null`: under Helm 4 a `null` keeps the kafka defaults) | refused if set: they log in with the admin password as a plain value. `kafka_ui`, `kafka_rest_proxy`, `kafka_connectors` and a non-empty `kafka.kafka.credentialsSecretName` are refused too |
| `kafka.kafka.secrets.kraft_cluster_id` | `change-me-cdc-pipeline-kraft-cluster-id` | not a UUID, but Kafka 3.9.1 accepts it; never change it on an existing release |
| `kafka.kafbat_ui.enabled` | `false` | needs an opaque config secret the user creates |
| `debezium-server.source.database.name` / `.user` | `cdcdb` / `cdc_user` | must equal the secret's `database` / `username` |
| `debezium-server.source.postgres.slotFailover` | `true` | slot synced to every replica, so a switchover loses nothing |
| `*.volumeset.snapshots.schedule` | `"0 3 * * *"`, 7d | database, etcd and Debezium offsets; `""` = off |

## Design decisions to keep

- **One secret for the whole pipeline.** A single top-level name cannot reach two subcharts, so both
  `credentialsSecretName` keys exist and a `fail` enforces equality. `sourcePassword` duplicates `password`
  because that is the key debezium-server reads.
- **Kafka passwords via `EnvVarConfigProvider`, not the kafka chart's secret mode.** Secret mode needs different
  keys (`inter-broker-password`, `client-admin-password`, …), so every existing user would have to edit their
  secret. **The variables deliberately avoid the `KAFKA_` prefix:** the image turns every `KAFKA_*` variable
  into a server.properties line, which would write the resolved password into the config file.
- **Kafka Connect is refused whole:** its worker login and plugin configs are free-form maps that can carry
  inline credentials, and Debezium Server is this pipeline's connector. A `${env:VAR}` path on the Connect
  worker is the likely route back if anyone needs it (never tested).
- **Why 3.0.0 is MAJOR:** direct connections to a member or etcd, and external JMX on 5557, break on upgrade.
  No value change is needed; data, credentials and endpoints are unchanged.

## Troubleshooting traps

- **A missing credentials secret wedges silently** — the only signal is `status.versions[].message` in
  `cpln workload get-deployments`. Create it, then force-redeploy.
- **multiZone is one-way:** true → false strands replicas whose volumes are in another zone; false → true is
  safe. Recovery: upgrade with true + force-redeployment.
- **Patroni drops replication slots it does not manage** unless `ignore_slots` matches them (pg-ha writes
  `[{type: logical}]` with `walLevel: logical`). `wal_level` is DCS-only: changing the value does not change a
  running cluster — hence the README's PATCH + restart procedure for 1.0.4 clusters, which also carries
  `"authentication":null` so the response does not echo the stored superuser password.
- **Delivery is at-least-once.** Failover slots resume on each new leader; changes around a leader change can
  arrive twice. `synchronized_standby_slots` is deliberately unset (one replica down would stall CDC), so an
  unplanned failover with replication lag is not covered.
- **HA password rotation: confirm the secret BEFORE `force-redeployment`.** The value is fixed when the
  redeploy is requested; a member restarting with the old password can be promoted and lose acknowledged
  commits. The README procedure moves the leader to `-0` first and checks the secret between edit and redeploy.
- **Any `helm upgrade` after the secret is edited rolls `postgres-ha`, the brokers and Debezium** (their
  `cpln/secret:` hash tag changed).
- **Kafka rotation:** brokers roll one at a time and readiness is only a TCP check on 9093, so a broker on a new
  inter-broker/controller password is marked ready while it cannot rejoin; Kafka refuses writes until the
  last broker has restarted. Rotate those two in a quiet window.
- **Debezium recovers from a DB password rotation without a redeploy:** it fails auth, its container restarts
  and re-resolves the `cpln://secret` reference.
- **A replication slot is left on the source when the connector goes away;** `max_slot_wal_keep_size`
  (a quarter of the volume) eventually invalidates it rather than filling the disk.
- **Gap left open:** a release first installed on 1.0.x whose upgrade copied the published `change-me-…`
  passwords into the secret keeps running on them; README Important Notes tells them to rotate.
- **`debezium-server.sink.kafka.topic` is suspect** (renders a producer property Kafka ignores; topics come from
  `source.serverName`). Left `yamlOnly` in the wizard and unclaimed in the README.
- **Debezium 3.0 lists PostgreSQL 12-17, not 18;** CI's fresh-install `change-event-delivered` check is the proof
  that it streams from PG 18.

## E2E

`cdc-pipeline/tests/`, baseline 3.0.0 (`upgradeFrom` 2.1.0): `cluster-healthy`, `row-written` →
`change-event-delivered` (a row written through HAProxy arrives on Kafka), `rejects-bad-password`,
`data-survives-upgrade`, `pgvector-0-8-7-available`, `every-patroni-member-on-0-8`, `ha-postgres-major`,
`slot-on-leader-synced-to-replicas`; since 3.0.0 `patroni-rest-write-needs-auth`,
`database-internals-closed-to-other-workloads` and `jmx-unreachable-from-gvc`.

## 3.0.2 (2026-12-28, work item 5729)

Image-only patch from 3.0.1: HAProxy `haproxy:3.0.33` (3.0 LTS; 2.9 is end of life and carries CVE-2026-55203; same config, `haproxy -c` clean). No value or template changes; upgrades in place. The bundled `postgres-highly-available` subchart stays at its pinned version; only the proxy image is overridden here.
