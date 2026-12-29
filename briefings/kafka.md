# Kafka — maintainer briefing

**What it is.** An Apache Kafka cluster in KRaft mode (no ZooKeeper), with optional Kafbat UI, REST Proxy
and Kafka Connect, and optional public listener access via a domain.

**Use cases.** Event streaming between services, the transport under a CDC pipeline, and log/metrics
ingestion where consumers need replay rather than a queue.

**Change-controlled:** production installs depend on this template, so changes ship deliberately and are
not swept into catalog-wide edits.

## Architecture

| Resource | Notes |
|---|---|
| workload (stateful) | brokers in KRaft mode; the first nodes are combined controller+broker |
| volumesets | one per `logDirs` entry, per broker |
| secrets `-controller-configuration`, `-init`, `-secrets` | `server.properties` (SASL/JAAS), the startup script, cluster id + passwords |
| kafbat-ui / rest-proxy / connectors | optional workloads; each connector group is its own stateful workload + volumeset |
| domain | optional, for public listener access |

Does not create a GVC. Key defaults: `apache/kafka:4.4.0` (6.0.0), `kafka.replicas: 3` (**never 2**), 10 GB log
volumes autoscaling to 1000 GB, `terminationGracePeriodSeconds: 600`, inline SASL and cluster passwords defaulting
to published `your-…` examples that a new cluster refuses to start on (5.0.0).

## Troubleshooting traps

- **multiZone is one-way (measured on pgedge 2026-11-11):** true → false strands replicas whose volumes are in another zone (unschedulable, rollout stalls); false → true is safe. `cpln helm upgrade` has no `--reuse-values`, so an upgrade that omits it turns it off. Recovery: upgrade with true + force-redeployment. README Important Notes says so (in-place, 2026-11-11).
- **Inline SASL and cluster passwords are still supported and still the values default** (same keys and defaults
  since 4.4.0; 5.0.0 only refuses the published examples). The KRaft cluster id stays a plain value; it is an
  identifier, not a credential.
