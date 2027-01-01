# RabbitMQ

RabbitMQ is a message broker that queues, routes and delivers messages between your services over AMQP 0-9-1. This template deploys a single-node broker with the management plugin, backed by a persistent volume so queues and messages survive a restart.

## Architecture

- **Workload** — a `stateful` RabbitMQ workload running the official `rabbitmq:4.4.2-management` image, serving AMQP on 5672, the management UI on 15672 and Prometheus metrics on 15692.
- **Volume set** — persistent storage mounted at `/var/lib/rabbitmq` holding the message store, queue definitions, the user database and the Erlang cookie.
- **Config secret** — an `opaque` secret rendered into `/etc/rabbitmq/rabbitmq.conf` carrying the AMQP listener port and the permit for non-durable, non-exclusive queues (see Upgrading).
- **Identity + policy** — a workload identity granted `reveal` on exactly the config secret and your credentials secret, and nothing else.

## Prerequisites

**A `dictionary` secret holding the RabbitMQ default user.** These are not just the management-UI login — they are the AMQP credentials every producer and consumer puts in its connection string, so they never belong in a values file. Create the secret **before you install**:

```bash
cpln secret create-dictionary \
  --name my-rabbitmq-credentials \
  --entry username=rabbitmq \
  --entry password="$(openssl rand -hex 24)"
```

Read the generated password back with `cpln secret reveal my-rabbitmq-credentials -o yaml` — plain `reveal` prints only the metadata table.

Then set `credentialsSecretName` to that name. Nothing else is required for a default install.

## Configuration

**Credentials** — names the prerequisite secret above:
```yaml
credentialsSecretName: my-rabbitmq-credentials  # dictionary secret with `username` and `password`
```

**Image**:
```yaml
image:
  repository: rabbitmq:4.4.2-management
```

**Resources** — CPU and memory limits for the broker:
```yaml
memory: 512Mi # RabbitMQ blocks publishers at 0.6 of this; keep it at 512Mi or more
cpu: 200m

timeoutSeconds: 30 # inbound request timeout in seconds
```

**Internal access** — which workloads may reach the broker. External inbound is always closed:
```yaml
internalAccess:
  type: same-gvc # options: none, same-gvc (recommended), same-org
```

**RabbitMQ configuration** — rendered into `rabbitmq.conf`:
```yaml
rabbitmq_conf:
  listeners_tcp_default: 5672 # AMQP listener port

env:
  RABBITMQ_CONFIG_FILE: /etc/rabbitmq/rabbitmq.conf
```

**Storage** — the persistent volume backing `/var/lib/rabbitmq`:
```yaml
volumeset:
  volume:
      initialCapacity: 10 # In Gigabytes. For high-throughput-ssd minimum is '1000'
      fileSystemType: ext4 # ext4 / xfs
      performanceClass: general-purpose-ssd # high-throughput-ssd / general-purpose-ssd
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

## Connecting

| What | Where | Credentials |
|---|---|---|
| AMQP | `amqp://USERNAME:PASSWORD@RELEASE_NAME-rabbitmq.GVC_NAME.cpln.local:5672/` | `username` / `password` from your credentials secret |
| Management UI | `http://RELEASE_NAME-rabbitmq.GVC_NAME.cpln.local:15672` | same |
| Prometheus metrics | `http://RELEASE_NAME-rabbitmq.GVC_NAME.cpln.local:15692/metrics` | none |
| Public endpoint | not exposed — internal only | — |

The short name `RELEASE_NAME-rabbitmq` also resolves inside the same GVC.

To open the management UI in a browser from your laptop, tunnel to it — no public exposure required:

```bash
cpln port-forward RELEASE_NAME-rabbitmq 15672:15672 --gvc GVC_NAME
# then browse http://localhost:15672
```

## Upgrading

**From 2.0.0:** 2.1.0 moves RabbitMQ from 4.2.9 to 4.4.2. Community support for 4.2 has ended, and 4.4.2 carries the security fixes. Keep the same values file and secret; queues, messages and users carry over.

