# Mattermost

Self-hosted team chat: Mattermost gives a team public and private channels, direct and group messages, threads, file sharing, search, incoming and outgoing webhooks, slash commands and bots, in the browser and in the desktop and mobile apps. This template deploys **Mattermost Team Edition** with a bundled PostgreSQL (single-instance by default, highly available behind one flag), uploaded files on a volume or in an S3 bucket, and optional SMTP email.

Team Edition is the free build: its binary is MIT-licensed and there is nothing to buy or register. **It allows up to 250 active users** (deactivated users and bots do not count; an admin banner appears at 200) and runs as **one replica**, because clustering is an Enterprise feature. SSO (SAML, OpenID Connect, LDAP) and the paid-plan features are not part of it. Calls (voice and video) is turned off on the first boot because it needs UDP, and Playbooks is turned off because it needs a paid license.

## Architecture

- **`{release}-mattermost`** — a `stateful` workload with one replica, pinned to `location`, with two containers:
  - `mattermost` on HTTP :8065 serves the web app, the REST API and the websockets. Its whole configuration is stored in the database, so changes made in the System Console survive restarts.
  - `bootstrap` creates the first administrator from your admin secret before the replica takes any traffic, then turns off the Calls and Playbooks plugins. Until an administrator exists the replica stays not ready and receives no requests, so nobody can sign up first and take over the server.
- **`{release}-mattermost-data`** — a volume set at `/mattermost/data` for uploaded files and plugins, snapshotted daily, with `storage.type: local` (default). With `storage.type: s3` files go to your bucket instead.
- **`{release}-postgres`** — the bundled `postgres` template (default), PostgreSQL 19, holding every message, user, channel and setting.
- **`{release}-postgres-ha` + `{release}-postgres-ha-proxy`** *(optional)* — the `postgres-highly-available` template instead: 3 Patroni replicas, 3 etcd and an HAProxy leader endpoint, PostgreSQL 18. The members and etcd accept connections only from the release's own database workloads; Mattermost connects through HAProxy.
- **Identity and policies** — `reveal` on exactly the secrets Mattermost reads, `view` on its own GVC (a boot-time check that reports GVC locations it does not use), and the AWS cloud-account link in keyless S3 mode.

## Prerequisites

Two secrets must exist **before** you install, in a GVC with **one location**. If a secret is missing, the deployment waits with no log lines; `cpln workload get-deployments {release}-mattermost --gvc {gvc} -o yaml` names it under `status.versions[].message`. If you create a secret after installing, the deployment recovers on its own within about 10 minutes; `cpln workload force-redeployment {release}-mattermost --gvc {gvc}` skips the wait.

**1. First administrator** — a `dictionary` with the account the `bootstrap` container creates. The username is 3-22 characters, lowercase, starting with a letter; the password at least 8 characters. It is read on the first boot only:

```bash
cpln secret create-dictionary --name my-mattermost-admin --entry username=sysadmin \
  --entry email=admin@example.com --entry password="$(openssl rand -hex 16)"
```

**2. Database credentials** — a `dictionary` the bundled PostgreSQL initializes with and Mattermost connects with. The password goes inside a connection URL, so keep it URL-safe (hex):

```bash
cpln secret create-dictionary --name my-mattermost-db-credentials \
  --entry username=mattermost --entry password="$(openssl rand -hex 24)" --entry database=mattermost
```

Optional: an SMTP login `dictionary` for `email.auth.secretName` (`cpln secret create-dictionary --name my-mattermost-smtp --entry username=SMTP_USERNAME --entry password=SMTP_PASSWORD`), an S3 bucket for files (**Storage setup**) and a backup bucket.

## Configuration

```yaml
location: aws-us-east-1        # the ONE location of your GVC that Mattermost runs in
mattermost:
  image: mattermost/mattermost-team-edition:12.1.2
  siteUrl: ""                  # empty = canonical endpoint (http://localhost:8065 when private); custom domain with scheme, no path, e.g. https://chat.example.com
  resources: { minCpu: 250m, maxCpu: 1000m, minMemory: 1Gi, maxMemory: 2Gi }
bootstrap:
  image: curlimages/curl:8.23.0   # sidecar that creates the first admin and keeps the replica unready until then
admin:
  secretName: my-mattermost-admin   # Prerequisites 1
storage:
  type: local                  # local (volume, snapshotted daily) | s3 (see Storage setup)
  local:
    volumeset:
      capacity: 20             # GiB (minimum 10)
      snapshots: { schedule: "0 3 * * *", retentionDuration: 7d }   # at most hourly; "" turns them off
  s3:                          # see Storage setup; endpoint, ssl and auth.secretName are for S3-compatible servers only
    { bucket: my-mattermost-bucket, region: us-east-1, endpoint: "", ssl: true, pathPrefix: "",
      cloudAccountName: my-mattermost-cloud-account, policyName: my-mattermost-s3-policy, auth: { secretName: "" } }
email:
  enabled: false               # off = configure SMTP in the System Console instead (or not at all)
  fromAddress: no-reply@example.com
  fromName: Mattermost
  host: smtp.example.com
  port: 587
  security: starttls           # none | starttls | tls
  auth: { secretName: "" }     # optional SMTP login secret, e.g. my-mattermost-smtp
plugins: { enableUploads: false }   # true = admins may upload plugin bundles (server-side code); the Marketplace works either way
publicAccess: { enabled: true }   # web app, API and websockets on the canonical *.cpln.app endpoint
internalAccess: { type: same-gvc, workloads: [] }   # none | same-gvc | same-org | workload-list (workloads: list only; own workloads always added)
```

