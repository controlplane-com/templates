# CDC Pipeline — maintainer briefing

**What it is.** An umbrella chart that deploys change-data-capture end to end: a Patroni-managed Postgres
source with `wal_level = logical`, Kafka as the transport, and Debezium Server as the connector between them.
It reimplements none of them — all three are existing catalog templates pulled in as dependencies.

**Common use cases.** Streaming database changes into an event bus for downstream consumers — cache
invalidation, search index updates, analytics ingestion, and service-to-service eventing off a relational
database.

## Architecture

| Component | Source | Role |
|---|---|---|
| `postgres-highly-available` | dependency, pinned **4.0.0** since 3.0.0 (3.1.0 in 2.0.0, 3.2.0 in 2.1.0; image `patroni-postgres:0.9`: new clusters PG 18, 1.x clusters stay PG 17) | the CDC source (`walLevel: logical`), with automatic failover; members and etcd closed to everything outside the release, Patroni REST writes need auth |
| `kafka` | dependency, pinned **5.0.0** since 3.0.0 (4.3.0 before) | the transport; `User:debezium` is a super user; SASL passwords from the credentials secret (inline mode, `credentialsSecretName: ""`); health sidecar and Kafka exporter off; JMX loopback-only |
| `debezium-server` | dependency, pinned **1.4.0** since 2.0.0 | reads the replication stream through HAProxy, writes to Kafka; creates its slot as a PG 17+ failover slot |
| `validation.yaml` | this chart | cross-component checks at render |
| `policy-kafka-credentials.yaml` | this chart | its only resource: `reveal` on the credentials secret for the kafka identity (`<release>`, from kafka's own `kafka.name` helper, via `cdc.kafka.identityName`) |

## Key knobs (introduced in 1.1.0; still the shipped 3.0.0 defaults unless a later section says otherwise)

| Knob | Default | Notes |
|---|---|---|
| `postgres-highly-available.config.credentialsSecretName` | `my-cdc-pipeline-credentials` | REQUIRED prerequisite dictionary secret: `username`, `password`, `database`, `sourcePassword`, `kafkaSaslPassword`, `kafkaAdminPassword`, `kafkaInterBrokerPassword`, `kafkaControllerPassword` |
| `debezium-server.credentialsSecretName` | `my-cdc-pipeline-credentials` | must equal the one above (render `fail` otherwise) |
| `postgres-highly-available.walLevel` | `logical` | render `fail` on anything else |
| `kafka.kafka.acl.superUsers` | `User:admin;User:debezium` | render `fail` if Debezium's user is missing while ACLs are enforced |
| `kafka.kafka.env` | four `CDC_KAFKA_*` entries → `cpln://secret/my-cdc-pipeline-credentials.<key>` | the secret name is written literally (static values); must equal `credentialsSecretName` (render `fail`) |
| `kafka.kafka.listeners.client.sasl.admin.password` / `.passwords` | `${env:CDC_KAFKA_ADMIN_PASSWORD}` / `${env:CDC_KAFKA_DEBEZIUM_PASSWORD}` | references, not passwords; render `fail` on anything plain |
| `kafka.kafka.secrets.inter_broker_password` / `controller_password` | `${env:CDC_KAFKA_INTER_BROKER_PASSWORD}` / `${env:CDC_KAFKA_CONTROLLER_PASSWORD}` | same; read-only in the wizard |
| `kafka.kafka.extra_configurations` `config.providers*` | `env` + `EnvVarConfigProvider` | resolves the references; render `fail` if removed |
| `kafka.kafka_orchestrator` / `kafka.kafka_exporter` | `false` (not `null`: under Helm 4, which CI runs, a `null` in the parent's own values.yaml keeps the kafka chart's defaults and both sidecars render) | render `fail` if set (they log in with the admin password in clear); `kafka_ui` refused too |
| `kafka.kafka.secrets.kraft_cluster_id` | `change-me-cdc-pipeline-kraft-cluster-id` | NOT a UUID, but Kafka 3.9.1 accepts it (see below) |
| `kafka.kafbat_ui.enabled` | `false` (was `true`) | needs an opaque config secret the user creates |
| `debezium-server.source.database.name` / `.user` | `cdcdb` / `cdc_user` | must equal the secret's `database` / `username` |
| `debezium-server.source.postgres.slotFailover` | `true` | the slot is synced to every replica (pg-ha 2.8.0 runs `sync_replication_slots`), so a switchover loses nothing |
| `debezium-server.image` | `quay.io/debezium/server:3.0.8.Final` | exact tag (was the moving `3.0`) |

## What 1.1.0 changed and why (GitLab 5284)

- **1.0.4 delivered no change events with its defaults.** Three independent causes, all fixed: pgHA hardcoded
  `wal_level: replica` in 2.3.0-2.7.0 (2.8.0 restores the `walLevel` knob); Kafka enforced ACLs with the
  `debezium` user neither super user nor granted ACLs (the kafka chart cannot declare ACLs, so the user is
  added to `acl.superUsers` — coarse, but the only declarative option; real least-privilege ACLs would need
  a job running `kafka-acls.sh`); and Kafbat UI was on by default mounting a secret nothing created (now off).
- **The database credentials became a prerequisite secret.** The old "bundled plumbing, stays a plain value"
  reasoning was overruled by the 2026-10-14 ruling: when a dependency takes only a secret *name*, the parent
  requires the user to create that secret. `secret-db.yaml` and the `database:` block are gone; a render
  `fail` names the replacement. Debezium 1.2.0 reads all its credentials from one dictionary too, so the
  pipeline uses ONE secret for both — but a single top-level name cannot reach two subcharts, so both keys
  exist and a `fail` enforces equality. `sourcePassword` duplicates `password` because that is the key
  debezium-server reads; nothing can check they match, so the README says it loudly.
- **Kafka's passwords left values too, without touching the kafka chart** (it stays 4.3.0; a large customer
  runs many kafka releases). Mechanism: Kafka's own `EnvVarConfigProvider`. Every password value is a
  `${env:VAR}` reference; the kafka chart writes it verbatim into server.properties (the JAAS lines) and into
  its `<release>-secrets` dictionary, whose `inter-broker-password`/`controller-password` reach the init
  script's `sed` placeholder replacement as the reference string; the broker resolves it at start from a
  `CDC_KAFKA_*` env var that is a `cpln://` reference to the user's secret. Measured locally on
  `apache/kafka:3.9.1` with the chart's rendered server.properties and init script (3 brokers): quorum formed,
  RF3 topic fully in sync, debezium/admin logins accepted, a wrong password and the literal `${env:…}`
  refused, no password in any log or config file; a broker given a wrong inter-broker password dropped out of
  every ISR (negative control). **The variables deliberately avoid the `KAFKA_` prefix:** the image's
  `KafkaDockerWrapper` turns every `KAFKA_*` variable into a server.properties line (seen: the chart's own
  `KAFKA_INTER_BROKER_PASSWORD` lands as `inter.broker.password=${env:…}`), so a `KAFKA_*` name would write the
  resolved password into the broker's config file.
