# Orca

[Orca](https://github.com/stablyai/orca) (MIT) is an agent IDE: it runs many Claude Code and Codex coding agents in parallel, each in its own git worktree. This template runs Orca's headless **Remote Orca Server** on Control Plane. Your projects, worktrees, terminals, agents and agent logins live on the server, and they keep working when your laptop sleeps. You drive them from the Orca desktop and mobile apps. Optionally, every Orca workspace can get its own Control Plane sandbox.

## Architecture

- **Server**: stateful workload `RELEASE_NAME-orca`, one replica, port `6768` (Orca's WebSocket runtime, end-to-end encrypted). It runs the official Node image. On the first start it installs the pinned Orca server release, checking it against `orca.sha256`, and the agent CLIs in `orca.agents`. It runs them as the image's `node` user (uid 1000). One replica by design: Orca has no clustering, so a second replica would be a separate server.
- **Volume set**: `RELEASE_NAME-orca-data`, mounted at `/home/orca` (the server's home directory). It holds the server identity, paired devices, agent logins, repositories and worktrees, the Orca install and the agent CLIs. Daily snapshots are on by default.
- **Identity**: `RELEASE_NAME-orca-identity`, with no grants. The template has no secrets: devices get access through pairing links, and agent logins are made on the server.
- **Workspace sandboxes (optional)**: with `workspaceSandbox.enabled`, the template creates the worker sandbox `RELEASE_NAME-orca-ws` (and an identity for it) in your org's sandbox GVC. The bundled recipe runs on your computer, under your own `cpln` login. It opens one sandbox session per Orca workspace, and each session runs its own Orca server, isolated by gVisor.

## Prerequisites

- **A GVC with one location.** In each extra location, the GVC would run a separate, unrelated server.
- **The Orca desktop app** ([orca.dev](https://orca.dev)), the `cpln` CLI, and an account for each agent you use (a Claude subscription or API account, a ChatGPT plan for Codex).
- **For workspace sandboxes only:** Control Plane Sandboxes enabled for your org. Your org's sandbox GVC runs on the sandbox location, currently `oci-us-ashburn-1`. Print the GVC's name with `cpln rest get /org/ORG_NAME/gvc/-sandbox` and set it in `workspaceSandbox.gvc`. On your computer (macOS or Linux), the recipe needs bash, git, jq and a current `cpln` CLI.

## Configuration

### Server

```yaml
image: node:24.24.0-bookworm # full Debian variant (not -slim or -alpine): Orca and the agents need git, ssh and curl
orca:
  version: "1.4.310" # Orca release to install; keep your desktop and mobile apps close to it
  sha256: "3625836afe41d7b28acff6ef5610261963e7de4613a8aeec3dba2ed6f87668ff" # orca-server-linux-x64.tar.gz of that release (orca-server-sha256sums.txt)
  agents: # coding-agent CLIs installed on first start (they update themselves after); allowed: claude, codex
    - claude
    - codex
```

To change `orca.version`, also set `orca.sha256` to the `orca-server-linux-x64.tar.gz` line of that release's `orca-server-sha256sums.txt`. With a wrong checksum the server does not start, and the release already on the volume stays as it was.

### Resources and storage

```yaml
resources:
  minCpu: 500m # keep maxCpu at most 4x minCpu (stateful workload)
  minMemory: 1Gi
  maxCpu: 2000m
  maxMemory: 4Gi # each running agent uses about 300-600 MiB; raise it for many parallel agents
volumeset:
  capacity: 20 # GiB (minimum 10): server state, agent logins, repositories and worktrees
  autoscaling:
    enabled: false
    maxCapacity: 100 # GiB
    minFreePercentage: 10
    scalingFactor: 1.2
backup:
  enabled: true # scheduled snapshots of the home volume; they hold agent logins and pairing keys, so treat them as secrets
  schedule: "0 3 * * *" # cron, UTC; at most hourly (a single fixed minute)
  retention: 7d # how long each snapshot is kept
```

### Access

```yaml
publicAccess:
  enabled: false # serve wss://<canonical endpoint> to the desktop and mobile apps; off = pair through cpln port-forward
internalAccess:
  type: none # none | same-gvc | same-org | workload-list
  workloads: [] # used only with workload-list
```

### Workspace sandboxes

```yaml
workspaceSandbox:
  enabled: false
  gvc: "" # your org's sandbox GVC; `cpln rest get /org/ORG_NAME/gvc/-sandbox` prints its name
  identity: "" # an identity in the sandbox GVC the worker runs as; "" = one the template creates, with no access
  maxWorkspaces: 2 # workspaces at once (1-500); each needs the recipe's memory (3072 MB) plus 256 MB of the worker
  scaleToZeroDelay: 300 # idle seconds before the worker sleeps (30-3600); a running workspace keeps it awake
  worker:
    cpu: "4"
    memory: 8Gi # orgs with a 4 GiB per-workload quota: 4Gi with maxWorkspaces: 1
```

The worker needs `maxWorkspaces × (session memory + 256) + 128` MiB. Session memory is `ORCA_CPLN_MEMORY_MB` in the recipe, 3072 by default. Workspaces always have internet access: they download Orca and the agents, clone and push code and call the agents' APIs.

## Connecting

The first start takes a few minutes while the server downloads Orca and installs the agents. The log line starting with `orca-chart: create a pairing link` shows when it is ready.

**1. Make a pairing link.** With the default private access, keep a port-forward open on your computer, then make a link for the forwarded address:

```bash
cpln port-forward RELEASE_NAME-orca 6768:6768 --gvc GVC_NAME
cpln workload exec RELEASE_NAME-orca --gvc GVC_NAME -- orca pair --address ws://127.0.0.1:6768
```

With `publicAccess.enabled: true`, no port-forward is needed. Use the `status.canonicalEndpoint` of `cpln workload get RELEASE_NAME-orca --gvc GVC_NAME`, without `https://`. The mobile app needs public access; add `--mobile` to get a QR code:

```bash
cpln workload exec RELEASE_NAME-orca --gvc GVC_NAME -- orca pair --address wss://CANONICAL_HOST
```

**2. Pair.** In the desktop app, open **Settings → Remote Orca Servers → Add server** and paste the `orca://pair?code=…` link. Each link pairs one device.

**3. Sign the agents in, once, on the server.** The logins stay on the volume. Never copy a login from your laptop: Claude's refresh token rotates, so both copies would be signed out.

```bash
cpln workload connect RELEASE_NAME-orca --gvc GVC_NAME
orca account add --agent claude   # and: orca account add --agent codex
```

**Manage devices** in `cpln workload connect`: `orca pair devices` lists paired devices and links, and `orca pair revoke DEVICE_ID` disconnects one immediately and revokes the links it created.

## Per-workspace sandboxes

With `workspaceSandbox.enabled`, Orca's **Run on** picker can place a workspace in its own Control Plane sandbox. The recipe in [`files/recipe`](files/recipe) tells Orca how. The recipe scripts run on your computer with your `cpln` login, which needs `connect` and `view` on the worker. They copy your repository into the session from a git bundle, so no git token is needed, and unpushed commits come along.

1. In the repository's default branch, put the scripts in `scripts/orca-cpln/`:
   ```bash
   mkdir -p scripts/orca-cpln && cd scripts/orca-cpln
   for f in lib.sh create.sh suspend.sh resume.sh destroy.sh cpln.env.example orca.yaml.example; do
     curl -fsSLO "https://raw.githubusercontent.com/controlplane-com/templates/main/orca/versions/1.0.0/files/recipe/$f"
   done
   chmod +x *.sh && cp cpln.env.example cpln.env
   ```
2. Fill in `cpln.env`. `helm install` prints the org, sandbox GVC and worker values. The other settings are the session's runtime (`runsc` gVisor, or `runc`), image, memory, lifetime and Orca version. An empty Orca version uses the version of the Orca app on your computer.
3. Merge `orca.yaml.example` into the repository's `orca.yaml`, and commit both. Orca reads recipes only from the default branch.
4. In Orca, create a workspace and choose **Run on → Control Plane sandbox**. Suspending the workspace in Orca stops its server, so the worker can sleep; resuming starts it again, and deleting the workspace deletes its session.

## Important Notes

- **A pairing link is a password.** Anyone who holds it gets the server's terminals and your agent logins. Upstream calls Remote Servers beta, so keep the server private unless you need the mobile app.
- Agents run in their own home on the server. Clone repositories there and give it git credentials, for example with `gh auth login` in `cpln workload connect`.
- A restart (an upgrade, or `cpln workload force-redeployment`) stops every running agent and terminal. Paired apps reconnect when the server is back.
- Keep your apps close to `orca.version`. An app too far ahead or behind reports an incompatible protocol version; raise `orca.version` (with its checksum) or update the app.
- **Workspace sessions are not durable.** A worker restart, such as an upgrade that changes the worker or platform maintenance, ends every session. Commit and push from workspaces often. Repositories on the server's volume are durable.
- A running workspace keeps the worker, and its billing, awake. Suspend or delete workspaces you are not using. Each session also ends `ORCA_CPLN_TIMEOUT_HOURS` after it was created or last resumed (7 days by default). A full worker refuses new workspaces until one is deleted.
- Under `runsc`, a workspace that goes over its memory ends with everything in it; raise `ORCA_CPLN_MEMORY_MB` (and `worker.memory`) for heavy builds.
- Workspaces are public preview URLs, where the pairing code is the credential. The recipe checks the pinned Orca release against its embedded checksum. For another version, it checks against the release's own checksum file.
- Turning `workspaceSandbox.enabled` off, or uninstalling, deletes the worker and every workspace on it.
- Orca's Slack, GitHub and Linear bot connectors need an Orca Cloud sign-in (`orca auth login`). Schedules work without one.
- Orca collects anonymous usage data; see the upstream README to opt out.
- Uninstalling deletes the volume, with every repository, worktree and agent login on it.

## Links

- [Orca on GitHub](https://github.com/stablyai/orca)
- [Remote Orca servers](https://github.com/stablyai/orca/blob/v1.4.310/docs/site/content/docs/remote-servers.mdx)
- [Per-workspace environment recipes](https://github.com/stablyai/orca/blob/v1.4.310/src/cli/skills/guides/orca-per-workspace-env.md)
- [Control Plane sandboxes](https://docs.controlplane.com/concepts/sandbox)