RabbitMQ moves to 4.4 only from 4.2 with every stable feature flag enabled. 2.0.0 enables them each time the node starts, so check rather than assume: every flag whose stability is `stable` must show `enabled`.

```bash
cpln workload exec RELEASE_NAME-rabbitmq --gvc GVC_NAME -- rabbitmq-diagnostics server_version
cpln workload exec RELEASE_NAME-rabbitmq --gvc GVC_NAME -- rabbitmqctl list_feature_flags name state stability
```

If the version is not 4.2, upgrade to 2.0.0 first (a release on 1.x goes to 1.4.0, then 2.0.0, then 2.1.0; RabbitMQ refuses to start 4.4 on data from 4.1 or older). If a stable flag is `disabled`, run `rabbitmqctl enable_feature_flag all` the same way.

The upgrade is one-way: RabbitMQ 4.4 rewrites classic queue files in a format 4.2 cannot read. Snapshot the volume first:

```bash
cpln volumeset snapshot create RELEASE_NAME-rabbitmq-vs --gvc GVC_NAME --snapshot-name before-2-1-0
cpln volumeset snapshot get RELEASE_NAME-rabbitmq-vs --gvc GVC_NAME
```

Wait until its stage is `Completed`, then upgrade. To go back, find the revision to return to with `cpln helm history RELEASE_NAME --gvc GVC_NAME`, then stop the workload, restore the snapshot and roll back:

```bash
cpln workload stop RELEASE_NAME-rabbitmq --gvc GVC_NAME
cpln volumeset snapshot restore RELEASE_NAME-rabbitmq-vs --gvc GVC_NAME --snapshot-name before-2-1-0 --location LOCATION_NAME --volume-index 0
cpln helm rollback RELEASE_NAME REVISION --gvc GVC_NAME
```

What changes for clients and scripts in RabbitMQ 4.3 and 4.4:
- Non-durable (transient) queues that are not exclusive keep working: RabbitMQ 4.3 and later refuse them by default, and this chart permits them in `rabbitmq.conf` (`deprecated_features.permit.transient_nonexcl_queues = true`). As before, they are gone after a restart; declare queues durable, or use quorum queues, where messages must survive.
- Global QoS (`basic.qos` with `global=true`) and the `queue_master_locator` queue argument and policy key are refused. Use per-consumer prefetch, and drop `queue_master_locator` from declarations and policies.
- Classic queues are version 2 only: a declaration or policy asking for version 1 (`x-queue-version: 1`) or for `x-queue-mode` is refused. Remove those arguments.
- Management HTTP API: `GET /api/auth` is removed, and `/api/auth/hash_password` takes POST instead of GET.

**From 1.4.0:** upgrade to 2.0.0 first, then to 2.1.0. 2.0.0 moves RabbitMQ from 3.13.7 to 4.2.9 (4.2 is the furthest 3.13 can move in one step). The default `memory` rises from 250Mi to 512Mi, because 2.0.0 sets RabbitMQ's memory alarm from `memory` and an idle 4.2 broker is over the alarm at 250Mi; if you set `memory` yourself, raise it to 512Mi or more. Queues, messages and users carry over. Once the upgraded node is running it turns on every stable feature flag, as a new 4.2 node has, including the Khepri metadata store. After that the data cannot run on 3.13 again.

RabbitMQ moves to 4.2 only from 3.13 with every stable feature flag enabled. Confirm the running broker is on 3.13 (if it is older, upgrade to 1.4.0 first), then enable the flags:

```bash
cpln workload exec RELEASE_NAME-rabbitmq --gvc GVC_NAME -- rabbitmq-diagnostics server_version
cpln workload exec RELEASE_NAME-rabbitmq --gvc GVC_NAME -- rabbitmqctl enable_feature_flag all
```