- **`replace_placeholder` uses `sed` with an unescaped replacement**: an inline password with `|`, `&` or `\`
  corrupts the config silently. The credentials-secret path routes only `${env:…}` strings through it.
- **Floating image**: `jmx-exporter` (ours, untagged). Kafbat is pinned to `v1.5.1` and the deprecated Provectus UI to
  `v0.7.2` (the digest `latest` pointed to) since 6.0.0. `cp-kafka-rest` is pinned to `8.4.1` since 4.6.0
  (Jetty 12.0.39, Kafka 4 clients); bump it deliberately and re-run the REST Proxy checks.
- **Replication factor derives from `kafka.replicas`**; a single broker replicates nothing. Single-broker
  installs also need `offsets.topic.replication.factor=1` (and the transaction-log equivalents).
- **`server.log` is off via `KAFKA_LOG4J_ROOT_LOGLEVEL=INFO`** (4.2.0, official `apache/kafka:3.x.y` only); on a
  4.x image that variable strips every appender (the image's `KafkaDockerWrapper` replaces Root with a level-only
  node), so 6.0.0 writes its own `log4j2.yaml` instead (see 6.0.0 below). Connect ignores that variable; since 4.4.1 its start script drops
  `connectAppender` from the root logger of a copy of `connect-log4j.properties` (3.x images).
- **The Connect REST API is open unless `rest_auth_secret` is set** (4.5.0). The secret turns on Kafka's
  `BasicAuthSecurityRestExtension` with a `PropertyFileLoginModule` users file, and the setup script logs in as the
  file's first user. The JVM caches the file, so changing it needs a restart.
- **Broker JMX is loopback-only since 4.6.0 (#5632).** Before it, `JMX_PORT=5557` plus the image's default
  `KAFKA_JMX_OPTS` (no auth, no SSL) bound JMX on every interface and the port was declared, so any workload in the
  GVC could read and invoke broker MBeans. 4.6.0 stops declaring 5557 and renders `KAFKA_JMX_OPTS` restating the
  image defaults plus `jmxremote.host=127.0.0.1`, `java.rmi.server.hostname=127.0.0.1` and `rmi.port` (setting it
  replaces the defaults; `rmi.port` silences the image's `configure` warning). A user `KAFKA_JMX_OPTS` in `kafka.env`
  wins (`$userEnvNames`). The jmx-exporter sidecar reads 127.0.0.1:5557, so 5556 metrics are unchanged; 5556 stays
  declared (metrics only). Connect workers set no `JMX_PORT`. External JMX tools on 5557 stop working (README note).
  CI: `jmx-loopback-only` (5557 bound to loopback, RMI ACK on 127.0.0.1, exporter series) and
  `jmx-unreachable-from-gvc` (no RMI ACK from the client workload, ApiVersions on 9092 as control).
- **`cdc-pipeline` 1.1.0 pins kafka 4.3.0** (and imports its wizard) and reaches the same EnvVarConfigProvider result by hand
  (`${env:CDC_KAFKA_*}` values + `kafka.env` + `extra_configurations`), refusing the sidecars that need the
  admin password in clear. Bumping it to 4.4.0 would let it drop that scaffolding and turn the health sidecar
  and exporter back on; not done (separate change, its own test round).
- **Uninstalling deletes the volumesets**, and with them every topic's log.
- Known, not fixed: a connector with neither `listener` nor `bootstrap.servers` fails to render (`kafka.bootstrapAddress`
  is missing).

## Kafka 4.4 (6.0.0)

Brokers, the client workload and the example Connect image move from `apache/kafka:3.9.1` to `4.4.0` (Java 25 in the
image). Every other key and default is 5.0.0's. Sources: the 4.4 branch upgrade notes
(`docs/getting-started/upgrade.md`), the image's `docker/jvm/Dockerfile` and `KafkaDockerWrapper.scala`.

- **Upgrade path:** Kafka supports 3.3.x-3.9.x KRaft → 4.4 in one rolling step, then `kafka-features.sh upgrade
  --release-version 4.4`. Every chart release since 3.0.0 runs 3.9.1. **The chart never finalises**: README step 5
  tells the user; until then `metadata.version` stays `3.9-IV0` and the release can go back to 5.0.0 (measured:
  6.0.0 → 5.0.0 → 6.0.0 kept 1010 messages and the consumer group offset). After finalising, 3.9.1 cannot start on the
  data (MongoDB FCV pattern). A new 6.0.0 cluster is formatted at `4.4-IV2`.
- **Rollout:** stateful, one broker at a time from the highest ordinal (~3 min each with 3 brokers, ~9 min total).
  Transient `Partition … marked as failed` WARNs on followers while a leader restarts are normal and clear.
- **Logging (log4j2):** the stock 4.x `log4j2.yaml` writes `server.log`, `controller.log`, `state-change.log`, … hourly
  with no deletion. The init script writes a stdout-only `/mnt/shared/config/log4j2.yaml` when
  `/etc/kafka/docker/log4j2.yaml` exists (official 4.x image); the image's setup step copies the mounted file over its
  default. Connect: the run script writes `connect-log4j2-stdout.yaml` and sets
  `-Dlog4j2.configurationFile=file:…` (a user `KAFKA_LOG4J_OPTS` wins). The 3.x paths are kept for pinned 3.x images.
  The GC log (`kafkaServer-gc.log`, size-capped by Kafka's own flags) stays in `/opt/kafka/logs`, as on 3.x.
- **Removed in 4.0, grepped:** the chart sets none of the removed broker configs (`log.message.format.version`,
  `delegation.token.master.key`, `offsets.commit.required.acks`, …); `controlled.shutdown.max.retries`/`.retry.backoff.ms`
  still exist in 4.4 (`ServerConfigs.java`). No MirrorMaker 1. Clients < 2.1 stop working (protocol removal).
- **Works unchanged on 4.4 (measured):** kafka-exporter `v1.9.0` (offset metrics), the orchestrator sidecar
  (`/health/ready`), jmx-exporter (5556), REST Proxy 8.4.1, Kafbat v1.5.1, SASL PLAIN/SCRAM, ACLs, example-password
  start check.
- **Connect groups keep their pinned `image`**: a values file with `apache/kafka:3.9.1` keeps a 3.x worker (works
  against 4.4 brokers; CI upgrades exercise it). Plugin jars must match (e.g. `connect-file-4.4.0.jar`).
- **Connect 4.x redacts resolved values in `PUT .../config/validate`** (`AbstractHerder.redactResolvedValues`): the
  response shows the `${...}` placeholder, never the secret. `connect-config-provider-limits` therefore probes numeric
  fields: an unresolved placeholder fails as `Invalid value ${...}`, a resolved one as "the value resolved from the
  config provider reference failed validation" (3.x names the resolved value instead).
- **Tools:** `--producer.config`/`--consumer.config` are deprecated in 4.4 console tools (warning on stdout);
  `kafka-broker-api-versions.sh` is deprecated (still works; the 5.0.0 checks use it).
- **Provectus `kafka_ui`** (deprecated, off by default) now renders `kafka_ui.image` (5.x hard-coded `:latest`).
  Removal is a maintainer call; not done.
- Tests: baseline 6.0.0 (Connect on 4.4.0), `upgradeFrom` 5.0.0, 4.6.0, 4.1.0 `[inline]`; new checks
  `data-survives-upgrade`, `kafka-4-metadata-version-fresh` / `-not-finalized`, `broker-log4j2-stdout-only`,
  `connect-log-stdout-only` (both log4j branches). The 3.x-only log checks end at 5.0.0.

## Example passwords refused (5.0.0, #5630)

The 4.x `your-…` defaults were working credentials (the README called them "non-working placeholders"), so a
default install ran SASL listeners anyone in reach could log into as superuser `admin`. Maintainer decision
2026-12-08: keep every key and default (ruling 2026-10-21), refuse only the published examples.
- **One list:** `kafka.examplePasswords` in `_helpers.tpl` (every password the chart, its comments or README ever
  published: `your-…`, `your-password`, `tgtgtg`, `HfcgCHp32e`, `ayd8iJwqXe`, `fkor3Dro52oodA`, `password213/214`,
  `adminPassword`, and the README's `THE_*` password placeholders). The wizard copies it twice (tw has no `let`; each rule binds it with `[[…]].all(ex, …)`).
- **`cpln helm upgrade` renders with `helm template` and no `--is-upgrade`** (read in cpln CLI 3.11.0,
  `helm/functions.js` `runHelmTemplate`), so `.Release.IsUpgrade` is always false there; the chart cannot tell an
  install from an upgrade at render. Hence the split:
  - render, always: public listener (inline), REST `password_properties`, REST `jaas_conf` in secret mode;
  - render on IsUpgrade (plain helm only): every other inline example;
  - broker start script: example (inline flag rendered from values, or the secret's `KCRED_` env) + no
    `meta.properties` in any log dir → `REFUSING TO START` exit 1 (also an added replica or a replaced/empty
    volume set); with data → `WARNING` and start (public listener: `WARNING: PUBLIC LISTENER`). An upgrade
    never takes a running cluster down.
- **Wizard:** install error when the user picks inline with examples; always error for public/REST; upgrade
  keeping internal examples is a WARNING (an error would fail on the chart defaults, `DEFAULT_RULE_FAILED`).
- **REST `jaas_conf` derivation (inline mode):** `"your-admin-password"` in it becomes the first SASL admin's
  password. Secret mode needs `jaas_conf_secret`.
- **Open (Q2):** a release on the examples may carry them into the credentials secret (README shows it); the start
  check then warns rather than refuses because the cluster holds data. Rotation is a separate operation.
- Tests: 5.0.0 baseline (secret mode), `upgradeFrom` 4.6.0 and 4.1.0 `[inline]`; checks
  `example-passwords-refused` (examples get `Authentication failed`) and `example-passwords-start-check` (the
  broker's own script on a scratch dir: real → starts, example new → refuses, example with data → warns).

## Credentials from secrets (4.4.0)

| Value (default `""` = inline) | Secret | How it reaches the workload |
|---|---|---|
| `kafka.credentialsSecretName` | dictionary: `inter-broker-password`, `controller-password`, `<listener>-<username>-password` per SASL admin/user (listener = `name` lower-cased) | brokers: `KCRED_*` env = `cpln://secret/…`; server.properties carries `${env:KCRED_*}` resolved by Kafka's `EnvVarConfigProvider` (`config.providers=env` rendered only in this mode); inter-broker/controller go through the `-secrets` dict as `${env:…}` strings into the init script's placeholders. Orchestrator, kafka-exporter: env points straight at the user's key. Deprecated kafka_ui: own identity+policy, JAAS via `$(KCRED_ADMIN_PASSWORD)` |
| `kafka_rest_proxy.jaas_conf_secret` | opaque, whole JAAS file | mounted in place of the chart's `-rest-jaas-conf` (kafbat `configuration_secret` precedent) |
| `kafka_rest_proxy.password_properties_secret` | opaque, whole `password.properties` | mounted in place of `-rest-password-properties` |
| Kafka Connect | none new | existing: `env` entry with `cpln://secret/…` (policy auto-grants) + `config.providers: env` and `${env:VAR}` in `connector_properties`/plugin `config` (README example) |

