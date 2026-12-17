# orca — Maintainer Briefing

> Reconciled with the shipped values and the test report (2026-12-17): walkthrough, mobile pairing, workspace sandboxes (create, agent, suspend, scale to zero, cold resume, destroy) and the cpln MCP sign-in all proven live.

**What it is:** Orca (stablyai/orca, **MIT**, a permissive open-source license; free, no paid tier gates the server) is a desktop "agent IDE" that runs many Claude Code and Codex coding agents in parallel, each in its own git worktree. This template runs Orca's official headless **Remote Orca Server** (`orca-ide serve`), optionally with one Control Plane **sandbox per Orca workspace**. Users bring their own agent subscriptions.

**Common use cases**
- Always-on agent runtime: agents keep working while the laptop sleeps.
- Steer agents from the phone (the mobile app pairs with the server; needs public access).
- One isolated sandbox per feature branch (gVisor, a user-space kernel isolating each workspace).
- Team bots on schedules (Slack/GitHub/Linear triggers need an Orca Cloud sign-in; schedules do not).

**Architecture on cpln**

| Resource | Purpose |
|---|---|
| `{rel}-orca` stateful workload ×1 | `node:24.24.0-bookworm`; inline start script installs the pinned server tarball (sha256-checked) + agent CLIs into the volume, then `orca-ide serve --supervise --no-pairing --force --bind 0.0.0.0 --port 6768` as uid 1000 via `setpriv` |
| `{rel}-orca-data` volumeset (ext4, 20 GiB, daily snapshots) | `/home/orca` = HOME: `~/.config/orca` (identity, paired devices), agent logins, repos/worktrees, `~/.orca-server/<version>`, `~/.npm-global` |
| `{rel}-orca-identity` | no grants (no secret, no policy) |
| `~/.config/orca/mcp-servers/.orca/bot-tools.json` (with `cplnMcp.enabled`) | written once on first start if absent: `cpln` → `https://mcp.cpln.io/mcp?toolsets=full`, http, a random 16-char `credential` id (without one Orca shows no Sign in button); never rewritten |
| `{rel}-orca-ws` worker sandbox + identity (optional, in the org's sandbox GVC) | langflow 3.1.0 shape; `maxSessions = maxWorkspaces`; inbound and egress always open |

- Single replica by design: Orca has no clustering (local SQLite, in-process PTYs and agents, one server identity). A restart stops every running agent and terminal; clients reconnect.
- No secrets: access is via pairing links (device token + pinned server key + E2EE); agent logins are made interactively on the server.
- Sessions are created by the **recipe on the user's desktop** under their own `cpln` login (`connect` + `view` on the worker); the chart grants nothing cross-GVC.

**Key knobs:** `image` · `orca.{version, sha256, agents}` · resources 500m/1Gi → 2000m/4Gi · `volumeset.capacity` · `backup.*` · `cplnMcp.enabled` (**on**) · `publicAccess.enabled` (**off**) · `internalAccess.type` (none) · `workspaceSandbox.{enabled (off), gvc, identity, maxWorkspaces (2), scaleToZeroDelay, worker (4 CPU / 8Gi)}`. Session settings live in the recipe's `cpln.env` (`ORCA_CPLN_PROFILE` = the cpln profile for the org, empty = default profile; `ORCA_CPLN_RUNTIME=runsc`, `IMAGE=node:24.24.0-bookworm-slim` + apt git, `MEMORY_MB=3072`, `TIMEOUT_HOURS=168`, `ORCA_VERSION` empty = the desktop's version).

