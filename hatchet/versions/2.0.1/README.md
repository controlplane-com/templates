# Hatchet

> **Upgrading from 1.x:** the highly available database's members and etcd stop accepting connections from outside
> the release, and Patroni's REST API needs a password for changes — see [Upgrading from 1.x](#upgrading-from-1x).

This app deploys [Hatchet](https://hatchet.run/), the open-source (MIT) task queue and durable workflow engine: your code defines tasks and workflows with the Python, TypeScript, Go or Ruby SDK, and Hatchet queues, retries, schedules and records every run. The template runs the Hatchet engine, its REST API and dashboard on a highly available PostgreSQL by default. Your workers are your own code and connect to the engine over gRPC.

## Architecture

- **Engine** (`RELEASE_NAME-hatchet-engine`): standard workload serving gRPC to workers on port 7070. Replicas share only the database, so they are interchangeable (`engine.replicas`, 1-3). A `bootstrap` sidecar applies database migrations, creates the admin account on first boot and holds the `hatchet-admin` CLI.
- **Dashboard** (`RELEASE_NAME-hatchet`): standard workload serving the web dashboard and REST API on port 80, public by default with login required. Self-signup is off.
- **Example worker** (`RELEASE_NAME-hatchet-example-worker`, optional, off by default): Hatchet's load-test worker, which creates its own API token and registers sample workflows. It starts no runs itself: trigger one from the dashboard's Workflows page to watch it end to end.
- **PostgreSQL (HA, default)**: the `postgres-highly-available` template (PostgreSQL 18): 3 Patroni replicas, 3 etcd replicas and an HAProxy leader endpoint Hatchet connects through. Hatchet also uses it as its message queue. The members and etcd accept connections only from the release's own database workloads.
- **PostgreSQL (single instance, optional)**: the `postgres` template (PostgreSQL 19) for development or lighter installs.
- **Identity + policy**: `reveal` on exactly the prerequisite secrets.
- Every task, run, event and account lives in PostgreSQL; the Hatchet workloads are stateless.

## Prerequisites

**Three dictionary secrets must exist BEFORE you install.** Secret names are org-wide, so give each release its own.

**1. Encryption keys.** Hatchet encrypts stored secrets and signs API tokens with [Tink](https://developers.google.com/tink) keysets that only its own CLI creates. Generate them with Docker, then create the secret:

```bash
mkdir hatchet-keys
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD/hatchet-keys:/k" \
  ghcr.io/hatchet-dev/hatchet/hatchet-admin:v0.120.24 \
  /hatchet/hatchet-admin keyset create-local-keys --key-dir /k
cpln secret create-dictionary --name my-hatchet-keys \
  --entry masterKeyset="$(cat hatchet-keys/master.key)" \
  --entry jwtPrivateKeyset="$(cat hatchet-keys/private_ec256.key)" \
  --entry jwtPublicKeyset="$(cat hatchet-keys/public_ec256.key)" \
  --entry cookieSecrets="$(openssl rand -hex 16) $(openssl rand -hex 16)"
```

Keep `hatchet-keys/` somewhere safe. **Never change this secret after install**: a new keyset invalidates every API token and every value Hatchet has encrypted.

**2. Admin account and 3. database credentials.** Hatchet creates the dashboard login from the admin secret on first boot (the password needs 8-64 characters with an upper-case letter, a lower-case letter and a digit). The bundled PostgreSQL initializes with the database credentials and Hatchet connects with them:

```bash
cpln secret create-dictionary --name my-hatchet-admin \
  --entry email=admin@example.com \
  --entry password="Hx7$(openssl rand -hex 16)"
cpln secret create-dictionary --name my-hatchet-db-credentials \
  --entry username=hatchet \
  --entry password="$(openssl rand -hex 32)" \
  --entry database=hatchet
```

**If a secret does not exist at install time, the deployment waits silently.** A missing database secret holds the database and the dashboard as well as the engine. The only signal is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-hatchet-engine --gvc GVC_NAME -o yaml`. Create the secret; the workloads recover on their own within about 10 minutes, or immediately with `cpln workload force-redeployment WORKLOAD_NAME --gvc GVC_NAME` on each waiting workload. A malformed admin or keys secret stops the `bootstrap` container with a `FATAL:` line naming the problem.

**Email (optional):** an SMTP server. If it needs authentication, a dictionary secret with `username` and `password`, named in `smtp.credentialsSecretName`.

## Configuration

### Hatchet

```yaml
images:
  tag: v0.120.24
engine:
  replicas: 1 # 1-3. 2+ keeps tasks dispatching while a replica restarts (README Important Notes)
  resources: {minCpu: 250m, minMemory: 512Mi, maxCpu: 1000m, maxMemory: 1Gi}
  publicAccess:
    enabled: false # true: workers anywhere connect to the engine's canonical endpoint on :443 over TLS (README Connecting)
    allowedCIDRs: [0.0.0.0/0] # IP ranges allowed to reach the public engine; every call still needs an API token
dashboard:
  replicas: 1 # 1-2
  resources: {minCpu: 100m, minMemory: 256Mi, maxCpu: 500m, maxMemory: 512Mi}
  publicAccess:
    enabled: true # signup is off: only accounts you create can log in. false = API reachable internally only, no browser login
    allowedCIDRs: [0.0.0.0/0] # IP ranges allowed to open the dashboard
exampleWorker:
  enabled: false
internalAccess: # internal firewall for the engine (gRPC :7070) and dashboard (:80)
  type: same-gvc # options: none, same-gvc, same-org, workload-list; this chart's own workloads are always allowed
  workloads: [] # used with workload-list
```

Upgrade `images.tag` forward only: Hatchet's database migrations are one-way.

### Secrets

```yaml
admin:
  secretName: my-hatchet-admin # email + password, read on first boot only
keys:
  secretName: my-hatchet-keys # never change after install
```

The database credentials secret is named under `postgresHA.config` / `postgres.config` (Database below).

### Email

```yaml
smtp:
  enabled: false
  serverAddress: change-me-smtp.example.com:587 # host:port; STARTTLS is used when the server offers it
  fromEmail: change-me@example.com
  fromName: Hatchet
  supportEmail: change-me@example.com
  credentialsSecretName: ""
```

### Database

Highly available PostgreSQL is the default. Set `postgresHA.enabled: false` and `postgres.enabled: true` for a single instance:

```yaml
postgresHA:
  enabled: true
  image: controlplanecorporation/patroni-postgres:0.9 # PostgreSQL 18 for new clusters
  config:
    credentialsSecretName: my-hatchet-db-credentials
  replicas: 3
  volumeset:
    capacity: 10 # initial capacity in GiB per replica (minimum is 10)
postgres:
  enabled: false
  image: postgres:19
  resources: {minCpu: 250m, minMemory: 512Mi, maxCpu: 1, maxMemory: 1Gi}
  config:
    credentialsSecretName: my-hatchet-db-credentials
  volumeset:
    capacity: 10 # initial capacity in GiB (minimum is 10)
```

Every other key under `postgresHA` and `postgres`, including `backup`, passes through to the [postgres-highly-available](https://docs.controlplane.com/template-catalog/templates/postgres-highly-available) and [postgres](https://docs.controlplane.com/template-catalog/templates/postgres) templates. PgBouncer must stay off (Hatchet's queue relies on LISTEN/NOTIFY), and the chart refuses to render with it on.

## Connecting

| Who | Where |
|---|---|
| You, in a browser | The dashboard's canonical endpoint: `cpln workload get RELEASE_NAME-hatchet --gvc GVC_NAME -o yaml` (`status.canonicalEndpoint`). Log in with the admin secret's `email` and `password`. |
| Workers in the same GVC | `HATCHET_CLIENT_HOST_PORT=RELEASE_NAME-hatchet-engine.GVC_NAME.cpln.local:7070` and `HATCHET_CLIENT_TLS_STRATEGY=none` (the platform encrypts the hop) |
| Workers elsewhere | With `engine.publicAccess.enabled: true`: the engine's canonical endpoint on port 443 with the SDK's default TLS |
| Services calling the REST API internally | `http://RELEASE_NAME-hatchet.GVC_NAME.cpln.local/api/v1/...` with an API token |

**API tokens.** Workers authenticate with `HATCHET_CLIENT_TOKEN`. Create one in the dashboard (Settings → API Tokens), or from the CLI:

```bash
cpln workload exec RELEASE_NAME-hatchet-engine --gvc GVC_NAME --container bootstrap -- \
  hatchet-admin token create --tenant-id 707d0855-80ab-4e1f-a156-f1c4546cbf52 --name my-worker --expiresIn 8760h
```

A token carries the engine address workers dial. After changing `engine.publicAccess.enabled`, create new tokens, or set `HATCHET_CLIENT_HOST_PORT` on the worker.

**Team members and the admin password.** Signup is off. To add a member, create their account with a temporary password (first command), then invite them from Settings → Members; they log in, accept the invite and change their password under account settings. The admin secret is read on first boot only; reset any password with the second command (it also signs out every session of that user):

```bash
cpln workload exec RELEASE_NAME-hatchet-engine --gvc GVC_NAME --container bootstrap -- \
  bash -c 'ADMIN_EMAIL=member@example.com ADMIN_PASSWORD=Temp0rary-Passw0rd hatchet-admin seed'
cpln workload exec RELEASE_NAME-hatchet-engine --gvc GVC_NAME --container bootstrap -- \
  bash -c "printf '%s' 'NEW_PASSWORD' | hatchet-admin user set-password --email admin@example.com --password-stdin"
```

## Upgrading from 2.0.0

2.0.1 moves the bundled high-availability database to `postgres-highly-available` 4.0.2, whose proxy runs HAProxy 3.0.33 (2.9 is end of life and carries the critical CVE-2026-55203) and whose optional PgBouncer runs 1.25.2 (CVE-2026-6665). Hatchet, your values and your data are unchanged; `helm upgrade` in place. With `postgresHA.enabled: true` (the default) the database members restart one at a time, so writes pause briefly while the leader changes.

## Upgrading from 1.x

2.0.0 moves the highly available database to `postgres-highly-available` 4.0.0 and the single-instance one to `postgres` 4.2.0, in place: same data, credentials and endpoints. No new secret or value is needed.

- **HA mode: the members and etcd accept connections only from this release's own database workloads** (the members, HAProxy and, when on, the logical backup). Hatchet already connects through `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` and is unaffected. Anything else that connected to a member directly (`replica-N.RELEASE_NAME-postgres-ha…:5432`) or to etcd stops working: point it at the HAProxy endpoint before you upgrade. `postgresHA.internal_access` now governs only HAProxy; a value under `postgresHA.etcd.internal_access` is ignored. The firewall change takes from about 30 seconds to 10 minutes to apply everywhere.
- **HA mode: Patroni's REST API on port 8008 needs basic auth for every change** (user `patroni`, the `password` key of your database credentials secret). Reads such as `/cluster` stay open. Inside a member, `patronictl -c /tmp/patroni_config.yml` uses those credentials for you, for example `cpln workload exec RELEASE_NAME-postgres-ha --gvc GVC_NAME --container patroni-postgres -- patronictl -c /tmp/patroni_config.yml list`.
- **HA mode: the members restart one after another**, so writes pause briefly while the leader changes; the engine and dashboard reconnect by themselves.
- **Single-instance mode: backups are verified** (each upload is read back and checked against a manifest), and the backup job needs less. Your current backup credential keeps working; to tighten it, see "Upgrading to 4.2.0" in the [postgres README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential).

## Important Notes

- **Clients outside Hatchet reach the HA database only through `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432`:** the members and etcd accept only this release's own database workloads. Patroni REST API changes need the database secret's `password` (user `patroni`); `patronictl -c /tmp/patroni_config.yml` inside a member uses it for you.
- **High availability:** `engine.replicas: 2` keeps tasks dispatching while a replica restarts. The PostgreSQL connection budget caps the engine at 3 replicas with one dashboard replica, or 2 with two; the chart refuses other combinations.
- **The keys secret is permanent.** Changing or losing it invalidates every API token and every value Hatchet has encrypted.
- With `engine.publicAccess.enabled`, narrow `allowedCIDRs` to your workers' egress IPs where you can; every call still needs a valid API token.
- API tokens expire after 90 days unless created with a longer `--expiresIn` (or a longer expiry in the dashboard).
- Use a single-location GVC: the bundled database runs in one location.
- Uninstalling deletes the database volumes, and with them every run, event and account.
- **Never turn `postgresHA.multiZone` or `postgresHA.etcd.multiZone` off once it has been on.** The HA database's volumes stay in the zone they were created in, so a replica whose volume is in another zone cannot be scheduled and the rollout stops. Turning one on later is safe; keep the setting in your values file on every upgrade (`cpln helm upgrade` does not reuse earlier values). To recover, upgrade with it on, then force a redeployment of the affected workload.

## Links

- [Hatchet documentation](https://docs.hatchet.run/)
- [Self-hosting configuration](https://docs.hatchet.run/self-hosting/configuration-options)
- [Worker configuration](https://docs.hatchet.run/self-hosting/worker-configuration-options)
- [Hatchet on GitHub](https://github.com/hatchet-dev/hatchet)