- **Health sidecar (`kafka_orchestrator`) and `kafka_exporter` are off**: both read
  `<release>-secrets.client-admin-password`, which now holds the reference string, and log in with it as-is.
  `kafka_ui` (provectus) inlines the admin password the same way, so it is refused too. The JMX exporter needs
  no password and still runs. Kafbat UI reads the user's own config file, which must carry the admin password
  from the secret.
- **`kafka_rest_proxy` is refused too** (render `fail` + wizard rule, excluded from the import): in kafka 4.3.0
  its `jaas_conf` carries the Kafka password inline in values. 1.1.0 left `kafka_connectors` available (its `env`
  takes `cpln://secret/…` references), but nothing stopped a credential going inline — see 1.1.1 below.
- **Kafka 4.0.1 → 4.3.0** for the 4.2.0 fix (brokers on the 3.x image wrote an undeleted `server.log` and
  were evicted after ~10 days) and because 4.3.0 has a wizard the cdc wizard imports. Its values are a
  superset of 4.0.1's, so the umbrella block carried over unchanged.
- **The KRaft id placeholder boots.** Measured locally on `apache/kafka:3.9.1`: `kafka-storage.sh format`
  and a single-node broker both accept `change-me-cdc-pipeline-kraft-cluster-id` (cluster id is compared as a
  string), topics are created. Not changed: on an upgraded release the id is already formatted into the logs,
  so a new default would break every existing broker. The wizard flags it as an example value on install.
- **Kafbat UI is off by default; upgrades keep what they ran** (a computed wizard migration).

## What 1.1.1 changed (5284 follow-up, 2026-10-22)

