# Uptime Kuma

> **Upgrading from 1.0.0:** resource blocks that expose both a floor and a ceiling now name the
> ceiling `maxCpu`/`maxMemory` instead of `cpu`/`memory`, so it is no longer ambiguous which number
> is the limit. Rename those two keys in your values; an upgrade that still carries the old names is
> refused at render. Blocks that expose only a limit keep the bare `cpu`/`memory` names.

> **Upgrading from 1.2.0 or earlier:** the image moves to Uptime Kuma 2.5.13, which migrates the
> SQLite database on its first start. Rolling back to the previous image afterwards is not
> supported, so snapshot the volume set before upgrading
> (`cpln volumeset snapshot create RELEASE_NAME-uptime-kuma-data --gvc GVC_NAME --snapshot-name NAME`) and wait until
> `cpln volumeset snapshot get RELEASE_NAME-uptime-kuma-data --gvc GVC_NAME --snapshot-name NAME` shows `Completed`. TCP Port monitors that checked TLS or
> STARTTLS become plain TCP checks. Values that pin an `image` older than 2.5.8 are refused at
> render; set `image: louislam/uptime-kuma:2.5.13` or remove `image` from your values.

> **Upgrading from 1.4.0:** the image moves from Uptime Kuma 2.5.8 to 2.5.13 (security fixes, no
> database migration). If your values pin `image`, set it to `louislam/uptime-kuma:2.5.13`, or the
> upgrade keeps running 2.5.8.

> **Upgrading from 1.5.0 or earlier:** `publicAccess.enabled` now defaults to `true`, so a CLI
> upgrade whose values omit `publicAccess` makes the dashboard and status pages public. Your
> existing admin account is kept and still guards the dashboard; pass
> `--set publicAccess.enabled=false` to stay private. The new admin secret is not needed: the
> release reads it only while the instance has no admin account. If you never finished the setup
> page, create the secret first (see Prerequisites) and the upgrade creates the account from it.