- **The secret wins** over every inline password; inline password count checks are skipped in that mode
  (`kafka.validateAuthUsers` replaces `kafka.validateAuthConfig`). Usernames and listener names must be
  `[A-Za-z0-9._-]+` (they form keys); `extra_configurations` may not drop `env` from `config.providers`.
- **`KCRED_`, never `KAFKA_`**: the apache/kafka image writes every `KAFKA_*` env var into server.properties,
  which would put the resolved password in the file (cdc-pipeline measured this).
- **Wizard**: a new install starts on "From a secret" (virtual init reads `context.mode`); an upgraded release
  that has `""` stays on "In values". `requiredKeysFrom` derives the key list from the listeners.
- **Rotation needs `cpln workload force-redeployment`** of the brokers (or REST Proxy); a running replica keeps
  the old value. Switching a running cluster inline → secret restarts the brokers once; put today's passwords
  in the secret.
- **Proof status (2026-10-21):** renders only. cdc-pipeline measured the broker mechanism locally on
  `apache/kafka:3.9.1`; this chart's own live rows (all-secret install, inline→secret switch, rotation, REST
  Proxy file secrets, Connect `${env:}`, kafka_ui `$(VAR)`) are pending.

## Connector credentials from secrets (4.5.1)

| Piece | What it does |
|---|---|
| `kafka_connectors[].secrets: [{name}]` | mounts each secret at `/opt/kafka/secrets/<name>` on `kafka-connect` only (dictionary = directory of key files, opaque = one file); policy `reveal` on each, deduplicated against env/extraVolumes |
| `dir` config provider | Kafka's `DirectoryConfigProvider`, `allowed.paths=/opt/kafka/secrets`; `config.providers` = the user's list + `dir` |
| Placeholders | `${dir:/opt/kafka/secrets/NAME:KEY}` / `${dir:/opt/kafka/secrets:NAME}`; connector configs in REST, UI and config topic show only these (validate and non-password log lines show values) |
| Automatic providers off | `-Dorg.apache.kafka.automatic.config.providers=none` appended last to `KAFKA_OPTS` on every Connect worker, with or without `secrets` (KIP-1006): connector client configs cannot load providers; the worker's own `config.providers` are unaffected (AbstractConfig skips the filter when provider props are passed) |
| User file/dir providers | `allowed.paths=/opt/kafka/secrets,<extraVolumes paths>` appended for every user `FileConfigProvider`/`DirectoryConfigProvider`; a user `allowed.paths` is refused |
| `env` allowlist | `allowlist.pattern=(?!CPLN_).*` on every `EnvVarConfigProvider` (KIP-887, Kafka 3.9 full-match regex), with or without `secrets` |
| `cpln/checksum` tag | sha256 of the download script + run script + props on the Connect workload (nginx precedent) |

