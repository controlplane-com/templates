# Release Notes - Version 6.0.0

## What's New

- **Apache Kafka 4.4.0** (`apache/kafka:4.4.0`, was 3.9.1) for the brokers and the client workload, and in the Kafka Connect example. Every key and default of 5.0.0 is unchanged.
- **Rolling upgrade with your data**: the brokers restart one at a time on 4.4 with their topics and consumer group offsets. The chart does not raise `metadata.version`, so upgrading back to 5.0.0 works until you finalise the upgrade with `kafka-features.sh upgrade --release-version 4.4`. After that, 5.0.0 no longer starts on the data. See "Upgrading from 5.x" in the README.
- **Kafka 4 removed** the protocol versions of clients older than 2.1, MirrorMaker 1, and the Kafka Connect APIs deprecated in 3.x. Check your clients and connectors before upgrading.
- **Kafka Connect groups keep the `image` in their entry**: set `apache/kafka:4.4.0` and Kafka 4 plugin artifacts to move a group; one left on 3.9.1 keeps working.
- **Logs to stdout only on Kafka 4**: Kafka 4 logs through log4j2, and the image's stock configuration writes `server.log`, `controller.log`, `state-change.log` (and `connect.log` on Connect workers) under `/opt/kafka/logs`, never deleted. The brokers and Connect workers now start with stdout-only log4j2 configurations.
- **Images pinned**: Kafbat UI `ghcr.io/kafbat/kafka-ui:v1.5.1` (was unpinned); the deprecated Provectus UI (`kafka_ui`, off by default) now uses `kafka_ui.image`, `provectuslabs/kafka-ui:v0.7.2`, the image `latest` points to (the template used to ignore the value).
- Upgrading restarts the brokers, the client, the UI, the REST Proxy and the Kafka Connect workers.

# Release Notes - Version 5.0.0

## What's New

- **Published example passwords no longer run a new cluster**: the default broker passwords (`your-admin-password` and the others) and every password this chart's values comments or README have shown as an example work for anyone who can reach a listener. A new cluster (or a broker with an empty log directory: an added replica, a replaced volume set) now refuses to start while any broker password (inline or from `kafka.credentialsSecretName`) is one of them, and logs `REFUSING TO START` with the value keys, never the values. Every key and default is unchanged from 4.x.
- **Running clusters keep running**: a broker whose log directory already holds cluster data starts on an example password and logs a `WARNING` naming the keys, so an upgrade never takes a running cluster down. See "Upgrading from 4.x" in the README to change them. A plain `helm upgrade` (with `.Release.IsUpgrade`) refuses them before anything changes; `cpln helm upgrade` renders like `helm template` and relies on the broker check.
- **Refused at install and upgrade**: an example password on a public listener (set inline; one from the credentials secret refuses on a new cluster and logs `WARNING: PUBLIC LISTENER` on a broker that holds data), in REST Proxy `password_properties`, or in REST Proxy `jaas_conf` while the broker passwords come from a credentials secret (then `jaas_conf_secret` is required).
- **REST Proxy logs in with your admin password**: with inline broker passwords, a `jaas_conf` that still logs in with `your-admin-password` now uses the admin password set on the listener.
- The install wizard blocks example passwords on a new install, on a public listener and in the REST Proxy, and warns on an upgrade that keeps them.
- Upgrading restarts the brokers and the REST Proxy.

# Release Notes - Version 4.6.0

## What's New

- **Broker JMX is no longer reachable from other workloads**: JMX on `jmx_exporter.kafkaJmxPort` (5557) has no authentication, and in earlier versions any workload in the GVC could read and invoke the brokers' MBeans through it. The chart now sets `KAFKA_JMX_OPTS` so JMX listens on `127.0.0.1` only, and no longer declares the port on the broker workload. The JMX exporter sidecar reads it on loopback; its metrics on port 5556 are unchanged.
- External JMX tools that connected to port 5557 no longer connect: read the exporter's metrics on port 5556 instead. A `KAFKA_JMX_OPTS` set in `kafka.env` replaces the chart's.
- **REST Proxy basic auth works again with JAAS files from older versions**: the REST Proxy runs Jetty 12, which rejects the Jetty 9 login module class `org.eclipse.jetty.jaas.spi.PropertyFileLoginModule`, so every basic-auth user got `401`. The default `jaas_conf` now names `org.eclipse.jetty.security.jaas.spi.PropertyFileLoginModule`, and the proxy rewrites the old package to the new one at start, in `jaas_conf` and in a `jaas_conf_secret` alike, so values carried from 4.1.0 and older keep working without a change.
- **The REST Proxy image is pinned** to `confluentinc/cp-kafka-rest:8.4.1` (was `:latest`), so a redeploy no longer picks up a newer Confluent release by itself.
- **The Kafbat configuration example in the README uses a generated password**, and the README now says to keep the `auth:` block while the UI is public.
- Upgrading restarts the brokers and the REST Proxy.