Values set here (database, site URL, file storage, SMTP when enabled, plugin uploads) are greyed out in the System Console; everything else is edited there.

### Database

```yaml
# set postgresHA.enabled: true (and postgres.enabled: false) for near-zero-downtime database upgrades and failover
postgres:
  enabled: true
  image: postgres:19            # Mattermost needs PostgreSQL 15 or newer
  config: { credentialsSecretName: my-mattermost-db-credentials }   # Prerequisites 2
  volumeset: { capacity: 10 }   # GiB (minimum 10)
  backup: { enabled: false }    # scheduled pg_dump; provider aws | gcp | minio, schedule "0 2 * * *"
postgresHA:
  enabled: false
  config: { credentialsSecretName: my-mattermost-db-credentials }   # same shape, in HA mode
  replicas: 3
  backup: { enabled: false }    # mode logical (logical.schedule) | wal-g (walg.intervalSeconds)
```

The full `backup` blocks in `values.yaml` pass straight through to the `postgres` and `postgres-highly-available` templates, whose READMEs carry the bucket, cloud account and IAM policy setup and the restore steps. A database backup does not include uploaded files: they are in the volume snapshots, or with `storage.type: s3` protect the bucket too (versioning or replication).

## Storage setup

Only for `storage.type: s3`. Both paths set `storage.s3.bucket` and `storage.s3.region`, and optionally `storage.s3.pathPrefix` to keep Mattermost's files under one folder of a shared bucket.

