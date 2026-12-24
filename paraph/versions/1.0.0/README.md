# Paraph

This app deploys [Paraph](https://github.com/mr-karan/paraph), a self-hosted collaborative Markdown editor: live co-editing, suggestions, comments, review sign-off, version history and an MCP endpoint for AI agents. A single stateful workload keeps its SQLite database and attachments on a persistent volume. The admin login comes from a secret you create first; other people sign in through your OIDC provider.

## Architecture

- **Paraph**: stateful workload, single replica, serving the editor, the API and the MCP endpoint on port 8080 (HTTP + WebSocket).
- **Volumeset**: 10 GiB persistent volume at `/data` (SQLite database and attachments), snapshotted daily (kept 7 days), plus a final snapshot on delete.
- **Identity + policy**: `reveal` on your admin secret, and on the OIDC client secret and SMTP login secret when you set them.
- **Domain** (optional): a Control Plane domain for `customDomain`, routed to the workload.

## Prerequisites

**A dictionary secret with the admin login must exist BEFORE you install:**

```bash
cpln secret create-dictionary --name my-paraph-admin \
  --entry email=admin@example.com \
  --entry password="$(openssl rand -hex 16)"
```

Read the password back with `cpln secret reveal my-paraph-admin`. Use an address that nobody signs in with through OIDC. Until the secret exists the deployment waits and its logs stay empty; `cpln workload get-deployments RELEASE_NAME-paraph --gvc GVC_NAME -o yaml` names the missing secret under `status.versions[].message`, and Paraph starts on its own within about 10 minutes of the secret being created.

Optional features need more:

- **OIDC with a confidential client**: an opaque secret holding the client secret: `printf '%s' 'CLIENT_SECRET' | cpln secret create-opaque --name my-paraph-oidc-secret --encoding plain -f -`
- **SMTP with a login**: `cpln secret create-dictionary --name my-paraph-smtp --entry username=USERNAME --entry password=PASSWORD`
- **Custom domain**: the domain must be [registered with Control Plane](https://docs.controlplane.com/guides/configure-domain), and the hostname needs a CNAME before you install (see Custom domain).

Use a GVC with exactly one location: each location would run its own separate copy.

## Configuration

### Paraph

```yaml
image: ghcr.io/mr-karan/paraph:v0.3.4

resources:
  maxCpu: 500m
  maxMemory: 512Mi
  minCpu: 125m
  minMemory: 128Mi

volumeset:
  capacity: 10                # GiB (minimum 10), the size at creation — SQLite database and attachments
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

### Admin account

```yaml
admin:
  secretName: my-paraph-admin   # dictionary secret with `email` and `password`; must exist before you install
```

### Single sign-on (OIDC)

Register a client at your provider with the redirect URI `ADDRESS/api/v1/auth/oidc/callback`, where `ADDRESS` is the address Paraph is opened at (see Connecting); after adding a custom domain, register the callback for that address too. People get an account the first time they sign in, so a document can be shared with someone only after their first sign-in.

Group settings need the provider to send the claim in the ID token: with Keycloak, add a Group Membership mapper (claim `groups`) and request the `groups` scope; with Logto, use `scopes: [openid, email, profile, roles]` and `groupsClaim: roles`. With Google Workspace, use `issuerUrl: https://accounts.google.com` and a Web application OAuth client; Google sends no groups, so leave the group settings empty.

```yaml
oidc:
  issuerUrl: ""            # e.g. https://auth.example.com/realms/main; "" = OIDC off
  clientId: ""             # required when issuerUrl is set
  clientSecretName: ""     # opaque secret holding the client secret; "" = public client (PKCE only)
  displayName: ""          # label on the sign-in button, e.g. Company SSO
  scopes: []               # [] = openid, email, profile; a list replaces those, e.g. [openid, email, profile, groups]
  groupsClaim: groups      # claim that lists the user's groups; nested paths work (realm_access.roles)
  allowedGroups: []        # when set, only members of these groups can sign in
  adminGroups: []          # when set, members become admins and non-members lose admin at each sign-in
  syncGroupsToTeams: false # update membership of teams bound to provider groups at sign-in
```

### Email notifications (SMTP)

```yaml
smtp:
  host: ""                 # e.g. smtp.example.com; "" = no email
  port: 587
  tlsMode: starttls        # starttls, smtps, none
  from: ""                 # bare address only (paraph@example.com), no display name; required when host is set
  authSecretName: ""       # dictionary secret with `username` and `password`; "" = no authentication
```

Emails are short notifications (mentions, review requests). The relay must accept a plain username and password login (AUTH PLAIN) when `authSecretName` is set.

### Webhooks

```yaml
webhooks:
  allowPrivateIps: false   # true lets webhooks call private addresses, such as workloads in this GVC
```

### Access

```yaml
publicAccess:
  enabled: true            # editor on the canonical *.cpln.app HTTPS endpoint

customDomain: ""           # e.g. docs.example.com; needs publicAccess and a CNAME (see Custom domain); "" = off

privateUrl: http://localhost:8080 # address Paraph is opened at while publicAccess is off (the cpln port-forward address)

internalAccess:            # internal firewall scope (in-GVC callers, e.g. agents using the MCP endpoint)
  type: none               # none, same-gvc, same-org, workload-list
  workloads: []            # used with workload-list, e.g. //gvc/GVC/workload/NAME
```

With `publicAccess.enabled: false`, run `cpln port-forward RELEASE_NAME-paraph 8080:8080 --gvc GVC_NAME` and open http://localhost:8080 (not `127.0.0.1`); to forward another local port, set `privateUrl` to match it. A firewall change takes 30 seconds to a few minutes to take effect. Callers inside the GVC are recorded in the audit log, and rate-limited, under the address they report themselves.

## Custom domain

`customDomain` makes your hostname the address Paraph is opened at; the platform issues and renews the TLS certificate. Before you install (or upgrade with it set):

1. [Register the domain](https://docs.controlplane.com/guides/configure-domain) with Control Plane; skip this when its apex domain is already verified in your org.
2. Add a `CNAME` from the hostname to `{gvcAlias}.cpln.app` (`cpln gvc get GVC_NAME -o yaml` shows the alias).
3. Set `customDomain: docs.example.com`. The domain is usually ready within a few minutes: `cpln domain get docs.example.com`.

## Backup and restore

Volume snapshots follow `volumeset.snapshots`. `cpln volumeset snapshot get RELEASE_NAME-paraph-data --gvc GVC_NAME` lists them, and this rolls the volume back to one (everything written after it is lost; the workload restarts by itself):

```bash
cpln volumeset snapshot restore RELEASE_NAME-paraph-data --gvc GVC_NAME --snapshot-name SNAPSHOT_NAME --location LOCATION --volume-index 0
```

For a copy you keep elsewhere, write Paraph's portable archive while it runs and copy it out:

```bash
cpln workload exec RELEASE_NAME-paraph --gvc GVC_NAME --container paraph -- \
  sh -c 'mkdir -p /data/backups && paraph backup --out /data/backups/paraph.tar.zst'
cpln workload exec RELEASE_NAME-paraph --gvc GVC_NAME --container paraph -- \
  base64 /data/backups/paraph.tar.zst | base64 --decode > paraph.tar.zst
```

To restore an archive, copy it in (skip this when it is still in `/data/backups`), stage it next to the live data, then redeploy. Paraph swaps the staged data in when it starts and keeps what it replaced in `/data/replaced-TIMESTAMP`; changes made after you stage are not in the restored data.

```bash
base64 < paraph.tar.zst | cpln workload exec RELEASE_NAME-paraph --gvc GVC_NAME --container paraph --stdin -- \
  sh -c 'mkdir -p /data/backups && base64 -d > /data/backups/paraph.tar.zst'
cpln workload exec RELEASE_NAME-paraph --gvc GVC_NAME --container paraph -- sh -c 'rm -rf /data/restore && mkdir -p /data/restore && PARAPH__DB__URL="sqlite:///data/restore/paraph.db?mode=rwc" PARAPH__STORAGE__DATA_DIR=/data/restore/attachments paraph restore --in /data/backups/paraph.tar.zst --confirm-empty-target && touch /data/restore/READY'
cpln workload force-redeployment RELEASE_NAME-paraph --gvc GVC_NAME
```

The log line `paraph-start: restored the staged backup` confirms the swap. Once you have checked the result, free the space: `cpln workload exec RELEASE_NAME-paraph --gvc GVC_NAME --container paraph -- sh -c 'rm -rf /data/replaced-*'`.

## Connecting

| What | Value |
|---|---|
| Editor (public, the default) | `https://<canonical>.cpln.app`, the `status.canonicalEndpoint` of `cpln workload get RELEASE_NAME-paraph --gvc GVC_NAME -o yaml` |
| Editor (custom domain) | `https://{customDomain}` |
| Editor (private) | `http://localhost:8080` through `cpln port-forward` |
| Admin login | `email` and `password` from your admin secret, on the sign-in page |
| MCP endpoint | `POST ADDRESS/mcp` with `Authorization: Bearer TOKEN`; create tokens in Paraph under Settings → Tokens |
| Internal (same GVC) | `http://RELEASE_NAME-paraph.GVC_NAME.cpln.local:8080`, when `internalAccess` allows the caller |

## Important Notes

- **Documents open at exactly one address**: the custom domain when set, else the `*.cpln.app` endpoint, else `privateUrl`. At any other address the page loads but documents do not open; with a custom domain that includes the `*.cpln.app` endpoint. An MCP client that sends an `Origin` header other than this address is refused.
- **The admin secret is applied on every start.** To change the admin password (or reset a forgotten one), update the secret and run `cpln workload force-redeployment RELEASE_NAME-paraph --gvc GVC_NAME`. The same command applies a changed OIDC or SMTP secret. Changing `email` adds another admin account rather than renaming the first.
- **Accounts come only from OIDC.** Paraph has no invitations, sign-up or password reset: without OIDC the admin is the only account (guests can still use share links). The provider must send `email_verified: true`, and the admin secret's address cannot also sign in through OIDC. Never set the admin secret's `email` to an address that has already signed in through OIDC: Paraph then stops at start-up until the secret is corrected and the workload redeployed.
- **Disabling a user at the provider does not end their Paraph session.** It stops the next sign-in only; also revoke the user's sessions in Paraph under Admin → Users & Sessions. A change to `adminGroups` membership likewise applies at the next sign-in.
- **Single replica, no clustering.** Upstream supports exactly one instance, so every upgrade or restart is a short interruption; open editors reconnect by themselves.
- **Create an OIDC or SMTP secret before the upgrade that names it.** A revision that references a secret that does not exist yet waits until it does.
- **Grow the volume with `cpln volumeset expand RELEASE_NAME-paraph-data --gvc GVC_NAME --new-size SIZE_GIB`.** `volumeset.capacity` is the size at creation; raising it on an upgrade does not resize the existing volume.
- **A newer image can migrate the database one-way.** Take a snapshot before changing `image`: `cpln volumeset snapshot create RELEASE_NAME-paraph-data --gvc GVC_NAME --snapshot-name NAME`.

## Links

- [Paraph on GitHub](https://github.com/mr-karan/paraph)
- [Self-hosting guide](https://github.com/mr-karan/paraph/blob/v0.3.4/docs/self-hosting.md)
- [Authentication and OIDC](https://github.com/mr-karan/paraph/blob/v0.3.4/docs/authentication.md)
- [MCP for AI agents](https://github.com/mr-karan/paraph/blob/v0.3.4/docs/mcp-agents.md)
- [Project site](https://paraph.page)
