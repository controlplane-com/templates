# Vaultwarden

> **Upgrading from 1.x:** registration is now closed by default (`signups.allowed: false`), and the
> admin token secret is required unless you keep registration open or set `signups.domainsWhitelist`.
> Existing accounts and vaults are not affected. Before you upgrade, do one of these:
>
> - create the admin token secret (see [Prerequisites](#prerequisites)) and set `admin.tokenSecretName`
>   to its name, then invite new users from `/admin`;
> - set `signups.domainsWhitelist` to your email domains;
> - set `signups.allowed: true` to keep the 1.x behaviour (anyone who reaches the endpoint can register).
>
> If the admin token secret does not exist, the running replica keeps serving and the rollout waits;
> `cpln workload get-deployments {release}-vaultwarden --gvc {gvc} -o yaml` names the missing secret
> under `status.versions[].message`. Once you create the secret, the new replica starts, which can take
> several minutes while the permission to read the secret applies, and the vault is briefly unavailable
> while its single replica switches over. If it is not ready 5 minutes after the secret exists, run
> `cpln workload force-redeployment {release}-vaultwarden --gvc {gvc}`. If you ever saved settings in `/admin`, they are in
> `/data/config.json` and still win over these values: check the registration settings there after the
> upgrade. From 1.0.0, also rename `resources.cpu`/`resources.memory` to `resources.maxCpu`/`resources.maxMemory`.


> **Upgrading from 2.0.0:** the image moves from Vaultwarden 1.36.0 to 1.37.5, which Bitwarden clients
> 2026.7.0 and later need and which fixes several security advisories. It migrates the SQLite database on
> its first start, and the previous image cannot open the migrated database, so snapshot the volume set
> first (`cpln volumeset snapshot create RELEASE_NAME-vaultwarden-data --gvc GVC_NAME --snapshot-name NAME`).
> If your values pin `image`, set it to `vaultwarden/server:1.37.5`, or the upgrade keeps running 1.36.0.

This app deploys [Vaultwarden](https://github.com/dani-garcia/vaultwarden), a lightweight self-hosted password manager compatible with all official Bitwarden clients (browser, desktop, mobile). A single stateful workload with its SQLite database on a persistent volume, served over HTTPS on the canonical `*.cpln.app` endpoint.

## Architecture

- **Vaultwarden**: stateful workload, single replica, serving the web vault, APIs, and websocket notifications on port 80; `DOMAIN` is derived from the canonical endpoint at start.
- **Volumeset**: 10 GiB persistent volume at `/data` — SQLite database, attachments, sends, and RSA signing keys; a final snapshot is kept for 7 days on delete.
- **Start-script secret**: sets `DOMAIN` from the canonical endpoint at boot.
- **Identity + policy**: least-privilege `reveal` on exactly the mounted secrets (start script, your admin token secret, and your SMTP secret when configured).

## Prerequisites

- **Admin token secret** (required on a default install): an **opaque** secret holding the argon2 hash of an admin token you choose. Registration is closed by default, so the first account is invited from the `/admin` panel this token opens. Create it BEFORE install; a missing secret makes the deployment wait silently. Generate the hash (it prompts for the token twice; use at least 8 characters, ideally a long random string such as `openssl rand -base64 48`):

  ```bash
  docker run --rm -it vaultwarden/server:1.37.5 /vaultwarden hash
  ```

  It prints `ADMIN_TOKEN='$argon2id$v=19$m=65540,t=3,p=4$...'`. Store only the part between the single quotes, as-is (no `$$` doubling: that is docker-compose escaping and breaks login here):

  ```bash
  printf '%s' '$argon2id$v=19$m=65540,t=3,p=4$...' | cpln secret create-opaque --name my-vaultwarden-admin-token --encoding plain -f -
  ```

  Set `admin.tokenSecretName` to that name. You log in to `/admin` with the token itself, not the hash. You can leave `admin.tokenSecretName` empty only with `signups.allowed: true` or a non-empty `signups.domainsWhitelist`; otherwise the chart refuses to render, because nobody could create an account.
- **Optional — authenticated SMTP**: a **dictionary** secret with exactly two keys, `username` and `password`, for your mail server. Set its name in `smtp.authSecretName`.

## Configuration

### Vaultwarden

```yaml
image: vaultwarden/server:1.37.5

resources:
  maxCpu: 500m
  maxMemory: 512Mi
  minCpu: 125m
  minMemory: 256Mi

volumeset:
  capacity: 10                # GiB (minimum 10) — SQLite database, attachments, sends, and RSA keys

backup:
  enabled: true               # scheduled crash-consistent snapshots of the data volume (platform-managed, no bucket needed)
  schedule: "0 3 * * *"       # cron in UTC — default daily at 03:00 (hourly is the most frequent allowed)
  retention: 7d               # how long each snapshot is kept (e.g. 7d, 720h, 30d)

customDomain: ""              # full URL of a custom domain (e.g. https://vault.example.com); empty = canonical endpoint
```

### Sign-ups & invitations

```yaml
signups:
  allowed: false              # open registration — anyone who reaches the public endpoint can create an account
  domainsWhitelist: []        # when set, ONLY these email domains can register (overrides allowed) and receive org invites, e.g. [mycompany.com]
  verify: false               # require email verification at registration (needs smtp.host)

invitations:
  allowed: true               # org owners can invite users; invited emails may register while sign-ups are closed
```

### Admin panel

```yaml
admin:
  tokenSecretName: my-vaultwarden-admin-token # your pre-created opaque secret with the argon2 token hash (see Prerequisites); "" = /admin disabled
```

### SMTP

```yaml
smtp:
  host: ""                    # e.g. smtp.example.com; empty = all email features off
  port: 587
  security: starttls          # starttls, force_tls, off
  from: ""                    # sender address (required when host is set)
  authSecretName: ""          # your pre-created dictionary secret (see Prerequisites); empty = unauthenticated relay
```

### Privacy

```yaml
icons:
  disableDownload: false      # true = no favicon fetching (outbound requests reveal stored-site domains); clients show letter placeholders
```

### Access

```yaml
publicAccess:
  enabled: true               # Bitwarden clients connect via the canonical *.cpln.app HTTPS endpoint

internalAccess:               # internal firewall scope — keep closed for a password vault
  type: none                  # none, same-gvc, same-org, workload-list
  workloads: []               # used with workload-list, e.g. //gvc/GVC/workload/NAME
```

## Connecting

| What | Value |
|---|---|
| Web vault (public) | `https://<canonical>.cpln.app` — `status.canonicalEndpoint` of `{release}-vaultwarden` |
| Bitwarden apps | Set the self-hosted server URL to the same `https://<canonical>.cpln.app` |
| Admin panel | `https://<canonical>.cpln.app/admin` — log in with your plaintext admin token |
| Internal (if opened) | `http://{release}-vaultwarden.{gvc}.cpln.local:80` |
| Login | The account you register in the web vault after being invited (see below) |

### Creating the first account

Registration is closed, so the first account (and every later one) starts as an invitation. This works without SMTP:

1. Open `https://<canonical>.cpln.app/admin` and log in with your admin token (the plaintext token, not the hash).
2. Under **Users**, enter the email address in **Invite User** and click **Invite**. With no SMTP server, no email is sent: the address is recorded as invited.
3. Open `https://<canonical>.cpln.app`, choose **Create account**, and register with exactly that email address. An address that was not invited is refused with "Registration not allowed or user already exists".

With SMTP configured, step 2 emails the user a link that opens the registration page. Organization owners can also invite users to their organization from the web vault (`invitations.allowed`). To let a whole email domain register without invitations, set `signups.domainsWhitelist`.

## Important Notes

- **Registration is closed by default.** With `signups.allowed: true`, anyone who reaches the public endpoint can create an account, so prefer invitations from `/admin` or `signups.domainsWhitelist` (a non-empty list overrides `signups.allowed`: only those email domains can register or be invited to an organization).
- **Keep `invitations.allowed` on without SMTP.** With registration closed, no SMTP and invitations off, the web vault hides its **Create account** link, so an address invited from `/admin` has no visible way to register.
- **A missing admin token secret makes the deployment wait silently** (on an upgrade the running replica keeps serving meanwhile): `cpln logs` shows nothing, and `cpln workload get-deployments {release}-vaultwarden --gvc {gvc} -o yaml` shows why under `status.versions[].message`. It recovers on its own within about 10 minutes of creating the secret, or at once with `cpln workload force-redeployment {release}-vaultwarden --gvc {gvc}`. After changing the token secret, run the same `force-redeployment`; until then the old token keeps working.
- **Vault contents are end-to-end encrypted** with each user's master password — but master passwords are unrecoverable: without SMTP (password hint emails are off) a forgotten master password means a lost vault.
- **Admin panel settings override Helm values.** Saving settings in `/admin` writes `/data/config.json`, which silently wins over env vars from then on, including `signups.allowed` and `signups.domainsWhitelist`. If a values change does not take effect, change it in `/admin`, or delete that file (`cpln workload exec {release}-vaultwarden --gvc {gvc} --container vaultwarden -- rm /data/config.json`) and run `cpln workload force-redeployment {release}-vaultwarden --gvc {gvc}`.
- **Do not change the domain casually** — passkey/WebAuthn logins are bound to the exact URL; switching between the canonical endpoint and a custom domain breaks them until re-registered.
- **No HA / multi-replica** — upstream does not support multiple instances, so the workload is pinned to 1 replica. A restart is a short full outage (about a minute); Bitwarden apps keep a local offline copy of the vault, so users can still read their vault during it.
- **Backups are scheduled volume snapshots** (default: daily, 7-day retention), managed by the platform — crash-consistent, and SQLite recovers cleanly from them. A final snapshot is also taken on uninstall. These snapshots live in the platform storage layer alongside the volume, not off-site — losing the whole GVC would lose them too; for off-cluster durability, snapshot-restore into a fresh install or export separately.

## Links

- [Vaultwarden on GitHub](https://github.com/dani-garcia/vaultwarden)
- [Wiki / documentation](https://github.com/dani-garcia/vaultwarden/wiki)
- [Enabling the admin page](https://github.com/dani-garcia/vaultwarden/wiki/Enabling-admin-page)
- [Disabling registration of new users](https://github.com/dani-garcia/vaultwarden/wiki/Disable-registration-of-new-users)
- [SMTP configuration](https://github.com/dani-garcia/vaultwarden/wiki/SMTP-configuration)
- [Hardening guide](https://github.com/dani-garcia/vaultwarden/wiki/Hardening-Guide)
