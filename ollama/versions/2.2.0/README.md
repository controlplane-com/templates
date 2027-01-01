## Ollama

Deploys [Ollama](https://github.com/ollama/ollama) as a stateful workload with [Open WebUI](https://github.com/open-webui/open-webui) as a sidecar chat interface. Open WebUI starts with the admin account from a secret you create first and with self-service sign-up off, so the public endpoint is safe from the first second. At startup the ollama container downloads `defaultModel` if it is not on the volume yet.

### Architecture

- **Workload** — one stateful replica with two containers: Open WebUI on port `8080` (the exposed interface) and the Ollama API on port `11434` (reached by the UI inside the workload).
- **Volume set** — stores pulled models and Open WebUI's users, chats and documents; size it for the models you intend to run.
- **Secret** — the startup script, which starts the Ollama server.
- **Identity and policy** — `reveal` on the startup secret and on your admin and signing-key secrets.

This template does not create a GVC. With several locations in the GVC, each location runs its own independent Ollama server, GPU, volume and Open WebUI.

### Prerequisites

**Two secrets must exist BEFORE you install or upgrade.** With one missing, the deployment waits silently (see Important Notes).

1. **Open WebUI admin account** (`admin.secretName`) — a dictionary secret with the keys `email` and `password`. Open WebUI creates this administrator at first boot, before it serves anything:

   ```bash
   cpln secret create-dictionary --name my-ollama-admin --entry email=you@example.com --entry 'password=YOUR-STRONG-PASSWORD'
   ```

2. **Session signing key** (`auth.secretKeyName`) — signs every Open WebUI session. Generate it once and keep it forever; replacing it logs every user out:

   ```bash
   printf '%s' "$(openssl rand -base64 32)" | cpln secret create-opaque --name my-ollama-secret-key --encoding plain -f -
   ```

- **GPU access and quota** — GPU resources need explicit enablement for your org, and the default CPU and memory exceed the default quotas. Contact Control Plane support for both.

### Configuration

**Default model** — the model Open WebUI preselects. The ollama container downloads it in the background at startup when it is not on the volume yet, so it appears in Open WebUI a few minutes after the workload is ready (models are several GiB). Any model in the [Ollama library](https://ollama.com/library), with an optional tag (`llama3:70b`), can be used; `""` downloads nothing:
```yaml
defaultModel: llama3
```
Common alternatives: `llava`, `gemma`, `mistral`, `phi3`

**Open WebUI sign-in** — the two prerequisite secrets above, referenced by name:
```yaml
admin:
  secretName: my-ollama-admin # dictionary: email, password; read on first boot only (change the password in the UI)

auth:
  secretKeyName: my-ollama-secret-key # opaque (encoding: plain); keep it forever, replacing it logs every user out
```

**UI container** — configure the Open WebUI image and resources:
```yaml
workload:
  containers:
    ui:
      image: ghcr.io/open-webui/open-webui:v0.14.3 # pinned: `main` is a moving branch build; v0.14.3 or newer is required
      resources:
        cpu: 500m
        memory: 2Gi # Open WebUI v0.12 and later need more than 1Gi; at 1Gi it sits at the limit and API calls intermittently fail
```

**API container** — configure the Ollama image, resources, and GPU:
```yaml
workload:
  containers:
    api:
      image: ollama/ollama:0.32.15 # pinned: an untagged image resolves to `latest`
      resources:
        cpu: 6
        memory: 8Gi
      gpu:
        nvidia:
          model: t4
          quantity: 1
```

**Volume** — persistent storage for models and Open WebUI's data. Default is 10 GiB. Optionally enable autoscaling to expand as models accumulate:
```yaml
volumeset:
  initialCapacity: 10
  autoscaling:
    enabled: true
    maxCapacity: 100
    minFreePercentage: 10
    scalingFactor: 1.2
  snapshots:
    schedule: "0 3 * * *"    # volume snapshots, daily at 3am UTC; at most hourly; "" turns them off
    retentionDuration: 7d    # how long each snapshot is kept
```

The schedule is a 5-field cron in UTC with a single fixed minute: the platform takes snapshots at most hourly, and the chart refuses a more frequent schedule at render. Deleting the volume set (uninstall) takes a final snapshot whatever the schedule.

**Firewall** — restrict inbound and outbound access. Defaults to open:
```yaml
firewall:
  external:
    inboundAllowCIDR:
      - 0.0.0.0/0
    outboundAllowCIDR:
      - 0.0.0.0/0
```

**Internal access** — controls which workloads can reach Ollama internally:
```yaml
internal_access:
  type: same-gvc # options: none, same-gvc, same-org, workload-list
  workloads:
    - //gvc/my-gvc/workload/my-app
```

### Connecting

| What | Where |
|---|---|
| Open WebUI | the workload's canonical endpoint: `status.canonicalEndpoint` in `cpln workload get RELEASE_NAME-ollama --gvc GVC_NAME -o yaml` |
| Open WebUI login | the `email` and `password` from your admin secret |
| Ollama API (internal) | `http://RELEASE_NAME-ollama.GVC_NAME.cpln.local:11434` from workloads allowed by `internal_access` |

Add more users from the user menu → Admin Panel → Users, or open self-service sign-up in Settings → Admin → Authentication (New Sign Ups).

### Upgrading from 2.1.0

Version 2.2.0 moves Open WebUI from `v0.12.4` to `v0.14.3`, which fixes CVEs; Ollama stays `0.32.15`. The chart refuses an official Open WebUI tag older than `v0.14.3`, so a `workload.containers.ui.image` in your values that pins one must be changed or removed.

- **Open WebUI migrates its database on the first start, and rolling back to 2.1.0 is not supported.** Chat history is converted to one row per message. Take a volume set snapshot first: `cpln volumeset snapshot create RELEASE_NAME-ollama-vs --gvc GVC_NAME --snapshot-name before-2-2-0`, then wait until `cpln volumeset snapshot get RELEASE_NAME-ollama-vs --gvc GVC_NAME --snapshot-name before-2-2-0` shows `Completed`.
- **Everyone signs in again once.** Browser sessions now live in HTTP-only cookies, so a browser sign-in no longer returns a token and admins can no longer copy one from Settings › Profile. Scripts should use an API key, or sign in without browser headers to get a short-lived bearer token. Existing API keys keep working; a new one is shown only once, when it is created.
- **Direct Connections and Direct Integrations are gone.** Models and tool servers that users added in their own Settings are no longer used (they move to the Tether desktop app). External Tool Servers are now called Connectors (Admin Settings › Integrations › Connectors).
- **Custom tool methods and function hooks must use `async def`.** Compatible ones are converted on load; the load error names any that are not.
- **Memories saved in a shared folder become visible to everyone in that folder.** Delete any you want to keep private before upgrading.
- **Retrieval returns 10 chunks per query instead of 3** unless you saved your own Top K, so prompts with knowledge get longer.

### Upgrading from 2.0.0

Follow Upgrading from 2.1.0 as well.

The first start after the upgrade downloads `defaultModel` if it is not on the volume set yet.

### Upgrading from 1.3.0

Earlier versions started Open WebUI with no account, so the first person to reach the endpoint and sign up became its administrator. 2.0.0 seeds the admin from a secret and keeps sign-up off.

1. **Create both secrets from Prerequisites before you upgrade**, and add `admin.secretName` and `auth.secretKeyName` to your values.
2. **An install that already has accounts keeps them.** Open WebUI creates the admin from the secret only while its database has no users, so your existing administrator and users sign in as before, and the sign-up setting stored in Open WebUI stays as it is. Check that New Sign Ups is off in Settings → Admin → Authentication unless you meant to open it.
3. **An install where nobody has signed up yet** gets the admin from the secret on the upgrade.
4. **Every user is signed out once.** Earlier versions generated a new signing key on every container start; from 2.0.0 the key comes from your secret, so sessions also survive restarts.
5. **The upgrade can wait up to ~10 minutes** while the platform grants access to the new secrets. If `RELEASE_NAME-ollama` has not moved to the new version after 5 minutes, run `cpln workload force-redeployment RELEASE_NAME-ollama --gvc GVC_NAME`.

### Upgrading from 1.2.0 or earlier

Version 1.3.0 turned on daily volume snapshots; earlier versions kept snapshots for 7 days but never scheduled any. Set `volumeset.snapshots.schedule: ""` to keep them off.

### Upgrading from 1.1.2

Version 1.2.0 moves Open WebUI from `v0.11.0` to `v0.12.4`, whose image fixes Critical CVEs. The chart now refuses an official Open WebUI tag older than `v0.14.3` (see Upgrading from 2.1.0).

- **Open WebUI migrates its database on the first start, and rolling back to 1.1.2 is not supported**: `v0.11.0` cannot read the migrated database. Take a volume set snapshot first: `cpln volumeset snapshot create RELEASE_NAME-ollama-vs --gvc GVC_NAME --snapshot-name before-upgrade`, then wait until `cpln volumeset snapshot get RELEASE_NAME-ollama-vs --gvc GVC_NAME --snapshot-name before-upgrade` shows `Completed`.
- **Tool servers that users saved under Settings › Integrations are no longer used** (see Upgrading from 2.1.0).
- **Open WebUI's memory default rises from 1Gi to 2Gi.** A `workload.containers.ui.resources.memory` of 1Gi in your values keeps the old limit, at which v0.12.4 intermittently fails API calls.
- **Custom functions and tools that install pip packages need versions that support Python 3.12**, which the image now runs.

### Upgrading from 1.1.1 or earlier

Versions before 1.1.2 ran the moving `open-webui:main` build and an untagged `ollama/ollama`; this version pins `open-webui:v0.14.3` and `ollama/ollama:0.32.15`. A release on `main` may already run a newer Open WebUI than `v0.14.3`, and Open WebUI cannot read a database that a newer version migrated. When upgrading, keep the image the release runs, or pin a tag at least as new as its running version (Open WebUI shows it under Settings › About):

```yaml
workload:
  containers:
    ui:
      image: ghcr.io/open-webui/open-webui:main # or a release tag at least as new as the running one
```

Take a volume set snapshot first: `cpln volumeset snapshot create RELEASE_NAME-ollama-vs --gvc GVC_NAME --snapshot-name before-upgrade`.

### Important Notes

- **Create both secrets before installing.** A missing secret leaves the deployment waiting with empty `cpln logs`; the only signal is a `secret-does-not-exist` message in `cpln workload get-deployments RELEASE_NAME-ollama --gvc GVC_NAME`. It recovers on its own within about 10 minutes of the secret being created.
- **The admin secret is read on first boot only.** Change the admin password in Open WebUI (Settings → Account); editing the secret afterwards changes no login.
- **Never replace the signing-key secret's value**: every user is signed out.
- **`defaultModel` is downloaded once, then kept on the volume set.** The download needs outbound internet access; the ollama container's logs show `Pulled model` or an `ERROR: could not pull model` line. Changing `defaultModel` downloads the new model on the next start and keeps the old one. Pull other models in Open WebUI's model settings or with `cpln workload exec RELEASE_NAME-ollama --gvc GVC_NAME --container ollama -- ollama pull MODEL`.
- **Never expose port `11434`.** The Ollama API has no authentication; Open WebUI on `8080` is the intended interface.
- **Uninstalling deletes the volume set**, so every pulled model is downloaded again, and Open WebUI starts without its accounts and chats, on the next install.

### Links

- [Ollama documentation](https://github.com/ollama/ollama)
- [Open WebUI documentation](https://github.com/open-webui/open-webui)
- [Open WebUI environment variables](https://docs.openwebui.com/reference/env-configuration)
- [Ollama model library](https://ollama.com/library)
