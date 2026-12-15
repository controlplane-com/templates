# Gitea

> **Upgrading from 2.x:** Gitea moves to 28.4.0 and migrates its database on first start, so the upgrade cannot
> be rolled back: back up the database first — see [Upgrading from 2.x](#upgrading-from-2x).
>
> **Upgrading from 1.x:** the bundled database now defaults to PostgreSQL 19, and a 1.x release's database is
> PostgreSQL 18. Upgrade with `postgres.image: postgres:18` in your values, or the database refuses to start (its
> data untouched) — see [Upgrading from 1.x](#upgrading-from-1x).

Lightweight self-hosted Git service — repositories, pull requests, issues, and a built-in package registry — backed by PostgreSQL. This template deploys a single Gitea server with persistent storage, a Postgres database, public HTTPS access, and optional Git-over-SSH.

## Architecture

- **Gitea workload** — stateful, single replica; serves the web UI, Git-over-HTTPS, and the package registry on port 3000, plus the built-in SSH server on 2222.
- **Volumeset** (`/var/lib/gitea`, 20 GiB) — repositories, LFS objects, attachments, and SSH host keys.
- **PostgreSQL** — backing database (PostgreSQL 19), provisioned from the `postgres` template as a subchart. A boot guard refuses to start the server on a data directory of another PostgreSQL major and leaves it untouched (see [Upgrading from 1.x](#upgrading-from-1x)).
- **Auth secret** (dictionary) — *not created by this template*; you create it before install and reference it by name. Holds the admin login and the three long-lived signing keys.
- **Database credentials secret** (dictionary) — *not created by this template*; you create it before install. Postgres initializes from it and Gitea connects with it.
- **Bootstrap secret** (opaque) — admin-bootstrap wrapper script mounted into the container.
- **Identity + policy** — grant the workload `reveal` on exactly three secrets: your auth secret, the bootstrap script, and the database credentials secret.
- **Direct load balancer** (optional) — raw TCP port for Git-over-SSH, created only when `ssh.enabled` is true.

## Prerequisites

**Two dictionary secrets must exist BEFORE you install.** These are credentials and long-lived key material, so they are prerequisite secrets rather than values — a value would sit in plaintext in the Helm release for the life of the install.

**1. Database credentials** — the bundled Postgres initializes with these and Gitea connects with them:

```bash
cpln secret create-dictionary --name my-gitea-db-credentials \
  --entry username=gitea \
  --entry password="$(openssl rand -hex 24)" \
  --entry database=gitea
```

Set `postgres.config.credentialsSecretName` to that name. Postgres reads it only when its data directory is first initialized; to change the password later, run `ALTER ROLE` first, then update the secret and right away force a redeployment of the Gitea workload. Do not redeploy the database: PostgreSQL reads the secret only when it is first initialized, so restarting it only adds downtime.

**2. Gitea auth** — the admin login and signing keys, with exactly these six keys:

```bash
cpln secret create-dictionary --name my-gitea-auth \
  --entry adminUsername=gitea_admin \
  --entry adminEmail=admin@example.com \
  --entry adminPassword="$(openssl rand -hex 24)" \
  --entry secretKey="$(openssl rand -hex 32)" \
  --entry internalToken="$(openssl rand -hex 32)" \
  --entry jwtSecret="$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
```

Then set `gitea.auth.secretName` to that name. Read it back later with `cpln secret reveal my-gitea-auth -o yaml` (the `-o yaml` is required — the default output does not show the values).

| Key | What it is |
|---|---|
| `adminUsername` / `adminPassword` / `adminEmail` | The first site-admin account, created at boot. The login form is on the public endpoint. |
| `secretKey` | Encrypts 2FA secrets, access tokens and mirror credentials. Any random string; 64 characters is what Gitea's own generator produces. |
| `internalToken` | Shared token for Gitea's internal API. Any random string. |
| `jwtSecret` | Signs OAuth2 tokens. **Must be base64url of exactly 32 bytes, with no `=` padding** — which is why the command pipes through `tr`. Gitea silently replaces any other value with a random key on every start, so issued OAuth2 tokens stop working at every restart. |

**The three key material entries cannot be rotated.** Changing `secretKey` makes every existing 2FA secret, access token and mirror credential permanently unreadable; changing `jwtSecret` invalidates issued OAuth2 tokens. Set them once and keep them for the life of the install.

**If either secret does not exist at install time the deployment wedges silently.** `cpln logs` returns zero lines — the container never starts, so there is nothing to log. The only diagnostic is `status.versions[].message` in `cpln workload get-deployments RELEASE_NAME-gitea --gvc GVC_NAME -o yaml` (note **`get-deployments`** — plain `cpln workload get` has no `versions` key). Create the missing secret and it recovers on its own after several minutes, or skip the wait with `cpln workload force-redeployment RELEASE_NAME-gitea --gvc GVC_NAME`.

## Configuration

### Image and resources

```yaml
image: gitea/gitea:28.4.0-rootless  # rootless variant: UID 1000, built-in SSH on 2222
resources:
  minCpu: 250m
  minMemory: 512Mi
  maxCpu: 1000m
  maxMemory: 1024Mi
```

### Storage

```yaml
volumeset:
  capacity: 20 # initial capacity in GiB (minimum is 10)
  autoscaling:
    enabled: false # set to true to enable volume autoscaling
    maxCapacity: 200 # maximum capacity in GiB when autoscaling is enabled
    minFreePercentage: 10 # minimum free percentage that triggers scaling
    scalingFactor: 1.2 # how much to grow the volume when scaling is triggered
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Gitea

```yaml
gitea:
  auth:
    secretName: my-gitea-auth   # PREREQUISITE dictionary secret — must exist BEFORE install
  disableRegistration: true     # true = admin-invite only; false = open self-registration
```

### Access

```yaml
publicAccess:
  enabled: true  # HTTPS web UI + Git-over-HTTPS on the auto *.cpln.app endpoint

ssh:
  enabled: false     # false = Git-over-HTTPS only (public web UI stays up); true = public SSH takes the endpoint
  externalPort: 22   # public port clients connect to (also advertised in SSH clone URLs)
  domain: ""         # advertised SSH host in clone URLs; empty = use the web domain

internalAccess: # internal firewall scope
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads:  # only used when type is same-gvc or workload-list
    #- //gvc/GVC_NAME/workload/WORKLOAD_NAME
```

Public access is **on** by default: Git-over-HTTPS clone and push from laptops and CI is the point of the service, and the admin login is a credential you created, not a published default. Set `publicAccess.enabled: false` to keep Gitea inside the GVC; reach the UI with `cpln port-forward RELEASE_NAME-gitea 3000:3000 --gvc GVC_NAME`. A firewall change takes 30 s to a few minutes to propagate, so re-test rather than trusting the first response.

### Backing database

```yaml
postgres:
  image: postgres:19  # new installs; a release upgraded from 1.x keeps postgres:18 (see Upgrading from 1.x)
  config:
    credentialsSecretName: my-gitea-db-credentials  # PREREQUISITE dictionary secret (username, password, database) — must exist BEFORE install
  resources:
    minCpu: 200m
    minMemory: 256Mi
    maxCpu: 500m
    maxMemory: 512Mi
  volumeset:
    capacity: 10 # initial capacity in GiB (minimum is 10)
    autoscaling:
      enabled: false
      maxCapacity: 100
      minFreePercentage: 10
      scalingFactor: 1.2
  internalAccess:
    type: same-gvc
```

The database volume is snapshotted daily at 03:00 UTC and each snapshot kept 7 days by default
(`postgres.volumeset.snapshots.schedule` and `retentionDuration`; `""` turns the schedule off).

## Connecting

| Access | Endpoint | Notes |
|---|---|---|
| Web UI + Git-over-HTTPS + registry | the canonical endpoint | Auto-assigned when `publicAccess.enabled`; read `status.canonicalEndpoint` from `cpln workload get RELEASE_NAME-gitea --gvc GVC_NAME -o yaml`. |
| Local access (public access off) | `cpln port-forward RELEASE_NAME-gitea 3000:3000 --gvc GVC_NAME` then open `http://localhost:3000` | Tunnels through Control Plane; independent of the firewall. |
| Git-over-SSH | direct-LB address on `ssh.externalPort` | Only when `ssh.enabled`; the reachable host is the `loadBalancer.direct` address from the workload status, not the web URL. |
| Internal (in-GVC) | `RELEASE_NAME-gitea.GVC_NAME.cpln.local:3000` | Reachable from other workloads per `internalAccess.type`. |
| Admin login | `adminUsername` / `adminPassword` | From your `gitea.auth.secretName` secret — `cpln secret reveal my-gitea-auth -o yaml`. |
| Database credentials | `username` / `password` / `database` | From your `postgres.config.credentialsSecretName` secret. |

## Upgrading from 2.x

3.0.0 moves Gitea from 1.27.1 to **28.4.0**. Gitea 28 is the release after 1.27 (upstream dropped the leading `1.`), and it carries security fixes (stricter checks on pushed Git objects, team and repository authorization, feeds and SSH key handling). No values change: upgrade with the values you already use; if your values set `image`, change it to `gitea/gitea:28.4.0-rootless` or remove it.

- Gitea migrates its database on first start, and an older Gitea cannot run on the migrated database, so this upgrade cannot be rolled back to 2.x. Take a database backup first ([Backing up the bundled database](#backing-up-the-bundled-database)).
- Gitea 28 deletes completed Gitea Actions runs older than 400 days (its new `RUN_RETENTION_DAYS` default) at its nightly cleanup, together with their jobs and logs. This chart keeps that default.

## Upgrading from 2.0.0

2.1.0 moves the bundled PostgreSQL to template version 4.2.0 (from 4.1.0). Keep the same values file and secrets. With backups on, the backup job now verifies each upload and needs only write and read: to take delete away from it, replace its credential as in the postgres template's [Upgrading to 4.2.0](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md#upgrading-to-420-tighten-the-backup-credential) (AWS: the IAM policy's JSON; MinIO: a new writer user and secret; Google Cloud Storage: nothing to do). If you set `postgres.backup.image` yourself, use 19.2.0 or later.

## Upgrading from 1.x

The bundled database now installs PostgreSQL 19, while a 1.x release's data directory was created by PostgreSQL 18 (or the major of the `postgres.image` it ran). A data directory only opens with its own major, and the chart converts it only when you turn on the in-place upgrade below: before PostgreSQL starts, a guard compares the two majors, and on a mismatch it does not start the server and changes nothing on the volume. `RELEASE_NAME-postgres` then stays not ready, Gitea cannot reach its database, and the database logs repeat `[pg-guard] REFUSING TO START` with the exact `--set postgres.image=...` to run:

```bash
cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "pg-guard"' --since 15m
```

**Stay on PostgreSQL 18:** run the upgrade with the image pinned, and keep `postgres.image: postgres:18` in your values file for every later upgrade (`cpln helm upgrade` does not reuse the installed values). The Console upgrade wizard keeps the installed image for you.

```bash
cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml --set postgres.image=postgres:18
```

**Move to PostgreSQL 19 in place (recommended):** the chart converts the existing data with `pg_upgrade`
(the [pgautoupgrade](https://github.com/pgautoupgrade/docker-pgautoupgrade) image), keeping the same release, endpoint
and credentials. The database is down while its data is converted, and the app reconnects when it is back.

1. Take a backup first, or a snapshot of the `RELEASE_NAME-pg-vs` volume set.
2. Upgrade with the in-place upgrade on, and remove any `postgres.image: postgres:18` pin from your values file:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=true
   ```

3. Wait until the logs show the conversion finished:

   ```bash
   cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-postgres"} |= "Upgrade to PostgreSQL"' --since 30m
   ```

4. Upgrade again with it off. The database restarts once more, on the `postgres:19` image:

   ```bash
   cpln helm upgrade RELEASE_NAME CHART --gvc GVC_NAME -f my-values.yaml \
     --set postgres.majorUpgrade.enabled=false
   ```

If the logs repeat `[pg-upgrade] HOLDING` instead, the conversion stopped before it finished and the original
PostgreSQL 18 files are in `PGDATA/old`: follow "If the upgrade is interrupted" under
[Upgrading from 3.x](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.3.0/README.md#upgrading-from-3x) in the postgres README, with `postgres.majorUpgrade.enabled=false` and
`postgres.image=postgres:18` in place of the keys shown there.

**Move to PostgreSQL 19, side by side.** Gitea keeps its state in two places, and both move: the database (users, organizations, issues, pull requests, access tokens) and the volume at `/var/lib/gitea` (the Git repositories, LFS objects, attachments, packages, the OAuth2 signing key and, with `ssh.enabled`, the SSH host keys). The new release gets a new endpoint, and pushes pause during the copy.

1. Install this version as a NEW release in the same GVC with the **same** `gitea.auth.secretName` (its `secretKey` decrypts the stored 2FA secrets, tokens and mirror credentials), the same `postgres.config.credentialsSecretName` and the same `ssh` settings. Gitea migrates an empty database in it and creates the admin account there; do not sign in or create anything.
2. Copy the volume through your machine while the old Gitea is still running. Do this in a quiet window: anything pushed or uploaded after this step is not copied.

   The files travel in 8 MB pieces, each checked against its checksum, because `cpln workload exec` can cut off long output without reporting an error. The old container needs free space in `/tmp` for one compressed copy of the volume. The copy leaves out `lost+found` (readable only by root) and the search index and work queues (`indexers`, `queues`); the unpack step deletes the new release's search index too, so Gitea rebuilds it from the copied database when it starts.

   ```bash
   OLD=OLD_RELEASE-gitea NEW=NEW_RELEASE-gitea GVC=GVC_NAME C=gitea
   # pack the files in the old container, split them, and list each piece's checksum
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c \
     'cd /var/lib/gitea && tar czf /tmp/copy.tgz --exclude=./lost+found --exclude=./indexers --exclude=./queues . && cd /tmp && split -b 8m copy.tgz copypart. && rm copy.tgz && md5sum copypart.*; sleep 3' > copyparts.md5
   # fetch each piece until its checksum matches (the trailing sleep lets all output arrive)
   mkdir -p ./copyparts
   while read -r sum name; do
     until [ -f "./copyparts/$name" ] && [ "$(openssl md5 < "./copyparts/$name" | awk '{print $NF}')" = "$sum" ]; do
       cpln workload exec $OLD --gvc $GVC --container $C -- sh -c "base64 /tmp/$name; sleep 5" </dev/null | base64 -d > "./copyparts/$name"
     done
   done < copyparts.md5
   # upload the pieces, then unpack them only if every piece arrived intact
   for f in ./copyparts/copypart.* ./copyparts.md5; do cpln cp "$f" "$NEW:/tmp/$(basename "$f")" --gvc $GVC --container $C --no-preserve; done
   cpln workload exec $NEW --gvc $GVC --container $C -- sh -c \
     'cd /tmp && md5sum -c copyparts.md5 && rm -rf /var/lib/gitea/indexers && cat copypart.* | tar xzf - -C /var/lib/gitea && rm -f /tmp/copypart.* /tmp/copyparts.md5; sleep 3'
   cpln workload exec $OLD --gvc $GVC --container $C -- sh -c 'rm -f /tmp/copypart.* /tmp/copyparts.md5'
   ```

   If `md5sum -c` reports a piece as `FAILED`, nothing was unpacked: delete that piece from `./copyparts`, then run the fetch loop and the last three commands again.

3. Stop both Gitea workloads, so nothing writes to either database (the databases keep running): `cpln workload stop OLD_RELEASE-gitea --gvc GVC_NAME` and `cpln workload stop NEW_RELEASE-gitea --gvc GVC_NAME`.
4. Replace the new release's database with the old one, from inside the new database container. The PostgreSQL 19 `pg_dump` reads the old server, `--clean --if-exists` first drops the objects both databases have (objects only the new database has stay), and `ON_ERROR_STOP` stops the copy at the first error instead of loading duplicate rows (if it stops on `cannot drop ... because other objects depend on it`, drop those objects in the new database and run it again). Gitea keeps everything in this one database, under the one user from the credentials secret:

   ```bash
   cpln workload exec NEW_RELEASE-postgres --gvc GVC_NAME --container postgresql -- bash -c \
     'PGPASSWORD="$POSTGRES_PASSWORD" pg_dump -h OLD_RELEASE-postgres.GVC_NAME.cpln.local -U "$POSTGRES_USER" -d "$POSTGRES_DB" --clean --if-exists | psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" -v ON_ERROR_STOP=1 -q'
   ```

5. Start the new Gitea with `cpln workload start NEW_RELEASE-gitea --gvc GVC_NAME`, sign in with your existing account, and check your repositories, issues and a clone.
6. Clone URLs now name the new endpoint. Point your custom domain (and `ssh.domain`) at the new release, or update each clone with `git remote set-url origin NEW_URL`; with SSH, the copied host keys mean clients that reach it under the same host name see no host-key warning. OAuth2 applications and webhooks that point at the old endpoint need the new one. Then uninstall the old release (this deletes its volumes).

## Upgrading from 1.2.0

`postgres.credentials` was removed: the database credentials are now a prerequisite secret, the same one the `postgres` template requires on its own. Carrying the old key forward fails the render.

1.2.0 created the database secret itself, so **this upgrade deletes it**. Before upgrading, create a secret under a **new** name holding the values your database was initialized with — not new ones, or Gitea loses its database connection:

```bash
cpln secret create-dictionary --name RELEASE_NAME-gitea-db \
  --entry username=gitea --entry password='YOUR_CURRENT_PASSWORD' --entry database=gitea
```

Then upgrade with `postgres.config.credentialsSecretName` set to that name and `postgres.credentials` removed. Your current values are in `postgres.credentials` of the 1.2.0 release, and also in the old secret (`cpln secret reveal my-gitea-db-credentials -o yaml`, or the name your release set in `credentialsSecretName`) until the upgrade deletes it.

The upgrade restarts the bundled PostgreSQL too (it now reads the new secret), so Gitea can briefly lose its database; it reconnects by itself. The new version of a workload can also wait about 10 minutes with `is not allowed to reveal the secret` in `get-deployments`, while access to the new secret propagates; the previous version keeps serving meanwhile, and it clears by itself.

## Upgrading from 1.1.0

`postgres.config.username`, `.password` and `.database` were removed. Put the values your
database was initialized with into the database credentials secret under Prerequisites
(keys `username`, `password`, `database`), set `postgres.config.credentialsSecretName` to its
name, and remove the three keys. The auth secret is unchanged.

## Upgrading from 1.0.0

The admin credentials and the three security values moved out of `values.yaml` into the prerequisite dictionary secret above. Carrying any of the old keys forward fails the render with a message naming its replacement; there are no compatibility fallbacks.

| Removed key | Now a key in the auth secret |
|---|---|
| `gitea.admin.username` / `.password` / `.email` | `adminUsername` / `adminPassword` / `adminEmail` |
| `gitea.security.secretKey` | `secretKey` |
| `gitea.security.internalToken` | `internalToken` |
| `gitea.security.jwtSecret` | `jwtSecret` |

**Put your EXISTING values into the secret — do not generate new ones.** The three security values cannot be rotated on a live install: a new `secretKey` makes every stored 2FA secret, access token and mirror credential unreadable, and a new `jwtSecret` invalidates issued OAuth2 tokens.

If your install is still carrying the published 1.0.0 defaults (`change-me-admin-pass` and the `REPLACE_WITH_…` security values), everything it has encrypted is protected by values printed in a public repository. Rotating them is destructive as described above, so the safe path is to stand up a fresh 1.1.0 install with new key material and migrate repositories to it, rather than swapping the keys under the existing one. At minimum, change the admin password in the Gitea UI immediately.

## Backing up the bundled database

The bundled PostgreSQL is the `postgres` template, so **every backup option that template has is
already available here** — there is nothing extra to install and no separate release to manage.
It is off by default:

```yaml
postgres:
  backup:
    enabled: true
    schedule: "0 2 * * *"      # daily at 02:00 UTC
    provider: aws              # aws | gcp | minio
    aws:
      bucket: my-postgres-bucket
      region: us-east-1
      cloudAccountName: my-s3-cloud-account
      policyName: my-postgres-backup-policy   # IAM policy: write + read, no delete
      prefix: postgres/backups
```

Enabling it adds one `cron` workload that runs `pg_dumpall` and uploads a gzipped dump. The
bundled database's identity picks up the bucket-scoped policy automatically.

For the bucket, cloud account and IAM policy setup — including the exact policy JSON per
provider — follow the Storage setup section of the [`postgres` template README](https://github.com/controlplane-com/templates/blob/main/postgres/versions/4.2.0/README.md). To delete old backups, use that template's retention cleanup (`postgres.backup.retention`, AWS S3 and MinIO) or a lifecycle rule on the bucket (its Backup retention section).

**Restore only from a verified backup:** the job checks each upload and then writes
`<backup>.sql.gz.manifest.json` next to it. A dump without a manifest is a failed run, or predates
verified backups.

## Important Notes

- **Upgrading a 1.x release needs `postgres.image: postgres:18`** in your values on that and every later upgrade, or the database refuses to start (data untouched); moving to PostgreSQL 19 is a copy of the database and the repository volume into a new release. See [Upgrading from 1.x](#upgrading-from-1x).
- **Create both secrets before installing.** A missing prerequisite secret leaves the workload waiting on something that does not exist, with zero log lines — see Prerequisites for how to diagnose it.
- **Rotating either secret needs a forced redeployment** (`cpln workload force-redeployment`) — a running workload keeps the values it started with.
- **Never rotate `secretKey` or `jwtSecret` after install** — changing them makes existing encrypted data (2FA secrets, tokens, mirror credentials) permanently unreadable and invalidates issued OAuth2 tokens.
- **Public SSH and the public web UI cannot share the endpoint — SSH is OFF by default.** A workload has one `*.cpln.app` canonical endpoint, and it is either the L7 HTTPS ingress (web UI + Git-over-HTTPS) or a raw-TCP load balancer (SSH), not both. Enable `ssh.enabled: true` only if you either (a) serve the web UI through a custom domain, or (b) only need Git-over-SSH — turning it on repoints the public endpoint to SSH on port 22 and the public web UI on 443 becomes unreachable.
- **Single replica only** — a rolling restart/upgrade incurs brief downtime. Do not raise the workload's scale above 1; replicas would each get separate repo volumes and corrupt state.
- **The first `helm upgrade` after an install re-applies the bundled Postgres**, so expect Gitea to be briefly unreachable while the database restarts; later upgrades do not do this.
- **Upgrading from 1.x turns on daily snapshots of the database volume** (and, from 1.3.0 or earlier, of the Gitea volume). Those versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` and `postgres.volumeset.snapshots.schedule: ""` to keep them off.
- **Data lives on the volumeset** and survives redeploys under the same release name. Changing the admin password after first boot must be done in the Gitea UI — the data directory keeps the original account, so editing the secret does not change the login. To fully reset, `helm uninstall` (deletes the volumeset) then reinstall.

## Links

- [Gitea documentation](https://docs.gitea.com/)
- [Configuration cheat sheet](https://docs.gitea.com/administration/config-cheat-sheet)
- [Install with Docker (rootless)](https://docs.gitea.com/installation/install-with-docker-rootless)
- [Package registry](https://docs.gitea.com/usage/packages/overview)
- [Gitea on GitHub](https://github.com/go-gitea/gitea)