- **Kafka Connect is refused at render** (`kafka.kafka_connectors` non-empty → `fail` in
  `cdc.validateKafkaSecretRefs`, which the deep `validate/kafka/sidecars/guard.yaml` renders before the kafka
  subchart; wizard rule in Credentials; the import excludes `kafka_connectors` and drops the Kafka Connect step).
  In kafka 4.3.0 a Connect group's worker login (`connector_properties`, e.g. `sasl.jaas.config`) and its
  plugins' `config` (passwords, accessKey/secretKey, private keys) are free-form maps written into the
  `-props`/`-init` secrets, so 1.1.0 rendered any inline credential straight from the Helm release (canary:
  three plaintext values in the output). Refused whole because nothing narrower can tell a password from a
  setting in an arbitrary connector config, and the pipeline does not need Connect: Debezium Server is its
  connector. A `${env:VAR}` + `config.providers=env` path on the Connect worker (the broker mechanism above)
  would probably work but was never tested here — the route back if anyone needs Connect in this template.
- **A 1.1.0 release with connectors cannot upgrade** until they are removed: carry keeps the list (reported
  `unverified`) and the wizard rule blocks Install, rather than a silent drop deleting the Connect workloads.
- Default render identical to 1.1.0 apart from chart-version tags; no deployed behaviour changes.

## What 1.1.2 changed (work item 5376, 2026-10-27)

- **Database image `patroni-postgres:0.7` → `0.8`** (pgvector 0.8.0 → 0.8.7, CVE-2026-103484) by bumping the
  `postgres-highly-available.image` pin this chart already carried; the vendored pg-ha stays **2.8.0** because
  2.8.1 was not published yet. `cdc.validatePostgresHAImage` (in `validation.yaml`) refuses `patroni-postgres`
  tags 0.1–0.7 with pg-ha 2.8.1's matching, and an empty value (which would fall back to the subchart's 0.7);
  a top-level wizard rule mirrors it (the image field comes from the pg-ha import, with an override help line).
  The pipeline does not use pgvector. The upgrade restarts the Patroni members (unconstrained stateful rollout),
  giving a brief write interruption while the leader changes; the HAProxy proxy workload does not restart (helm may print `Updated` for it from a tag bump, but its replicas keep running). The upgrade does not redeploy Debezium; it restarts once at the leader change and resumes from its failover slot (at-least-once, as above; the measured round delivered 0 duplicates).
  (2.0.0 vendors pg-ha 3.0.0, whose default is the pinned `0.9`.)