**How boot works**
1. Root prelude: tool check (git, curl, tar, sha256sum, setpriv, npm, getent: a slim image dies with a clear message), amd64 + uid-1000 check, uid 1000's home pointed at `/home/orca`, chown (recursive only on first start, marker file), stale `orcad.lock` / `daemon-v*.pid` removed (a new container cannot have a live holder).
2. Tarball download → `sha256sum --check` → unpack to `.partial` → rename; a wrong checksum dies before touching the installed release. A changed `orca.sha256` re-verifies.
3. `/usr/local/bin/orca` (and `orca-ide`) wrapper: `setpriv` to uid 1000 with HOME `/home/orca`, so `cpln workload exec … -- orca pair …` acts on the running runtime.
4. Agents installed with npm only when missing (failure = warning, retried next start); they self-update afterwards.
5. With `cplnMcp.enabled`, lists the Control Plane MCP server if the MCP list file is absent (as uid 1000, 600/700).
6. Logs the ready-to-paste `orca pair` command, then `exec` serve.

**Troubleshooting / considerations**
- **Server shell = root; the server's user is `node`.** `cpln workload connect` then `su - node` (home = the volume) for `orca account add`, git config/credential store and SSH keys; anything done as root lands in `/root` and is lost on restart.
- Recipe lifecycle scripts act on the org/GVC/worker recorded in `userData` at create; "not found" counts as gone only there (a fallback to `cpln.env` never does). Workspace agent logins: `orca-ide account add --agent claude` in a workspace terminal (each workspace has its own). Per-workspace environments appear only with Orca's experimental **Cloud VM** setting and a project with a network git remote (re-add the project after adding one). The recipe appends the CLI paths to `~/.profile`/`~/.bashrc` in the session (login shells reset PATH) and strips its own env vars from serve.
- Uninstall keeps a final snapshot for `backup.retention` holding agent logins, the cpln MCP login and pairing keys.
- **cpln MCP:** the user signs in once in the desktop app under Settings → MCP servers with the **server** picked in the host picker (top right; "Local Mac" is the laptop's own list). The login is sealed on the volume. Changing `cplnMcp.enabled` later never edits an existing list. Workspace sandboxes run their own Orca and do not get it.
- **The pairing link is a password.** `orca pair devices` / `orca pair revoke <id>` (in `cpln workload connect`).
- Private default: `cpln port-forward {rel}-orca 6768:6768` + `orca pair --address ws://127.0.0.1:6768`; mobile needs `publicAccess.enabled: true` and its own link: `orca pair --mobile --rotate --address wss://<canonical host>` (QR code; it refuses a desktop link). With public access the desktop pairs at `wss://<canonical host>` with no port-forward.
- "Incompatible protocol version" = app too far from `orca.version`: bump version + checksum, or the app.
- `--force` on serve: without it a supervisor that gave up (6 failures in 15 min) refuses every later start, so the container could never recover.
- `--allow-public` is passed only with public access (Orca would otherwise refuse clients it classifies as public); desktop and mobile pairing over the canonical endpoint proven.
- Workspaces are **not durable**: a worker restart ends every session. Push work from workspaces.
- A resumed workspace keeps the worker awake; suspend (stops serve) and the worker scales to zero after `scaleToZeroDelay` (signal: `-sessions` → `workers[].state: suspended`; `desiredScale` stays 1 and is not the signal), and a cold resume took ~25 s. Sessions expire after `ORCA_CPLN_TIMEOUT_HOURS`.
- Session images: the full `node:…-bookworm` fails to pull into sessions (`symlink chain too deep`, platform bug, spike 2026-12-15); the recipe uses `-slim` + apt.
- Worker 8 Gi may exceed small-org quotas: `worker.memory: 4Gi, maxWorkspaces: 1`.
- The recipe needs bash, git, jq and a cpln CLI with `cpln cp --session` (3.11.0 lacks `cpln sandbox`; the recipe uses `cpln rest`). macOS/Linux only.
- E2E (`orca/tests/`): server-up, runtime-websocket, agents-installed, pair-and-rpc (orca-ide CLI as client), pairing-survives, cpln-mcp-listed. No sandbox variant: the runner has no sandbox-GVC placeholder and reads resources only from the CI GVC.