**AWS S3 (keyless)** — create the bucket and a Control Plane [cloud account](https://docs.controlplane.com/guides/create-cloud-account) for the AWS account, and set `storage.s3.cloudAccountName`. Create this IAM policy (replace `YOUR_BUCKET_NAME`), set `storage.s3.policyName` to its name, and leave `storage.s3.auth.secretName` empty.

```json
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject", "s3:ListBucket", "s3:GetBucketLocation",
               "s3:AbortMultipartUpload", "s3:ListMultipartUploadParts", "s3:ListBucketMultipartUploads"],
    "Resource": ["arn:aws:s3:::YOUR_BUCKET_NAME", "arn:aws:s3:::YOUR_BUCKET_NAME/*"]
  }]
}
```

**S3-compatible (MinIO and others)** — create the bucket, set `storage.s3.endpoint` to its host and port **without** a scheme (`{release}-minio.{gvc}.cpln.local:9000`), set `storage.s3.ssl: false` for a plain-HTTP endpoint, then create the keys secret and set `storage.s3.auth.secretName` to it:

```bash
cpln secret create-dictionary --name my-mattermost-s3-keys --entry accessKeyId=ACCESS_KEY --entry secretAccessKey=SECRET_KEY
```

If uploads fail, the bucket, IAM policy or keys usually do not cover it: **System Console → Environment → File Storage → Test Connection** names the error, and `/api/v4/system/ping?get_server_status=true` reports `filestore_status`.

## Connecting

| Target | Address | Credentials |
|---|---|---|
| Web app, API and websockets | `status.canonicalEndpoint` of `cpln workload get {release}-mattermost --gvc {gvc} -o yaml` | the admin secret's `username` / `password` |
| Private | `cpln port-forward {release}-mattermost 8065:8065 --gvc {gvc}`, then `http://localhost:8065` | same |
| Internal | `http://{release}-mattermost.{gvc}.cpln.local:8065` | a personal access or bot token |
| Health | `GET /api/v4/system/ping` (process); add `?get_server_status=true` for the database and file store | none |
| PostgreSQL | `{release}-postgres.{gvc}.cpln.local:5432`, or `{release}-postgres-ha-proxy.{gvc}.cpln.local:5432` in HA mode | the database credentials secret |

Sign in at the endpoint with the admin username and password, then create a team and invite people (System Console → **Users** creates accounts directly). Sign-up is invite-only. The desktop and mobile apps connect to the same URL. Scripts authenticate with a token from a bot account or a personal access token (enable them in System Console → Integrations), or from a login:

```bash
curl -si https://YOUR_ENDPOINT/api/v4/users/login -H 'Content-Type: application/json' \
  -d '{"login_id":"sysadmin","password":"YOUR_ADMIN_PASSWORD"}' | grep -i '^token:'
```

The admin secret is read on the first boot only. Change the password in the web app, or reset a forgotten one without email. The image has no shell, so `mmctl` runs directly (`read` keeps the password out of your shell history):

```bash
read -rs NEW_PASSWORD
cpln workload exec {release}-mattermost --gvc {gvc} --container mattermost -- \
  mmctl --local user change-password sysadmin --password "$NEW_PASSWORD"
```

## Upgrading from 2.0.0

Mattermost moves from 12.1.1 to 12.1.2, a security release with no database changes: there is nothing to do. Upstream removed the `FileSettings.ArchiveRecursion` setting, so the contents of uploaded archives are no longer indexed for file search (archives stay searchable by name).

## Upgrading from 1.0.0

**Highly available database (`postgresHA.enabled: true`)** moves to `postgres-highly-available` 4.0.0, in place: same data, credentials and endpoint, and the members restart one after another, so writes pause briefly while the leader changes. The members and etcd then accept connections only from the release's own database workloads, so anything else that connected to a member (`replica-N.RELEASE_NAME-postgres-ha…:5432`) or to etcd directly stops working: point it at `RELEASE_NAME-postgres-ha-proxy.GVC_NAME.cpln.local:5432` before you upgrade. Mattermost already connects through HAProxy. Changes through Patroni's REST API on port 8008 (switchover, restart, reinitialize, configuration) now need user `patroni` and the credentials secret's `password`; inside a member, `patronictl -c /tmp/patroni_config.yml` supplies them. `postgresHA.internal_access` now governs only HAProxy, and `postgresHA.etcd.internal_access` is set by the chart. A firewall change takes from about 30 seconds to 10 minutes to apply everywhere.

**Single-instance database (the default)** moves to `postgres` 4.2.0 with nothing to do. With backups on, the job now writes verified backups (image `postgres-backup:19.2.0`) and needs less access: to make sure it can no longer delete your backups, replace its credential as in [Upgrading to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential) in the postgres README. Optional `postgres.backup.retention` deletes old verified backups on AWS S3 and MinIO ([Backup retention](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#backup-retention)).

## Important Notes

- **Upgrading from 1.0.0 with the highly available database cuts off direct connections to its members and etcd**, and Patroni REST API changes need the credentials secret's password. Move such clients to the HAProxy endpoint first (see **Upgrading from 1.0.0**).
- **Push notifications** to the mobile apps go through Mattermost's free test push service with the message text, without an uptime guarantee. For privacy set System Console → Site Configuration → Notifications → **Push Notification Contents** to a generic description; to stop them, turn off push notifications in System Console → Environment → Push Notification Server. Usage diagnostics are sent to Mattermost by default; turn them off in System Console → Environment → Reporting → **Enable Diagnostics and Error Reporting**.
- **Calls is off and cannot work here**: it needs UDP from every client. Re-enabling the plugin shows a call button that never connects.
- **Restarts and upgrades briefly take Mattermost offline**: there is one replica, and clients reconnect on their own. `postgresHA` keeps the database up through its own restarts, not Mattermost's.
- **Switching `storage.type` later does not move existing files.** The local volume is deleted on uninstall; its snapshots are kept for `retentionDuration`.
- **Rotating a secret:** PostgreSQL reads the database secret only on its first initialization, so change the password in the database first (`ALTER ROLE ... PASSWORD` on the bundled PostgreSQL, or the postgres-highly-available template's rotation steps), then update the secret and run `cpln workload force-redeployment {release}-mattermost --gvc {gvc}`. For SMTP, update the secret and force a redeployment. Changing the admin secret after the first boot does nothing.
- **Integrations calling another workload by its internal name are blocked**: Mattermost refuses outgoing webhooks, slash commands and message actions aimed at a private address such as `my-app.{gvc}.cpln.local` until you list the host (space-separated) in System Console → Environment → Developer → **Allow untrusted internal connections**. Public URLs work as they are.
- **"Can't add more users"** is the Team Edition cap of 250 active users, or the per-team default of 50 members (System Console → Users and Teams → Max Users Per Team).
- **Install into a GVC with one location** and set `location` to it (the default is `aws-us-east-1`): if the GVC lacks that location, Mattermost runs nothing and its deployments report `deactivated because maxScale is set to 0`. The bundled PostgreSQL starts in every GVC location.
- **Never turn `postgresHA.multiZone` or `postgresHA.etcd.multiZone` off once it has been on.** The HA database's volumes stay in the zone they were created in, so a replica whose volume is in another zone cannot be scheduled and the rollout stops. Turning one on later is safe; keep the setting in your values file on every upgrade (`cpln helm upgrade` does not reuse earlier values). To recover, upgrade with it on, then force a redeployment of the affected workload.

## Links

- [Mattermost documentation](https://docs.mattermost.com/)
- [Editions and plans](https://docs.mattermost.com/product-overview/editions-and-offerings.html)
- [Configuration settings](https://docs.mattermost.com/administration-guide/configure/configuration-settings.html)
- [mmctl reference](https://docs.mattermost.com/administration-guide/manage/mmctl-command-line-tool.html)
- [Mattermost on GitHub](https://github.com/mattermost/mattermost)