# Release Notes - Version 4.5.1

## What's New

- **Connector credentials from Control Plane secrets**: list secrets under `secrets` on a `kafka_connectors` entry (for example ones the ESS template syncs from AWS Secrets Manager). Each is mounted on the workers under `/opt/kafka/secrets`, and Kafka's `dir` config provider resolves `${dir:/opt/kafka/secrets/NAME:KEY}` (dictionary) or `${dir:/opt/kafka/secrets:NAME}` (opaque) in worker properties and plugin configs. Connector configs in the REST API, the Kafka UI and Connect's config topic show only the placeholder. The provider reads nothing outside `/opt/kafka/secrets`, and needs a Kafka 3.8 or later image: an older tag is refused at install, and whatever the tag, the worker reads its Kafka version at start and stops with `FATAL` if it is older than 3.8 or cannot be read.
- `rest_auth_secret` is required with `secrets`: every REST API user can read the mounted secrets through a connector.
- At start the chart checks every reference: a connector reading a key its secret does not have is not created or updated, and the log names the key (never a value).
- **The `env` config provider no longer resolves `${env:CPLN_…}`** (the workload's Control Plane token is one): the chart sets `allowlist.pattern=(?!CPLN_).*` on every `EnvVarConfigProvider` of a Connect worker, and refuses a `config.providers.*.param.allowlist.pattern` of your own. Other variables resolve as before.
- **Worker config changes restart the workers by themselves**: a `cpln/checksum` tag on the Connect workload follows the worker properties, plugin configs and downloads. A changed secret value still needs `cpln workload force-redeployment`, also when ESS syncs it.
- **Connectors can no longer load config providers of their own**: every Kafka Connect worker starts with `-Dorg.apache.kafka.automatic.config.providers=none`, so a connector config that declares `config.providers` for its clients (`*.override.*`, MirrorMaker `source.*`/`target.*`) fails instead of reading the worker's environment or files. A `FileConfigProvider` or `DirectoryConfigProvider` you add in `connector_properties` is limited to `/opt/kafka/secrets` and the `extraVolumes` paths.
- **Worker property names with spaces, `\`, `=` or `:`, and values with a line break, a `\u` escape, a `\` next to `${` or a trailing `\`, are refused** for every Kafka Connect group: the worker's properties file would read them as different properties.
- **`key.converter` and `value.converter` are required** in a Kafka Connect group's `connector_properties`: a worker without them never started, while the install still reported success. The install wizard now fills both in for a new group (`StringConverter` and `ByteArrayConverter`).
- Off unless set: without `secrets` a worker is configured as in 4.5.0, apart from the limits above.
- Upgrading restarts the Kafka Connect replicas (and, as with any chart version change, the brokers).

# Release Notes - Version 4.5.0

## What's New

- **Kafka Connect REST API authentication**: set `rest_auth_secret` on a `kafka_connectors` entry to an opaque secret with one `username: password` line per user, and the REST API on port 8083 requires basic auth for every request. Without it, any client that reaches the port can read connector configs, including their credentials, and change connectors. The chart's own connector setup logs in as the first user. Other clients, such as the Kafka UI, need a username and password; the README has the Kafka UI example.
- Off unless set: without `rest_auth_secret` a worker is configured as in 4.4.1.
- Upgrading restarts the Kafka Connect replicas (and, as with any chart version change, the brokers).

# Release Notes - Version 4.4.1

## What's New

- **Kafka Connect workers on `apache/kafka:3.x` images no longer fill ephemeral storage with `connect.log`**: the worker log goes to stdout only (`cpln logs`), as the broker log does since 4.2.0. Earlier versions also wrote it to `/opt/kafka/logs/connect.log`, rolled every hour and never deleted, until the worker was evicted.
- Upgrading restarts the Kafka Connect replicas (and, as with any chart version change, the brokers).

# Release Notes - Version 4.4.0

## What's New

- **Every credential can come from a secret you create** (recommended). Inline passwords keep working exactly as before; nothing changes for a release until you set one of these:
  - `kafka.credentialsSecretName`: a dictionary secret with `inter-broker-password`, `controller-password` and one `<listener>-<username>-password` key per SASL admin and user. It replaces every broker password in values, and the health sidecar, Kafka exporter and Kafka UI read the admin password from it.
  - `kafka_rest_proxy.jaas_conf_secret` and `kafka_rest_proxy.password_properties_secret`: opaque secrets holding the REST Proxy's whole JAAS file and basic auth users file.
  - Kafka Connect workers can read their passwords from secrets through Kafka's `env` config provider; the README has an example.
- Changing a password in a secret takes effect after `cpln workload force-redeployment`.
- Upgrading from 4.3.0 with unchanged values renders the same configuration; as with any chart version change, the brokers restart.

# Release Notes - Version 4.3.0

## What's New

- **Kafka Connect waits for its plugins**: the fixed 60-second sleep is replaced by a wait for the plugin downloader to finish, so a slow download no longer leaves a connector missing or FAILED. Configure with `plugins_wait_timeout_seconds` (default 900; 0 waits forever) and `plugins_wait_timeout_action` (`start`, the default, starts without the missing plugins and logs a WARNING naming them; `restart` exits and waits again).
- **Atomic, idempotent plugin downloads**: artifacts are staged on the plugin volume, verified and renamed into place, so a restart never truncates a working plugin and skips everything already installed. Large archives no longer use the container's ephemeral storage.
- **Every artifact keeps its own file**: each artifact installs to `<plugin>/<key>/<file name>`, so a plugin with several `jar` artifacts gets all of them (earlier versions kept only the last one).
- **Files the chart did not download are never deleted**: the chart deletes only artifacts it downloaded and recorded, and nothing while an artifact has a configuration error. On the first start after upgrading, the chart's old `<plugin>/<plugin>.jar` files are moved to `.cpln-downloads/retired/`; directories extracted from archives by earlier versions are left in place and listed in the log.
- **Optional `sha256` per artifact**, verified before install.
- **New per-connector keys**: `plugins_redownload_token` (change it to download everything again), `downloader_image` (pinned to `busybox:1.37.0-musl`), `downloader_cpu` (default `80m`).
- **Artifact credentials stay with their host**: credentials in an artifact URL are sent only to that URL's host; a redirect to another host, such as a presigned storage URL, is followed without them. Earlier versions also sent them to the redirect target.
- **Credentials are no longer logged**: userinfo and query strings in artifact URLs are redacted, and the connector setup no longer prints connector configs or generated truststore passwords (it logs the config key names only). `verbose: true` no longer traces the setup script; it only adds downloader detail.
- **A degraded start is not repeated**: once Kafka Connect has started without some plugins on a replica, a restart of only its container starts at once instead of waiting the full timeout again.
- **Fixes**: the connector setup no longer reports "created successfully" when the create request failed (it now retries), and the downloader exits promptly on shutdown.
- Upgrading restarts the Kafka Connect replicas (and, as with any chart version change, the brokers). The first start downloads every plugin again while Kafka Connect waits.

# Release Notes - Version 4.2.0

## What's New

- **Brokers no longer fill ephemeral storage with `server.log`**: for official `apache/kafka:3.x.y` images the broker now sets `KAFKA_LOG4J_ROOT_LOGLEVEL=INFO`, so the main broker log goes to stdout only.
  - Earlier versions also wrote a copy of every line to `/opt/kafka/logs/server.log`, rolled every hour and never deleted. That directory is on the container filesystem, so long-running brokers eventually hit the ephemeral-storage limit (1Gi per CPU core) and were evicted, often several at once. Nothing is lost: the file was a duplicate of stdout, which `cpln logs` already collects.
  - The small per-component logs and the size-capped JVM GC log still go to `/opt/kafka/logs`, as before.
  - A non-empty `KAFKA_LOG4J_ROOT_LOGLEVEL` in `kafka.env` takes precedence. Other images (4.x, custom, digest-only) are left unchanged.
  - Upgrading rolls the brokers one at a time.

# Release Notes - Version 4.1.0

## What's New

- **Rack-aware fetching to cut cross-zone traffic (KIP-392)**: The Kafka cluster now supports rack awareness so consumers can read from a same-zone replica instead of always the (possibly cross-zone) partition leader, reducing cross-zone data-transfer cost in multi-zone deployments. Configured under the new `kafka.rackAwareness` section in `values.yaml`. **AWS-only**, and **disabled by default** (`enabled: false`) — it depends on the `AWS_ZONE_ID` env var, which is only present on AWS locations, so enabling it elsewhere just emits dead config.
  - Each broker advertises its AWS availability-zone ID as `broker.rack`. The value is read at pod startup from the `AWS_ZONE_ID` env var (injected into the broker pod from the node's `topology.k8s.aws/zone-id` label, e.g. `usw2-az2`) and applied via `kafka_conf_set` in the init script.
  - The brokers run `replica.selector.class=org.apache.kafka.common.replica.RackAwareReplicaSelector` so a consumer that sets `client.rack` to its own zone ID is served by an in-sync replica in the same zone.
  - **Client-side requirement**: consumers must set `client.rack=<their AWS zone ID>` (e.g. `usw2-az2`) to benefit — this is the client's responsibility. Producers and inter-broker replication are unaffected; only consumer fetches become zone-local.
  - **Non-AWS behavior**: when `AWS_ZONE_ID` is absent, `broker.rack` is left unset and the selector transparently falls back to leader-only fetches (topic creation never fails on partial rack info). If the feature is enabled anyway on such a location, the init script logs an `INFO` line noting `broker.rack` was left unset. Keep it disabled off AWS.
  - Most beneficial when brokers are actually spread across zones (see `kafka.multiZone`).

- **Custom tags for Kafka Connect workloads**: The `kafka_connectors` entry now accepts an optional `tags` map that is rendered on the connector workload resource. This lets users set platform-level tags such as `cpln/largeDisk: 'true'` without modifying the template.

- **Importable (externally-managed) log volume sets**: The Kafka cluster can now mount log volume sets that are managed **outside** the chart, via the new `kafka.volumes.logs.externalVolumeSets` list (one entry per `kafka.logDirs`, same order; empty string = keep chart-managed). By default the chart continues to create and manage volume sets named `<release-name>-logs-<index>` (e.g. `kafka-logs-0`).
  - For each non-empty entry the chart does **not** emit a `kind: volumeset` resource — it only points the broker workload's mount at that existing volume set by name and leaves its data and settings untouched. This is what lets a cluster whose data lives in out-of-band volume sets — e.g. ones renamed with a `-fresh` suffix during incident recovery — upgrade without the chart trying to adopt them (which would fail the `cpln/release` ownership tag) or provisioning new empty ones under the default names and dropping the data.
  - Names resolve through a single `kafka.volumeSetName` helper used by **both** the volume set definitions and the workload mount URIs, so the two can never drift apart.
  - If `externalVolumeSets` is set, chart rendering fails unless its length exactly matches the number of `kafka.logDirs`, preventing a partial list from silently leaving a log dir chart-managed and mounting a new empty volume set for it.

# Release Notes - Version 3.5.0

## What's New

- **Kafka Cluster Parallel Scaling Policy**: Changed the default `scalingPolicy` for the Kafka cluster stateful workload from `OrderedReady` to `Parallel`

# Release Notes - Version 4.0.2

## What's New

- **REST Proxy: Comment out default `password_properties`**: The sample `password_properties` block in `kafka_rest_proxy` is now commented out by default so it no longer merges into the secret when deploying with custom values.

# Release Notes - Version 4.0.0

## What's New

- **kafka-orchestrator sidecar for accurate readiness**: The Kafka cluster workload now runs `ghcr.io/controlplane-com/kafka-orchestrator` as a sidecar container. The sidecar exposes an HTTP `/health/ready` endpoint that validates broker registration, controller election, under-replicated partition count, and log-directory health using franz-go — a much stronger readiness signal than the previous TCP-socket check on port 9093.
  - Sidecar readiness probe: `httpGet /health/ready` on port 8080
  - Prometheus metrics exposed at `/metrics` (cgroup memory and OOM-risk ratios)
  - SASL credentials are wired automatically from the configured listener (default: `client`)
  - The kafka container's existing TCP probes on port 9093 are preserved; workload readiness is now gated on both probes passing
  - Configurable under the new `kafka_orchestrator:` section in `values.yaml`; set to `null` or comment out to disable the sidecar

- **Graceful broker shutdown**: The kafka container's `terminationGracePeriodSeconds` is now exposed via `kafka.terminationGracePeriodSeconds` in `values.yaml` (default `600` seconds, up from the previous hardcoded `30`). Brokers carrying large amounts of data now have time to complete `controlled.shutdown` (leadership transfer + log flush) before SIGKILL.

- **Init script signal propagation**: The kafka container's bash wrapper now `exec`s into `/tmp/kafka-init.sh`, which already `exec`s into the Kafka run script. PID 1 is now the Kafka JVM itself, so SIGTERM from Control Plane reaches the broker directly and triggers `controlled.shutdown` instead of being absorbed by the bash wrapper.

- **Suppressed Control Plane's default preStop drain delay (all four containers)**: Control Plane's default container lifecycle injects a `preStop sleep $((terminationGracePeriodSeconds / 2))` on **every** container (the actuator's `getLifecycle` runs per-container in the `for...containers` loop in `workloadDeployment.ts:246-258`). For our 600s grace period that means a 300s idle preStop on each of `kafka`, `kafka-orchestrator`, `kafka-exporter`, and `jmx-exporter`. The drain delay is intended for L7 envoy/ingress connections, none of which apply to a kafka stateful workload — clients reconnect via Metadata refresh, inter-broker traffic is handled by `controlled.shutdown`'s leadership transfer, and the prometheus-scrape sidecars have no draining semantics. All four containers now declare an explicit no-op `preStop: exec: ['true']`, suppressing the default on each. Net effect: the entire pod terminates in seconds (bounded by the kafka container's `controlled.shutdown`), not 300s+ of useless sleep on three sidecars holding the pod hostage.

- **`cpln/publishNotReadyAddresses=true` on the Kafka cluster workload**: Required so the headless Service exposes not-yet-Ready broker pods in DNS, which is what lets the KRaft controller quorum form on cold start (or after suspend/unsuspend). Earlier versions of the chart got away with this missing because the Kafka container's TCP probe on 9093 briefly flickered Ready every crash-loop iteration, just long enough to publish endpoints. The new kafka-orchestrator sidecar's `/health/ready` probe (correctly) requires actual cluster health, which closes that race — making the tag mandatory rather than optional. Without it, pods crash-loop with `UnknownHostException: etl-cluster-N.etl-cluster:9093`.

- **Reliability and recovery defaults in `server.properties`**: The chart now emits the following defaults in the broker config (each can be overridden via `kafka.extra_configurations`):
  - `default.replication.factor` — auto-derived as `min(3, kafka.replicas)`; clamps correctly when scaling below 3 replicas
  - `min.insync.replicas` — auto-derived as `max(1, default.replication.factor - 1)`
  - `controlled.shutdown.enable=true`, `controlled.shutdown.max.retries=3`, `controlled.shutdown.retry.backoff.ms=5000` — clean shutdown with retry on leadership-transfer failures
  - `unclean.leader.election.enable=false` — never promote out-of-sync replicas; prevents data loss
  - `num.recovery.threads.per.data.dir` — auto-derived as `8 * ceil(cores)` from `kafka.cpu` (e.g. `1000m` → 8, `2000m` → 16, `4` → 32). Recovery only runs after a *dirty* shutdown; a clean `controlled.shutdown` (now achievable thanks to the grace-period and signal-propagation fixes above) skips it entirely.
  - `num.replica.fetchers=4` — faster follower replication so brokers rejoin the ISR quickly after transient outages

# Release Notes - Version 3.4.0

## What's New

- **Kafka Connect Init Script: Bulletproof TLS/Truststore Handling**: The connector init script no longer crashes when TLS certificate download fails (e.g. ClickHouse Cloud IP allowlist blocking the TLS handshake)
  - Certificate download failure (`openssl s_client`) is now non-fatal — logs a visible WARNING and continues
  - Truststore creation (`cp cacerts`) is guarded: skipped gracefully if the Java `cacerts` file is missing
  - Truststore password change (`keytool -storepasswd`) failure is non-fatal — logs a WARNING and continues
  - Certificate import (`keytool -import`) is skipped if the downloaded cert file is empty, preventing a hard crash from an invalid X.509 input
  - All failure paths log a clearly visible WARNING to stdout for easier future troubleshooting
  - **Impact**: Previously, a single TLS failure in any connector's truststore setup would kill the entire `setup_connectors` process, preventing all subsequent connectors from being created or updated

- **Kafka Connect Init Script: Reliable Connector Update via PUT**: Fixed connector config updates silently failing
  - `Content-Length` header now correctly trimmed of whitespace (`wc -c | xargs`) to prevent malformed HTTP requests
  - HTTP response is captured and logged; non-2xx responses are reported as ERROR to stdout
  - **Impact**: Connector configuration updates (e.g. `flush.size`) were silently dropped due to a malformed PUT request

# Release Notes - Version 3.3.0

## What's New

- **Kafka Connect Dynamic Advertised Hostname**: Added automatic configuration of `rest.advertised.host.name` for distributed workers
  - Enables proper worker-to-worker communication in multi-replica Kafka Connect deployments
  - Dynamically sets hostname based on pod ID and workload name

# Release Notes - Version 3.2.0

## What's New

- **Drop Metrics**: Added support to filter metrics on the kafka-exporter and jmx-exporter containers
  - Include regex patterns that drop all matching metrics

# Release Notes - Version 3.1.1

## What's New

- **Kafka Connect Plugin Downloader Improvements**: Enhanced the plugin download script with JFrog Artifactory support
  - Added automatic redirect handling for JFrog URLs with embedded credentials (`user:token@*.jfrog.io`)
  - Two-step download process: extracts pre-signed URL from redirect, then downloads from the resolved location
  - Fallback to direct download if redirect extraction fails
  - Improved filename handling using plugin names instead of URL basename (avoids issues with query parameters in signed URLs)
  - **Backward Compatible**: Non-JFrog URLs continue to work as before

- **Kafka Connect Secret Naming**: Shortened secret names to avoid hitting the 64 character limit
  - Changed `-distributed-properties` suffix to `-config`
  - Example: `kafka-connect-my-connector-distributed-properties` → `kafka-connect-my-connector-config`

# Release Notes - Version 3.1.0

## What's New

- **Direct Replica Routing for Public Listeners**: Added support for new domain routing mode with automatic replica endpoint generation
  - This direct replica routing method allows publicly exposed Kafka clusters running on multi-AZ to route traffic effectively to the correct zone and reduce cross-zone traffic costs
  - **Note**: Requires `Multi Zone` setting to be enabled on the GVC's Load Balancer configuration (this must be configured separately outside of this template)
  - New optional `directReplicaRouting` configuration for public listeners
  - When enabled, creates a single domain with DNS01 certificate challenge
  - Platform automatically generates location-aware replica-specific endpoints in format: `{replica-name}-{location}.{publicAddress}:{containerPort}`
  - Example endpoints: `kafka-cluster-0-aws-us-east-1.kafka.example.com:9095`, `kafka-cluster-1-aws-us-east-1.kafka.example.com:9095`
  - **Backward Compatible**: Existing configurations without `directReplicaRouting` continue using the legacy multi-port approach (ports 3000-300X) when `publicAddress` is provided at the listener level
  
- **Kafka Connect Volume Configuration**: Added configurable volume settings for Kafka Connect, including:
  - `initialCapacity`: Configure initial volume size (default: 10 GB)
  - `performanceClass`: Choose between `general-purpose-ssd` or `high-throughput-ssd` (default: general-purpose-ssd)
  - `fileSystemType`: Select `ext4` or `xfs` (default: ext4)
  - `snapshots`: Configure snapshot settings with `createFinalSnapshot`, `retentionDuration`, and optional `schedule`
  - `customEncryption`: Optional AWS KMS encryption support for volumes
  - **Backward Compatible**: Existing deployments without volume configuration will continue to work with the same default values

# Release Notes - Version 3.0.0

A major update due to the deprecation of Bitnami public images support and migration to Apache upstream images.

## What's New

- Deprecated support for Bitnami images for Kafka and Kafka Connect. The template now supports and has been tested with Apache Kafka upstream images.
- Kafka Connect improvement: updating configurations of existing plugins results in faster startup of Kafka Connect.
- Custom encryption setting for Kafka volume set