Snapshot the volume as above (name it `before-2-0-0`) before you upgrade to 2.0.0. RabbitMQ 4.x removes classic queue mirroring (it never applied to this single-node broker), and the image's `rabbitmqadmin` is version 2, with a new command syntax (`rabbitmqadmin --non-interactive -u USERNAME -p PASSWORD list queues`); scripts written for the old Python `rabbitmqadmin` need updating. `rabbitmqctl` and `rabbitmq-diagnostics` are unchanged.

**From 1.1.x:** 1.2.0 takes the default user from the credentials secret instead of `rabbitmq_conf.default_user`/`default_pass`, replaces the `firewall` block with `internalAccess.type`, and removes `diskCapacity` (it was never read). Drop those keys from your values, or the upgrade is refused before anything changes.

1. Read the user the broker already has, because the upgrade rewrites the secret that holds it (`default_user` and `default_pass` lines):

   ```bash
   cpln secret reveal RELEASE_NAME-rabbitmq-config -o yaml
   ```

2. Create the credentials secret ([Prerequisites](#prerequisites)) with that same username, then upgrade with `credentialsSecretName` set.
3. The broker keeps its existing user and password, since the default user is written on first boot only. If the old password was the published default `changeMe`, or you put a new one in the secret, set it on the broker:

   ```bash
   cpln workload exec RELEASE_NAME-rabbitmq --gvc GVC_NAME --container rabbitmq -- rabbitmqctl change_password USERNAME 'NEW-PASSWORD'
   ```

**From 1.0.0:** do not upgrade in place. 1.1.0 renamed every resource, including the volume set, so an upgrade deletes the volume set and every message on it. Install a new release and move your clients to it.

## Important Notes

- The credentials secret must exist **before** you install. If it does not, the deployment wedges **silently** — `cpln logs` returns zero lines. The only diagnostic is `cpln workload get-deployments RELEASE_NAME-rabbitmq --gvc GVC_NAME -o yaml`, under `status.versions[].message`. Once you create the secret the deployment recovers on its own within about 10 minutes, or faster if you force a redeployment of the workload.
- The default user is written into the RabbitMQ database on **first boot only**. Changing the secret afterwards does not change the broker's credentials — rotate with `rabbitmqctl change_password`, or uninstall (which deletes the volume set and all messages) and reinstall.
- This broker is reachable inside the GVC only; there is no public-access knob. Use `cpln port-forward` for the management UI.
- A change to `internalAccess.type` takes up to a couple of minutes to propagate — re-test before concluding it did not apply.
- Single node, single replica: an upgrade or a reschedule is a short outage for every connected client, so give your producers and consumers a reconnect policy.
- Queue data lives on the volume set and survives redeploys; `cpln helm uninstall` deletes it.
- RabbitMQ blocks every publisher once it uses 0.6 of `memory` (the memory alarm), and an idle broker already uses about 165 MB, so keep `memory` at 512Mi or more. Consumers keep running while the alarm is on.
- Every stable feature flag is enabled each time the node starts, so a node upgraded from an earlier release series matches a new one and the next series can start on it.
- **Do not `helm upgrade` from 1.0.0.** 1.1.0 renamed the workload and volume set (`RELEASE_NAME` → `RELEASE_NAME-rabbitmq` and `RELEASE_NAME-rabbitmq-vs`), so an in-place upgrade starts the broker on a new, empty volume and removes the old one, with every queued message. Install a new release of this version instead, move producers and consumers over once the old queues have drained, then remove the old release.
- **Upgrading from 1.2.0 or earlier turns on daily volume snapshots.** Earlier versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` to keep them off.

## Links

- [RabbitMQ documentation](https://www.rabbitmq.com/docs)
- [Configuration reference (`rabbitmq.conf`)](https://www.rabbitmq.com/docs/configure)
- [Management plugin](https://www.rabbitmq.com/docs/management)
- [Prometheus metrics plugin](https://www.rabbitmq.com/docs/prometheus)
- [Official Docker image](https://hub.docker.com/_/rabbitmq)
