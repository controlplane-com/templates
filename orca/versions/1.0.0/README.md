# Orca

[Orca](https://github.com/stablyai/orca) (MIT) is an agent IDE: it runs many Claude Code and Codex coding agents in parallel, each in its own git worktree. This template runs Orca's headless **Remote Orca Server** on Control Plane. Your projects, worktrees, terminals, agents and agent logins live on the server, and they keep working when your laptop sleeps. You drive them from the Orca desktop and mobile apps. Optionally, every Orca workspace can get its own Control Plane sandbox.

## Architecture

- **Server**: stateful workload `RELEASE_NAME-orca`, one replica, port `6768` (Orca's WebSocket runtime, end-to-end encrypted). It runs the official Node image. On the first start it installs the pinned Orca server release, checking it against `orca.sha256`, and the agent CLIs in `orca.agents`. It runs them as the image's `node` user (uid 1000). One replica by design: Orca has no clustering, so a second replica would be a separate server.
- **Volume set**: `RELEASE_NAME-orca-data`, mounted at `/home/orca` (the server's home directory). It holds the server identity, paired devices, agent logins, repositories and worktrees, the Orca install and the agent CLIs. Daily snapshots are on by default.
- **Identity**: `RELEASE_NAME-orca-identity`, with no grants. The template has no secrets: devices get access through pairing links, and agent logins are made on the server.
- **Control Plane MCP server**: with `cplnMcp.enabled` (the default), the first start lists `https://mcp.cpln.io/mcp?toolsets=full` in the server's MCP servers, for its Claude and Codex agents. Nobody is signed in at install.
- **Workspace sandboxes (optional)**: with `workspaceSandbox.enabled`, the template creates the worker sandbox `RELEASE_NAME-orca-ws` (and an identity for it) in your org's sandbox GVC. The bundled recipe runs on your computer, under your own `cpln` login. It opens one sandbox session per Orca workspace, and each session runs its own Orca server, isolated by gVisor.

## Prerequisites

- **A GVC with one location.** In each extra location, the GVC would run a separate, unrelated server.
- **The Orca desktop app** ([orca.dev](https://orca.dev)), the `cpln` CLI, and an account for each agent you use (a Claude subscription or API account, a ChatGPT plan for Codex).
- **For workspace sandboxes only:** Control Plane Sandboxes enabled for your org. Your org's sandbox GVC runs on the sandbox location, currently `oci-us-ashburn-1`. Print the GVC's name with `cpln rest get /org/ORG_NAME/gvc/-sandbox` and set it in `workspaceSandbox.gvc`. On your computer (macOS or Linux), the recipe needs bash, git, jq and `cpln` CLI 3.20.0 or later (for `cpln cp --session`).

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

To change `orca.version`, also set `orca.sha256` to the `orca-server-linux-x64.tar.gz` line of that release's `orca-server-sha256sums.txt`. With a wrong checksum the server does not start, and the release already on the volume stays as it was. Fix the value and upgrade again; after the failed starts the restart can take several minutes.

### Control Plane MCP server

```yaml
cplnMcp:
  enabled: true # list https://mcp.cpln.io on the server's first start; sign in once (OAuth) under Settings > MCP servers with this server selected
```

The server is listed once, on the first start of a server with no MCP list yet. Later edits and removals in the app are kept, and changing `cplnMcp.enabled` on an upgrade does not change the list.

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

A change of either takes from about 30 seconds to 10 minutes to reach the firewall.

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

The first start takes a few minutes while the server downloads Orca and installs the agents. It is ready when `cpln workload get-deployments RELEASE_NAME-orca --gvc GVC_NAME` shows `ready: true`; its log line starting with `orca-chart: pairing:` gives the exact commands below for your release.

**1. Make a pairing link.** With the default private access, keep a port-forward open on your computer, then make a link for the forwarded address:

```bash
cpln port-forward RELEASE_NAME-orca 6768:6768 --gvc GVC_NAME
cpln workload exec RELEASE_NAME-orca --gvc GVC_NAME -- orca pair --address ws://127.0.0.1:6768
```

With `publicAccess.enabled: true`, no port-forward is needed. Use the `status.canonicalEndpoint` of `cpln workload get RELEASE_NAME-orca --gvc GVC_NAME`, without `https://`:

```bash
cpln workload exec RELEASE_NAME-orca --gvc GVC_NAME -- orca pair --address wss://CANONICAL_HOST
```

The mobile app needs public access and its own kind of link; it refuses a desktop link. Add `--mobile` (and `--rotate` for a fresh link) to print a QR code:

```bash
cpln workload exec RELEASE_NAME-orca --gvc GVC_NAME -- orca pair --mobile --rotate --address wss://CANONICAL_HOST
```

**2. Pair.** In the desktop app, open **Settings → Remote Orca Servers → Add server** and paste the `orca://pair?code=…` link. In the mobile app, tap **Pair** and scan the QR code. Each link pairs one device.

**3. Set up the server's user, once.** Orca and its agents run as the image's `node` user, whose home is the volume. `cpln workload connect` opens a root shell, so switch to that user first; everything below then lands in the volume and survives restarts:

```bash
cpln workload connect RELEASE_NAME-orca --gvc GVC_NAME
su - node
orca account add --agent claude      # and: orca account add --agent codex
git config --global user.name "Your Name"
git config --global user.email you@example.com
git config --global credential.helper store   # the first HTTPS push asks for a username and a token, then remembers them
```

Never copy an agent login from your laptop: Claude's refresh token rotates, so both copies would be signed out. For SSH remotes, create a key in the same shell with `ssh-keygen -t ed25519` and add `~/.ssh/id_ed25519.pub` to your git host.

**4. Sign in to the Control Plane MCP server.** In the desktop app, open **Settings → MCP servers** and pick this server in the host picker at the top right (not your computer). Next to **cpln**, choose **Sign in** and finish the Control Plane login in the browser. The login is stored on the volume, and the server's agents can then use the Control Plane tools with your access. Workspace sandboxes run their own Orca and do not get this list.

**Manage devices** in the same shell: `orca pair devices` lists paired devices and links, and `orca pair revoke DEVICE_ID` disconnects one immediately and revokes the links it created.

## Per-workspace sandboxes

With `workspaceSandbox.enabled`, Orca's **Run on** picker can place a workspace in its own Control Plane sandbox. The recipe in [`files/recipe`](files/recipe) tells Orca how. The recipe scripts run on your computer with your `cpln` login, which needs `connect` and `view` on the worker. They copy your repository into the session from a git bundle, so no git token is needed, and unpushed commits come along.

Orca offers per-workspace environments only when **Cloud VM** is turned on in its experimental settings, and only for a project whose repository has a network git remote (`origin` on GitHub or another git host). Orca reads the remote when the project is added: after adding one, remove the project from Orca and add it again.

**Sandbox workspaces are driven from the desktop app, not from the server.** Orca runs per-workspace environment recipes only for projects on the computer running the desktop app, so add the project with **Host** set to your computer, not to the Remote Orca Server. Once a workspace is created, its agent runs in the sandbox and keeps working while your computer sleeps; creating, suspending, resuming and deleting workspaces need the desktop app, and the mobile app cannot start one.

1. In the repository's default branch, put the scripts in `scripts/orca-cpln/`:
   ```bash
   mkdir -p scripts/orca-cpln && cd scripts/orca-cpln
   for f in lib.sh create.sh suspend.sh resume.sh destroy.sh cpln.env.example orca.yaml.example; do
     curl -fsSLO "https://raw.githubusercontent.com/controlplane-com/templates/main/orca/versions/1.0.0/files/recipe/$f"
   done
   chmod +x *.sh && cp cpln.env.example cpln.env
   ```
2. Fill in `cpln.env`: your org, the sandbox GVC and worker that `helm install` prints, and the `cpln` profile for that org (`ORCA_CPLN_PROFILE`; empty uses your default profile). The other settings are the session's runtime (`runsc` gVisor, or `runc`), image, memory, lifetime and Orca version. An empty Orca version uses the version of the Orca app on your computer.
3. Merge `orca.yaml.example` into the repository's `orca.yaml`, and commit both. Orca reads recipes only from the default branch.
4. In Orca, create a workspace and choose **Run on → Control Plane sandbox**. After it starts, Orca checks the workspace: agent sign-in warnings are expected until step 5, and the check that reaches `origin` fails for a private repository until git is signed in there. Choose **Open anyway**; **Dismiss** deletes the workspace. Suspending the workspace in Orca stops its server, so the worker can sleep; resuming starts it again, and deleting the workspace deletes its session.
5. Each workspace has its own agent logins. Open a terminal in the workspace in Orca and run `orca-ide account add --agent claude` (or `codex`) once. To push from the workspace, sign git in there too (`git config --global credential.helper store`; the first push asks for a username and a token).

## Important Notes

- **A pairing link is a password:** it gives the server's terminals and your agent logins. Keep the server private unless you need the mobile app (upstream calls Remote Servers beta), and revoke links you no longer use.
- A restart (an upgrade or `cpln workload force-redeployment`) stops every running agent and terminal; paired apps reconnect afterwards.
- If an app reports an incompatible protocol version, raise `orca.version` (with its checksum) or update the app.
- **Push work from workspaces often:** a worker restart (an upgrade that changes the worker, or platform maintenance) ends every session. Turning `workspaceSandbox.enabled` off, or uninstalling, deletes the worker and every workspace on it.
- A running workspace keeps the worker awake and billed: suspend or delete workspaces you are not using. Sessions end `ORCA_CPLN_TIMEOUT_HOURS` after create or the last resume.
- Under `runsc`, a workspace that exceeds its memory ends; raise `ORCA_CPLN_MEMORY_MB` (and `worker.memory`) for heavy builds.
- Orca's Slack, GitHub and Linear bot connectors need an Orca Cloud sign-in (`orca auth login`); schedules do not.
- **Uninstalling deletes the volume** with every repository and worktree, but takes a final snapshot of it first, kept for `backup.retention`. That snapshot, like the scheduled ones, holds the agent logins, the Control Plane MCP login, git credentials and pairing keys. Before uninstalling, sign the agents out and revoke paired devices if the snapshot must not hold live credentials, and delete scheduled snapshots you do not want kept: list them with `cpln volumeset snapshot get RELEASE_NAME-orca-data --gvc GVC_NAME`, then `cpln volumeset snapshot delete RELEASE_NAME-orca-data --gvc GVC_NAME --snapshot-name SNAPSHOT_NAME`. Once the volume set is deleted, its snapshots (the final one included) can no longer be listed or deleted; they expire after `backup.retention`.

## Links

- [Orca on GitHub](https://github.com/stablyai/orca)
- [Remote Orca servers](https://github.com/stablyai/orca/blob/v1.4.310/docs/site/content/docs/remote-servers.mdx)
- [Per-workspace environment recipes](https://github.com/stablyai/orca/blob/v1.4.310/src/cli/skills/guides/orca-per-workspace-env.md)
- [Control Plane sandboxes](https://docs.controlplane.com/concepts/sandbox)