- **E2E onboarded** (`cdc-pipeline/tests/`): a row written through HAProxy must arrive as a change event on
  `dbserver1.public.e2e` (consumed from the kafka chart's `-client` workload), plus wrong-password, upgrade
  persistence and the pgvector 0.8.7 check. The baseline points the four `kafka.kafka.env` references at
  CI's secret.

## What 2.0.0 changed (work item 5605, PostgreSQL 19 batch 7, 2026-11-30)

- **postgres-highly-available 2.8.0 → 3.1.0** (`patroni-postgres:0.9`, bundles PG 14-18). New clusters run
  **PostgreSQL 18**; a 1.x cluster keeps 17 in place (each member runs its data directory's major), so no pin.
  kafka 4.3.0 unchanged; debezium-server 1.3.0 → 1.4.0 (still Debezium 3.0.8; 1.4.0 only adds the snapshot knob).
- **Daily volume snapshots (work item 5219, carried in 2026-12-02):** pg-ha 3.1.0 and debezium-server 1.4.0 each
  default `volumeset.snapshots.schedule: "0 3 * * *"` (7d; `""` = off; at most hourly, refused at render by the
  subchart). 1.x rendered retention with no schedule, so the upgrade turns both schedules on. The parent declares
  `debezium-server.volumeset.snapshots` in its values and binds both fields plus a rule mirroring
  `debezium.validateSnapshots` in its Debezium Server wizard group (the pg-ha fields come with the import). Kafka's
  log volumesets already snapshot daily at 00:00 (`kafka.kafka.volumes.logs.snapshots`, unchanged); the pg-ha etcd
  volumeset (`{rel}-etcd-vs`) has no schedule — a candidate, not done. The 0.9
  default makes the 1.1.2 image pin equal to pg-ha's own default; `cdc.validatePostgresHAImage` is kept so the
  error names this chart's key (pg-ha 3.0.0 also refuses 0.1-0.7, and its error fires first at render).
- **Upgrade = the 1.1.2 shape:** a rolling Patroni restart with a leader change; Debezium resumes from its
  failover slot. pg-ha's slot settings (`ignore_slots`, `sync_replication_slots`, `hot_standby_feedback`) are
  identical in 2.8.0 and 3.1.0. Default logical backup image → `postgres-backup:18.2.0` (backs up 17 and 18).
  pg-ha 3.x drops `cpln-connector` from the AWS backup identity; 2.8.0 attached no `aws::ReadOnlyAccess`, so
  no IAM change for users. This chart itself attaches `cpln-connector` nowhere.
- **Debezium 3.0 lists PostgreSQL 12-17, not 18.** A local Debezium-on-18 probe was blocked (host disk full,
  Docker store I/O errors); a fresh 2.0.0 install (CI + live) is the proof that Debezium 3.0.8 streams from
  PG 18 with a failover slot. [UNPROVEN until that run]
- **Moving to 18** (README "Moving to PostgreSQL 18"): a whole new release (DB + Kafka + Debezium), same
  credentials secret, its own `kraft_cluster_id`; `pg_dump | psql` of `$APP_DATABASE` WITHOUT `--clean` while
  the new Debezium runs, so the copied rows stream to the new Kafka as inserts. `--clean` would drop and
  recreate `dbz_publication` under the new Debezium's slot ("publication does not exist" forever, the 1.2.0
  defect). Old Kafka topic history is not copied. [UNPROVEN live]
- **E2E:** baseline 2.0.0 (`upgradeFrom` 1.1.2); new checks `ha-postgres-major` (18 fresh, 17 upgraded, every
  member) and `slot-on-leader-synced-to-replicas` (failover slot active on the leader, `synced` on both
  replicas). `change-event-delivered` re-proves streaming after the upgrade.

## What 3.0.0 changed (security bundle B: 5592 §3, 5632, 5630; 2026-12-10)

- **postgres-highly-available 3.2.0 → 4.0.0, kafka 4.3.0 → 5.0.0**; debezium-server 1.4.0 unchanged. MAJOR because a
  client path breaks on upgrade: direct connections to a Patroni member (`replica-N…:5432`) or to etcd, and external JMX
  tools on broker 5557. No value change is needed for the shipped defaults; data, credentials and endpoints unchanged.
- **Debezium is unaffected by the pg-ha lockdown:** it reaches the database only through `<rel>-postgres-ha-proxy`
  (debezium-server's computed hostname), and HAProxy keeps `internal_access` (same-gvc). Patroni's firewall is now
  `workload-list` [postgres-ha, postgres-ha-proxy]; the replicas' failover-slot sync is member-to-member, which that
  list admits. etcd is [etcd, postgres-ha] via pg-ha's override of `etcd.validateReplicas` — it works one level deeper
  (cdc → pg-ha → etcd) because Helm parses shallower charts' defines last (rendered and checked).
  `postgres-highly-available.etcd.internal_access` was dropped from cdc's values (ignored by 4.0.0; pg-ha's wizard
  migration resets a carried value).
- **Patroni REST auth:** nothing in the chart or Debezium makes an unsafe REST call; the only one is the E2E check
  `patroni-rest-write-needs-auth` (a deliberate no-op `PATCH /config`, with and without credentials).
  The README's HA rotation (`switchover`, `reinit`, the `authentication:null` cleanup) now uses
  `patronictl -c /tmp/patroni_config.yml` (switchover/reinit syntax read from `patronictl --help` in
  `patroni-postgres:0.9`). The "Upgrading from 1.0.4" `curl` calls stay unauthenticated: they run on the 1.0.4
  cluster BEFORE the upgrade.
- **kafka 5.0.0 stays in inline mode.** cdc's broker passwords are `${env:CDC_KAFKA_*}` references, none of which is in
  `kafka.examplePasswords`, so the render refusal and the broker start check never fire (start check renders with
  `EXAMPLE_INTERNAL=""` and no secret block). Switching to kafka's own credentials-secret mode was rejected: it needs
  different secret keys (`inter-broker-password`, `client-admin-password`, `client-debezium-password`), i.e. every
  existing user would have to edit their secret, for no gain over the references. New render `fail` (in
  `cdc.validateKafkaSecretRefs`, via the deep guard) refuses a non-empty `kafka.kafka.credentialsSecretName`; the
  wizard import excludes `kafkaPasswords` + `kafka.credentialsSecretName` (yamlOnly) — a rule cannot see an excluded
  path, so the refusal is chart-only, like `kafka_orchestrator`.
- **Gap left open:** in inline mode kafka's start check sees only rendered values, never the secret's. A release first
  installed on 1.0.x whose upgrade copied the published `change-me-cdc-pipeline-…` passwords into the secret keeps
  running on them; README Important Notes now tells them to rotate. Enforcing it would need a kafka-chart hook.
- **4.4.x-4.6.0 Kafka changes that do not reach cdc:** Connect REST auth / `dir` provider / env allowlist (Connect is
  refused here), REST Proxy secrets (REST Proxy refused; 5.0.0's `jaas_conf_secret` would make it offerable — not done).
  The broker's `EnvVarConfigProvider` still has no allowlist (as in kafka's own secret mode).
- **Upgrade (2.1.0 → 3.0.0):** Patroni members roll (REST auth config, exec readiness probe) with a leader change;
  brokers roll (`KAFKA_JMX_OPTS`, start script); HAProxy may print `Updated`. Firewall changes take 30 s-10 min.
- **E2E:** baseline 3.0.0 (`upgradeFrom` 2.1.0); new checks `patroni-rest-write-needs-auth`,
  `database-internals-closed-to-other-workloads` (from the Kafka client: proxy answers, member 5432 and etcd do not;
  broker 5556 metrics as the HTTP control) and `jmx-unreachable-from-gvc`, all `since: 3.0.0`.
  `change-event-delivered` and `slot-on-leader-synced-to-replicas` re-prove the flow through the lockdown.

## Troubleshooting traps

- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **Patroni drops replication slots it does not manage** on its next slot reload (restart, promotion) unless
  `ignore_slots` matches them — pgHA 2.8.0 writes `ignore_slots: [{type: logical}]` with `walLevel: logical`.
  A cluster upgraded from 1.0.4 needs it PATCHed in with the `wal_level` change (README step 3), BEFORE the
  upgrade: 2.8.0 replicas set `sync_replication_slots` locally and crash-loop on a `wal_level = replica` cluster
  (`replication slot synchronization requires "wal_level" >= "logical"`; round 2 stalled 6 min with the old
  upgrade-then-patch order). On 1.0.4's pg-ha 2.5.0 pods `patronictl` crashes (`etcd3: host:` holds a
  comma-separated list), so the README restarts members via `POST :8008/restart {"restart_pending":true}`,
  replicas first; re-run passed, upgrade → first event ~6 min.