- **Render refusals** (`kafka.validateConnectorSecrets`, `kafka.validateDirPlaceholders`, `kafka.validateConnectEnvProvider`, `kafka.validateConnectPropertySyntax`, each mirrored in the wizard): bad/duplicate names; `secrets` without `rest_auth_secret`, or listing it; `secrets` with an image tag before 3.8 (no `allowed.paths`; tag parsed before any `@digest`, scala `kafka_2.13-` prefix stripped, leading text/zeros tolerated); `config.providers.dir.*` in worker properties; a `${dir:}` naming an unlisted secret, with an empty key/name, or (with `secrets`) any path outside the root; any `config.providers.*.param.allowlist.pattern` or `.allowed.paths`. A user pattern is refused rather than combined: `.*)|(.*` escapes any wrapper.
- **Boot-time Kafka version gate (authoritative)**: with `secrets` or a user File/Directory provider, the run script reads `/opt/kafka/libs/kafka-clients-<v>.jar` and exits `FATAL` before the worker if `<v>` < 3.8 or no jar is found (a digest-only `apache/kafka@sha256:` 3.7.0 ref passes render and stops here, measured 2026-11-19); logs `Kafka version <v>` otherwise. Not a CI check: a check cannot swap the image.
- **Properties-file syntax, every Connect group** (`kafka.validateConnectPropertySyntax`): a key with whitespace, `\`, `=` or `:`, a value with a line break, `\u`, `$\`/`\{` or a trailing `\`, or any `\` in a `config.providers*` value is refused. Java's `Properties.load` strips/decodes these, so a leading-space ` config.providers.e.class` became an unrestricted env provider that resolved `CPLN_TOKEN` (proven live 2026-11-19); it also closes the same gap in the 4.5.0 `connect.protocol`/`admin.listeners`/`rest.extension.classes` checks.
- **Any REST user can read mounted secrets**: `config/validate` returns resolved values (AbstractHerder transforms before validating). Hence REST auth is forced.
- **Kafka keeps an unresolvable placeholder as literal text, silently.** The run script checks every reference (file names and sizes only): a bad one skips that connector with `ERROR: connector … not created or updated`; in a worker property it exits `FATAL`. Empty or trailing-newline values log a WARNING.
- **A missing secret wedges the replica with empty logs**: `get-deployments` → "The secret X no longer exists. Workload updates are paused…".
- **A dictionary mount also holds a platform file `___cpln___.secret`** beside the key files (measured 2026-11-19, test env); the preflight hides it from its key lists.
- **Source connectors write with the worker's `producer.*` settings**: a worker without `producer.security.protocol`/`sasl.*` lets a MirrorSource create topics (admin client) but never write a record.
- **Rotation = `force-redeployment`** (an ESS sync alone changes nothing in a running worker). Chart-side config changes roll the workers via the checksum tag.
- **The `cpln/checksum` tag is a visible hash of the scripts and props**, which hold any literal credential a user still writes in `connector_properties` or a plugin config: placeholders keep it free of values, and a sha256 does not reveal one, but a guessable literal could be confirmed against it.
- **Converters required, every Connect group** (`kafka.validateConnectConverters`, mirrored): `connector_properties` without `key.converter`/`value.converter` is refused; such a worker exits with `Missing required configuration "key.converter"` while `helm install` reports success (found in the 4.5.1 wizard round; already true of 4.5.0). The wizard's new-group default fills in StringConverter/ByteArrayConverter.
- **The 4.5.1 render with `secrets` unset differs from 4.5.0 only** by the allowlist line (when an env provider is configured), the checksum tag and the policy dedupe.
- **Not covered:** the brokers' own `EnvVarConfigProvider` (credentials-secret mode) has no allowlist; `connector.client.config.override.policy` stays the image's `All`. Follow-up candidates.
- **4.5.0 and 4.4.x (merged) are open to the automatic-provider escape** (by reading: no `automatic.config.providers` flag, so a REST user's connector can declare its own Env/File provider). Not patched; 4.5.1 is the fix.
- **ESS** (our template syncing AWS Secrets Manager, Vault and others into Control Plane secrets) is the intended source; `dictionaryFromJson` keys use dots for nested JSON and a non-JSON value lands in `__raw`.

## Kafka Connect plugins (4.3.0)

| Piece | What it does |
|---|---|
| `plugins-downloader` (`busybox:1.37.0-musl`, `downloader_cpu` 80m) | stages each artifact in `.cpln-downloads/staging` on the volume, verifies it, renames it into `<plugin>/<key>/`; exits promptly on SIGTERM |
| `scratch://plugin-sync` (`/opt/kafka/sync`) | `downloads-done`, `pending` (redacted), `connect-started-degraded` |
| Connect gate (`-init`) | waits for `downloads-done` up to `plugins_wait_timeout_seconds` (900; 0 = forever), then `start` (WARN, default) or `restart` |

- **Deletes only what `.cpln-downloads/manifest` records**, only after a fully successful pass, never while an
  artifact has a config error, and never while Connect runs degraded. Files it did not download are never
  deleted; the old `<plugin>/<plugin>.jar` (pre-4.3 naming, so a hand file at that exact path too) is moved to
  `.cpln-downloads/retired/`. Old extracted archive dirs stay and still load beside the new copy.
- **No `enabled` key = not downloaded, but the connector is still created** (unchanged since 3.x).
- **Degraded start is sticky per replica**: the marker is cleared only by a new replica, so a Connect-only
  restart starts at once (no second timeout) and still loads old and new copies of a changed plugin; a
  `force-redeployment` loads the late plugin and lets cleanup run. REST restart never rescans.
- **First start after ≤ 4.2.x re-downloads every plugin once per replica** with Connect waiting. Measured
  (Snowflake 3 jars + 4 small, 80m): ~80 s wait per replica, replicas roll one at a time, ~7 min for 3
  replicas, well inside the 900 s default. Later restarts wait 0-5 s, then ~40 s JVM to REST.
- **`downloader_cpu`: 80m is the default only to keep 4.2.0's footprint**; recommend 250m for artifacts
  ≥ 50 MB. Fetch + verify of a 183 MB jar: 73 s at 80m, 25 s at 250m, 13 s at 500m (60 MB https: 24/8/4 s).
- **`ready: true` while Connect waits** (no probe by design). Read the `kafka-connect` log.
- **busybox wget skips TLS validation** (`sha256` is the control) and forwards URL credentials to every redirect
  target, so URLs with credentials bypass it: one raw request (`nc`, plus `ssl_client` for https) to the URL's own
  host, same-host redirects keep the credentials, any other host is fetched by wget without them. The request
  file (it holds the Authorization header) lives in a mode-700 `/tmp` dir, never on the volume. nc runs a
  small `sh` program on the socket (`-e`, never a half-close) that splits off the head and streams the body
  straight to the staging file (one write; only a chunked body is copied, by the de-chunker, which relies on
  busybox `head -c` reading exactly N bytes from a shared descriptor). The request runs under `setsid`, and
  the 60 s idle watchdog (real seconds, size via `stat`) kills the whole process group.
- **History of that path (fixed before release, re-tested live: http and https credentialed downloads install, 183 MB at 80m in ~60 s like wget, 61 s hang timeout with no leftover processes):** D1, credentialed `http://` never downloaded on the
  platform: busybox nc half-closes at stdin EOF, and the sidecar on an `http` port then drops the response
  (0 B; plain and https URLs were fine). D2, credentialed https ran ~2.2x slower than wget at 80m: the
  watchdog ran `wc -c` (reads the whole file, ~20 s at 183 MB) every second and counted iterations, so
  "60 s" stretched to minutes, and the body was copied once more after download. D3, a timeout inside the
  first pass printed `unknown`; `pending` now names the most recently started artifact and how many are unchecked.
- **Logs are credential-free**: URLs redacted, connector configs logged as key names only, `verbose` adds
  downloader detail only. URLs remain readable in the `-download` secret; userinfo never reaches `ps`, but query-string tokens of URLs without userinfo do.
- **Connect scans `.cpln-downloads` as a plugin location**; harmless unless started degraded mid-extraction.
- **Plugin or chart changes restart every Connect replica**; a chart bump rolls the brokers too (single test
  broker: 144 s gap). A rolling Connect restart costs a task ~4 s when it migrates, and up to several minutes
  (208 s measured) when its own worker is the one restarting (Kafka's delayed reassignment); that depends on
  task placement, not chart version. A hung (SIGSTOPped) worker's task moved in ~10 s, not 5 min; after
  resume both owners committed offsets once, so duplicates are possible.
- **SIGTERM:** the downloader stops at once (exit 143); replica turnaround 60-65 s vs 64-70 s on 4.2.0. The
  `replica stop` API delivers TERM ~45 s after the call.
- **Rollback to 4.2.x works** (connectors stay RUNNING), but 4.2.x writes `<plugin>/<plugin>.jar` again
  beside the 4.3.0 `<plugin>/<key>/` dirs (one classloader), re-extracts archives at the folder root, and its
  60 s startup race returns. Re-upgrading retires those files again.
- **FileStream connectors are NOT on the Connect worker's classpath** on `apache/kafka:3.9.1` (measured 2026-10-21:
  `Failed to find any class that implements Connector … FileStreamSinkConnector`); test with MirrorHeartbeat or Datagen.
- **REST Proxy basic auth on Jetty 12 (cp-kafka-rest 8.x)** needs
  `org.eclipse.jetty.security.jaas.spi.PropertyFileLoginModule`; the old `org.eclipse.jetty.jaas.spi.…` class returns
  401 for every request (measured 2026-10-21). Since 4.6.0 (5630) the default names the new class, the inline
  `jaas_conf` is rewritten at render, and the start script `sed`s the old package to the new one in a `/tmp` copy of
  the mounted JAAS file (covers `jaas_conf_secret` too); the e2e knownIssue for upgrades from 4.1.0/3.2.0 is gone.
- **Kafbat is public by default with whatever auth its config secret carries** (5630): the README example uses a
  generated password and says to keep `auth:` while public. Inline `your-…` default passwords being working
  credentials is the separate 5.0.0 change (render-time `fail`), not in 4.6.0.
