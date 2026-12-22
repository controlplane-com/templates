# Orca

[Orca](https://github.com/stablyai/orca) (MIT) is an agent IDE: it runs many Claude Code and Codex coding agents in parallel, each in its own git worktree. This template runs Orca's headless **Remote Orca Server** on Control Plane. Your projects, worktrees, terminals, agents and agent logins live on the server, and they keep working when your laptop sleeps. You drive them from the Orca desktop and mobile apps. Optionally, every Orca workspace can get its own Control Plane sandbox.

## Architecture

- **Server**: stateful workload `RELEASE_NAME-orca`, one replica, port `6768` (Orca's WebSocket runtime, end-to-end encrypted). It runs the official Node image. On the first start it installs the pinned Orca server release, checking it against `orca.sha256`, and the agent CLIs in `orca.agents`. It runs them as the image's `node` user (uid 1000). One replica by design: Orca has no clustering, so a second replica would be a separate server.
- **Volume set**: `RELEASE_NAME-orca-data`, mounted at `/home/orca` (the server's home directory). It holds the server identity, paired devices, agent logins, repositories and worktrees, the Orca install and the agent CLIs. Daily snapshots are on by default.
- **Identity**: `RELEASE_NAME-orca-identity`, with no grants. The template has no secrets: devices get access through pairing links, and agent logins are made on the server.
- **Control Plane MCP server**: with `cplnMcp.enabled` (the default), the first start lists `https://mcp.cpln.io/mcp?toolsets=full` in the server's MCP servers, for its Claude and Codex agents. Nobody is signed in at install.
- **Workspace sandboxes (optional)**: with `workspaceSandbox.enabled`, the template creates the identity `RELEASE_NAME-orca-ws` in your org's sandbox GVC, with the size of each workspace in its tags. The **Control Plane Sandboxes** Orca plugin, built from the recipe in [`files/recipe`](files/recipe), runs on your computer under your own `cpln` login. It creates one Control Plane dev sandbox per Orca workspace, running as that identity. Each one is a microVM with its own home volume, which keeps the repository, Orca and the agents' logins until the workspace is deleted, and runs its own Orca server.

## Prerequisites

- **A GVC with one location.** In each extra location, the GVC would run a separate, unrelated server.
- **The Orca desktop app** ([orca.dev](https://orca.dev)), the `cpln` CLI, and an account for each agent you use (a Claude subscription or API account, a ChatGPT plan for Codex).
- **For workspace sandboxes only:** Control Plane Sandboxes enabled for your org. Your org's sandbox GVC runs on the sandbox location, currently `oci-us-ashburn-1`. Print the GVC's name with `cpln rest get /org/ORG_NAME/gvc/-sandbox` and set it in `workspaceSandbox.gvc`. Orca itself can run in that GVC or in another one. On your computer (macOS or Linux), the recipe needs bash, git, jq and `cpln` CLI 3.20.0 or later (for `cpln sandbox dev`), logged in to that org. Pushing from workspaces needs a GitHub fine-grained token (see below).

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
  identity: "" # an identity in the sandbox GVC the workspaces run as; "" = the template's, with no access
  cpu: "2"
  memory: 4Gi
  diskGb: 10 # the home volume of each workspace, in GB (at least 10)
```

Each workspace's sandbox has this size; a change applies to workspaces created afterwards. Workspaces always have internet access: they download Orca, clone and push code and call the agents' APIs. Workspace code reaches Control Plane or cloud resources only through what you grant the identity (with `identity`, one you manage).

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

With `workspaceSandbox.enabled`, Orca's **Run on** picker can place each workspace in its own Control Plane dev sandbox. The recipe runs on your computer with your `cpln` login, which needs to create, read and delete workloads in the sandbox GVC, `connect` to them, and use the workspace identity. Nothing goes in your repository.

**Sandbox workspaces are driven from the desktop app, not from the server.** Orca runs per-workspace environment recipes only for projects on the computer running the desktop app, so add the project with **Host** set to your computer, not to the Remote Orca Server. Once a workspace is created, its agents run in the sandbox and keep working while your computer sleeps; creating, suspending, resuming and deleting workspaces need the desktop app, and the mobile app cannot start one.

**Setup at a glance.** Each step says who does it and how to check it, so an AI agent helping you can run the checks and tell you which steps are yours. On macOS the Orca CLI is `/Applications/Orca.app/Contents/Resources/bin/orca` (`orca-ide` on Linux).

| Step | Who | Done when |
|---|---|---|
| Install the template with `workspaceSandbox.enabled: true` | you or an agent | `cpln identity get RELEASE_NAME-orca-ws --gvc SANDBOX_GVC_NAME` shows the tag `orca.controlplane.com/workspace-defaults: "true"` |
| `cpln` 3.20.0 or later, logged in to that org; `git` and `jq` installed | you or an agent | `cpln version` reports 3.20.0 or later; `cpln profile get` shows the org on the default profile (or set `ORCA_CPLN_PROFILE`, step 2) |
| 1. Add the catalog and install the plugin | you, or an agent after you approve | `orca plugin list` shows `controlplane-com.controlplane-sandbox` with status `idle` |
| 2. Settings | only to override | `~/.config/orca-cpln/cpln.env` holds only the keys you need |
| 3. Git token | you: create it on GitHub and type it in | `grep -c ORCA_CPLN_GIT_TOKEN ~/.config/orca-cpln/cpln.env` prints `1` (an agent never needs to see the token) |
| 4. Create a workspace | you, in the desktop app | the create output ends with `Ready: sandbox orca-…`; `cpln sandbox dev get --gvc SANDBOX_GVC_NAME` lists it |
| 5. Delete the workspace when done | you, in the desktop app | that list no longer shows it |

An agent can do step 1 from the CLI: `orca plugin catalog add https://github.com/controlplane-com/templates.git --ref main`, then `orca plugin install controlplane-com.controlplane-sandbox`. Each command first exits with code 3 and prints a fingerprint and what it grants; the agent shows you that and re-runs with `--approve FINGERPRINT` only after you agree.

**1. Install the plugin, once per computer.** In Orca, open **Settings → Plugins**, open **⋯** next to **Add plugin** and choose **Catalog sources…**. Add the Git URL `https://github.com/controlplane-com/templates.git` with the Git ref `main`. Find **Control Plane Sandboxes** (filter by the Control Plane catalog), choose **Install**, then **Enable**: enabling approves the recipe the plugin adds.

**2. Check the settings.** The recipe finds its target by itself: the org of your `cpln` profile, the org's sandbox GVC, and the identity this template tagged in it. To override, put settings in `~/.config/orca-cpln/cpln.env` (or the file named by `ORCA_CPLN_ENV_FILE`); [`cpln.env.example`](files/recipe/cpln.env.example) lists every key. Set `ORCA_CPLN_PROFILE` when your default profile is for another org, and `ORCA_CPLN_IDENTITY` when the sandbox GVC holds the identities of several orca releases.

**3. Give the workspaces a Git credential.** Orca checks that each new workspace can read `origin` and push to it. Create a GitHub fine-grained token limited to the repositories you use, with **Contents: Read and write** (add **Pull requests: Read and write** if agents should open pull requests). Store it without showing it on screen: run the second line, paste the token and press Enter. To replace a token, run it again: the last line wins.

```bash
mkdir -p ~/.config/orca-cpln && umask 077
read -s T && printf 'ORCA_CPLN_GIT_TOKEN=%s\n' "$T" >> ~/.config/orca-cpln/cpln.env && unset T && chmod 600 ~/.config/orca-cpln/cpln.env
```

The recipe installs the token as each new workspace's Git credential, and pushes are made as the token's owner. Without one, a workspace cannot push, and on a private repository it cannot read `origin`; **Open anyway** still opens it. Workspaces have git but not the GitHub CLI.

**4. Create a workspace.** Turn on **Cloud VM** in Orca's experimental settings. In a project whose repository has a network git remote (`origin` on GitHub or another git host), choose **New workspace → Run on → Control Plane sandbox**. Orca refuses sandbox workspaces for a project without a remote; after adding one, Orca re-checks the project within a few minutes. The recipe creates the workspace's sandbox (about 90 seconds), copies the repository in from a git bundle, so unpushed commits come along, and starts Orca in it. The sandbox is named `orca-`, the repository name and a hash. Each workspace has its own agent logins: open a terminal in it and run `orca-ide account add --agent claude` (or `codex`) once.

**5. Suspend, resume and delete.** Suspending a workspace stops its sandbox: running agents and terminals stop, the home volume stays, and only the volume is billed. Resuming starts the sandbox again (one to two minutes) and starts Orca; repositories, commits and agent logins are as you left them. A workspace that is not suspended keeps its sandbox running and billed, also while no app is connected. Deleting the workspace deletes its sandbox and home volume, and so does **Dismiss** on a failed create. **Settings → Cloud VMs** lists the VMs Orca knows, and **Cleanup** deletes one. Delete a project's sandbox workspaces before removing the project: once the project is gone, Orca cannot clean up ("Repo not found"), and the sandbox keeps running. List and delete such a sandbox with:

```bash
cpln sandbox dev get --gvc SANDBOX_GVC_NAME
cpln sandbox dev delete SANDBOX_NAME --gvc SANDBOX_GVC_NAME
```

**Keeping the recipe in the repository instead.** To version the recipe with your code, copy the scripts into the default branch and merge [`orca.yaml.example`](files/recipe/orca.yaml.example) into its `orca.yaml`. A repository recipe with the id `controlplane` takes the place of the plugin's in that repository, and it also reads `scripts/orca-cpln/cpln.env` (never commit a token there).

```bash
mkdir -p scripts/orca-cpln && cd scripts/orca-cpln
for f in lib.sh create.sh suspend.sh resume.sh destroy.sh cpln.env.example orca.yaml.example; do
  curl -fsSLO "https://raw.githubusercontent.com/controlplane-com/templates/main/orca/versions/1.2.0/files/recipe/$f"
done
chmod +x *.sh
```

## Important Notes

- **A pairing link is a password:** it gives the server's terminals and your agent logins. Keep the server private unless you need the mobile app (upstream calls Remote Servers beta), and revoke links you no longer use.
- A restart (an upgrade or `cpln workload force-redeployment`) stops every running agent and terminal; paired apps reconnect afterwards.
- If an app reports an incompatible protocol version, raise `orca.version` (with its checksum) or update the app.
- A workspace's files live on its home volume until the workspace is deleted; push work you want to keep anyway. Turning `workspaceSandbox.enabled` off, or uninstalling, deletes the identity but not the workspace sandboxes: delete those workspaces in Orca first.
- **Upgrading from 1.1.0 deletes the shared worker and every 1.1.0 workspace on it.** Push their work and delete those workspaces in Orca first, then upgrade, then update the plugin (it needs 1.2.0, and says so with an older release).
- **`ORCA_CPLN_GIT_TOKEN` is a credential:** keep `cpln.env` readable only by you (the recipe warns otherwise). Each workspace gets the token, and its agents act as you on those repositories.
- For heavy builds, raise `workspaceSandbox.cpu` and `memory`, or set `ORCA_CPLN_CPU` and `ORCA_CPLN_MEMORY` in `cpln.env` for your own workspaces.
- Orca's Slack, GitHub and Linear bot connectors need an Orca Cloud sign-in (`orca auth login`); schedules do not.
- **Uninstalling deletes the volume** with every repository and worktree, but takes a final snapshot of it first, kept for `backup.retention`. That snapshot, like the scheduled ones, holds the agent logins, the Control Plane MCP login, git credentials and pairing keys. Before uninstalling, sign the agents out and revoke paired devices if the snapshot must not hold live credentials, and delete scheduled snapshots you do not want kept: list them with `cpln volumeset snapshot get RELEASE_NAME-orca-data --gvc GVC_NAME`, then `cpln volumeset snapshot delete RELEASE_NAME-orca-data --gvc GVC_NAME --snapshot-name SNAPSHOT_NAME`. Once the volume set is deleted, its snapshots (the final one included) can no longer be listed or deleted; they expire after `backup.retention`.

## Links

- [Orca on GitHub](https://github.com/stablyai/orca)
- [Remote Orca servers](https://github.com/stablyai/orca/blob/v1.4.310/docs/site/content/docs/remote-servers.mdx)
- [Orca plugin catalogs](https://github.com/stablyai/orca/blob/v1.4.312/docs/site/content/docs/plugins/catalogs.mdx)
- [Per-workspace environment recipes](https://github.com/stablyai/orca/blob/v1.4.310/src/cli/skills/guides/orca-per-workspace-env.md)
- [Control Plane sandboxes](https://docs.controlplane.com/concepts/sandbox)