- **`wal_level` is DCS-only.** Changing `walLevel` in values does not change it on a running cluster; Patroni
  discards it from local config. The README's PATCH + `patronictl restart --pending` procedure was run live
  (1.0.4 → 1.1.0 upgrade row, and on a standalone 2.8.0 cluster). The upgrade PATCH also carries
  `"authentication":null`: a 1.0.4 cluster stores the superuser password in the DCS and the PATCH response
  echoes the whole config — measured locally on Patroni 4.0.4: without it the password is printed, with it the
  response and a re-read hold none; confirmed live in round 2 (0 password hits in the output, none in `/config`).
- **Leader changes and the slot (fixed before ship; the live test found two defects).** (1) A fresh install never
  streamed: debezium-server 1.2.0's startup step created the slot before Debezium created its publication
  (`publication "dbz_publication" does not exist`, forever) — fixed in debezium-server 1.3.0, which lets Debezium
  create both, publication first. (2) A switchover lost ~8 s of rows (new leader had no slot) and a former
  leader's stale, invalidated slot stopped the connector when it led again (`can no longer get changes from
  replication slot`). Fixed with PG 17 failover slots (`slotFailover`, pg-ha `sync_replication_slots` +
  `hot_standby_feedback`) plus pg-ha dropping a former leader's own logical slots once it is a replica. Locally:
  3 leader changes, 400 rows, 0 missing, 2 duplicates; the non-failover control lost 12. Delivery is
  at-least-once. Unplanned failover with replication lag is not covered (`synchronized_standby_slots` is
  deliberately unset — see the pg-ha briefing). [UNPROVEN live]
- **Any `helm upgrade` after the credentials secret is edited restarts `postgres-ha` and Debezium** (their
  `cpln/secret:` hash tag changed; measured live), i.e. a rolling DB restart with leader changes. The Kafka
  cluster now reads the same secret, so it is expected to roll too [UNPROVEN live].
- **Kafka password rotation (1.1.0 shape):** edit the secret → `cpln secret reveal` → force-redeploy
  `<release>-cluster` → force-redeploy `<release>-debezium` (only for `kafkaSaslPassword`). No `helm upgrade`.
  Measured 2026-10-19 (test-gvc-3, all four rotated, 5000/5000 events, 0 lost/dup): the brokers roll ONE AT A
  TIME (-2 → -1 → -0, ~3 min each, ~10 min total) — not together; readiness is only a TCP check on 9093, so a
  restarted broker that cannot rejoin (new inter-broker/controller password vs peers on the old one) is marked
  ready and the roll moves on. Kafka refused writes ~5 min, no partition had a leader ~3 min, Debezium delivered
  nothing ~9 min. Old passwords refused after, new accepted. A plain force-redeploy of the brokers (no secret
  change) lost nothing and the ISR was full again 34-73 s before each broker turned ready (timing, not a guarantee).
- **1.0.4 → 1.1.0 upgrade (round 3):** brokers come back on the carried passwords with 0 auth failures, no reveal
  stall; Debezium threw `ClassCastException: String cannot be cast to [B` in the snapshot path three times during
  the Kafka roll (1.0.4's Debezium once just before), recovered by itself, nothing lost. Cause not found.
- **Upgrading from 1.0.4:** the secret must hold the passwords the cluster runs with — admin, inter-broker and
  controller from `<release>-secrets`, Debezium's from `<release>-debezium-credentials` (`kafka-sasl-password`),
  revealed BEFORE the upgrade rewrites them. The brokers then restart onto the same passwords. The wizard's
  computed migrations rewrite the values to the references (the listeners map only for the stock one-client,
  debezium-only shape; anything else is kept and the rules ask for the references).
- **The kafka identity's new `reveal` grant arrives with the upgrade**, so the new broker version can wait on
  `is not allowed to reveal the secret` like the other workloads (README step 4); round 3 (2026-10-19) saw no
  stall on the 1.0.4 → 1.1.0 upgrade, so it is possible, not certain.
- **Debezium recovers from a DB password rotation without a redeploy**: it fails auth, its container restarts and
  the restart re-resolves `cpln://secret` (measured live: the restarted JVM held the new password).
- **The secret must not be named `<release>-debezium-credentials`** — debezium-server creates that one. Refused at render (`cdc.validateCredentialsSecret`) and by the wizard.
- **The first `helm upgrade` from 1.0.4 deletes the old chart-created secret**, so the new one needs a new
  name (wizard rule keyed on `fromVersion < 1.1.0`).
- **`debezium-server.sink.kafka.topic` is suspect** — it renders `debezium.sink.kafka.producer.topic.prefix`,
  which looks like a producer property Kafka ignores; topics are named by `source.serverName`. Left
  `yamlOnly` in the wizard and unclaimed in the README.
- **A replication slot is left on the source when the connector goes away**; `max_slot_wal_keep_size`
  (a quarter of the pgHA volume) eventually invalidates it rather than filling the disk.
- **HA rotation: check the secret BEFORE the redeploy.** Round 2's first rotation had the secret edit land 13 s
  AFTER `force-redeployment`; members starting minutes later still got the OLD password (the value is fixed
  when the redeploy is requested), none could stream, Patroni promoted a non-streaming member
  (`maximum_lag_on_failover` 1 MiB lets a stale replica qualify at low write rates) and 240 acknowledged
  commits were lost. The README now has `cpln secret reveal` between the edit and the redeploy.
- **Delivery measured (round 2, 2026-10-16, test-gvc-3):** with failover slots, 0 events lost across
  switchover, switch-back, postgres-ha redeploy, HA rotation, Kafka rotation and a SIGSTOP leader hang
  (duplicates only). `synchronized_standby_slots` is deliberately unset (one replica down would stall CDC);
  after a hang + rewind the former leader's synced slot was ahead of the new leader's for ~3 min.

- **etcd volume snapshots (2.1.0, work item 5219):** postgres-highly-available 3.1.0 → 3.2.0, whose etcd volumes now snapshot daily at 03:00 UTC with 7d retention, like the database volumes already did. Turn off with `postgres-highly-available.etcd.volumeset.snapshots.schedule: ""`; README Important Notes carries the upgrade note.