This app deploys [Uptime Kuma](https://github.com/louislam/uptime-kuma), a self-hosted uptime monitoring tool — HTTP(s)/TCP/DNS checks, alerts through 90+ notification providers, and public status pages. A single stateful workload with its SQLite database on a persistent volume. The admin account is created from a secret you provide before anything is reachable, and the dashboard and status pages are served on the canonical `*.cpln.app` endpoint, and optionally on your own domain.

## Architecture

- **Uptime Kuma**: stateful workload, single replica, serving the dashboard, monitoring engine, and status pages on port 3001 (HTTP + WebSocket). On first start it creates the admin account from your admin secret; it serves nothing until an admin account exists.
- **Volumeset**: 10 GiB persistent volume at `/app/data` — SQLite database, uploads, and generated keys; snapshotted daily (kept 7 days), plus a final snapshot on delete.
- **Identity + policy**: `reveal` on exactly one secret, your admin secret.
- **Domain** (optional): a Control Plane domain for `customDomain`, routed to the workload.

## Prerequisites

**A dictionary secret with the admin login must exist BEFORE you install:**

```bash
cpln secret create-dictionary --name my-uptime-kuma-admin \
  --entry username=admin \
  --entry password="$(openssl rand -hex 16)"
```

Use a password of at least 8 characters that mixes letters and digits; Uptime Kuma refuses weaker ones. Read it back with `cpln secret reveal my-uptime-kuma-admin`. The secret is read once, to create the account; change the password later in Uptime Kuma (Settings → Security). Until the secret exists, Uptime Kuma stays unavailable, and its logs (`cpln logs '{gvc="GVC_NAME", workload="RELEASE_NAME-uptime-kuma"}'`) name the secret it is waiting for; it starts serving on its own within a few minutes of the secret being created.

**Custom domain (optional)**: the domain must be [registered with Control Plane](https://docs.controlplane.com/guides/configure-domain), and the hostname needs a CNAME before you install (see Custom domain).

## Configuration

### Uptime Kuma

```yaml
image: louislam/uptime-kuma:2.5.13

resources:
  maxCpu: 500m
  maxMemory: 512Mi
  minCpu: 125m
  minMemory: 256Mi

volumeset:
  capacity: 10                # GiB (minimum 10) — SQLite database, uploads, and generated keys
  snapshots:
    schedule: "0 3 * * *"    # snapshots of the data volume, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most
hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall)
takes a final snapshot whatever the schedule.

### Admin account

```yaml
admin:
  secretName: my-uptime-kuma-admin  # dictionary secret with `username` and `password`; must exist before a fresh install
```

### Access

```yaml
publicAccess:
  enabled: true               # dashboard + public status pages on the canonical *.cpln.app endpoint

customDomain: ""              # e.g. status.example.com; needs publicAccess and a CNAME (see Custom domain); "" = off

internalAccess:               # internal firewall scope (in-GVC callers, e.g. status-page consumers)
  type: same-gvc              # none, same-gvc, same-org, workload-list
  workloads: []               # used with workload-list, e.g. //gvc/GVC/workload/NAME
```

With `publicAccess.enabled: false`, reach the dashboard with
`cpln port-forward RELEASE_NAME-uptime-kuma 3001:3001 --gvc GVC_NAME` and open http://localhost:3001.
A firewall change takes 30 seconds to a few minutes to take effect.

## Custom domain

`customDomain` serves the dashboard and every status page on your own hostname as well as on the
`*.cpln.app` endpoint; the platform issues and renews the TLS certificate. Before you install (or
upgrade with it set):

1. [Register the domain](https://docs.controlplane.com/guides/configure-domain) with Control Plane; skip this when its apex domain is already verified in your org.
2. Add a `CNAME` from the hostname to `{gvcAlias}.cpln.app` (`cpln gvc get GVC_NAME -o yaml` shows the alias).
3. Set `customDomain: status.example.com`. The domain is usually ready within a few minutes: `cpln domain get status.example.com`.

Uptime Kuma's own per-status-page "Domain Names" setting is separate, and the chart does not set it up.

## Connecting

| What | Value |
|---|---|
| Dashboard | `https://<canonical>.cpln.app` — `status.canonicalEndpoint` of `cpln workload get RELEASE_NAME-uptime-kuma --gvc GVC_NAME -o yaml` — or `https://{customDomain}` |
| Status pages | `https://<canonical>.cpln.app/status/{slug}` or `https://{customDomain}/status/{slug}` — no login required |
| Internal (same GVC) | `http://RELEASE_NAME-uptime-kuma.GVC_NAME.cpln.local:3001` |
| Login | `username` and `password` from your admin secret |

Monitors, notification providers, and status pages are all configured in the app UI after login — none of them are deploy-time values. With a custom domain, set it as the Primary Base URL in Settings → General so notification links point at it.

## Important Notes

- **The admin secret is used once.** It creates the account on first start; an instance that already has an admin never reads it, so editing the secret or pointing `admin.secretName` at another one changes nothing.
- **TCP Port monitors cannot detect a closed or unreachable external port** — outbound connections pass through the platform's sidecar, which completes the TCP handshake itself, so such a monitor stays UP. Watch external services with HTTP(s), keyword or DNS monitors instead; HTTP monitors do report a dead port as DOWN.
- **No HA / multi-replica** — upstream supports exactly one instance (no clustering), so the workload is pinned to 1 replica. A restart means a brief monitoring gap; monitors resume automatically on boot, and all data survives on the volumeset.
- **No cloud backups in this version** — durability is the persistent volume plus its daily snapshots and a final snapshot on uninstall. Uninstalling and reinstalling starts a fresh instance, whose admin account is created from the admin secret again.
- **Forgot the admin password?** `cpln workload exec RELEASE_NAME-uptime-kuma --gvc GVC_NAME --container uptime-kuma --stdin --tty -- npm run reset-password`, then enter the new password twice (upstream's documented recovery).
- **Upgrading from 1.3.0 or earlier turns on daily volume snapshots.** Earlier versions kept snapshots for 7 days but never scheduled any, so none were taken. Set `volumeset.snapshots.schedule: ""` to keep them off.

## Links

- [Uptime Kuma on GitHub](https://github.com/louislam/uptime-kuma)
- [Wiki / documentation](https://github.com/louislam/uptime-kuma/wiki)
- [Environment variables reference](https://github.com/louislam/uptime-kuma/wiki/Environment-Variables)
- [Docker image tags and variants](https://github.com/louislam/uptime-kuma/wiki/Docker-Tags)
- [Reverse proxy / WebSocket notes](https://github.com/louislam/uptime-kuma/wiki/Reverse-Proxy)
