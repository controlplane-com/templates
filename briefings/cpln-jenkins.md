# cpln-jenkins — Maintainer Briefing

## What it is
- Jenkins LTS controller with our own [Control Plane cloud plugin](https://github.com/controlplane-com/cpln-jenkins-plugin) baked in. Jenkins provisions each build agent as a Control Plane workload on demand and deletes it once idle.
- Ships `ghcr.io/controlplane-com/cpln-jenkins:2.0.1` (appVersion `2.0.1`), built and published by that repo's `publish-image.yml` on merge to main. **We own the image**, unlike most templates — a plugin fix means a new image tag, then an `image:` bump here.
- Configured entirely through Configuration as Code. No setup wizard: it boots to a login screen.

## Common use cases
- CI for teams already on Control Plane who want build capacity that costs nothing between builds.
- Bursty pipelines — one dedicated agent per queued job (`useUniqueAgents`, on by default).
- Replacing a always-on static agent pool with per-build workloads.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| workload `{release}-jenkins` (stateful, 1 replica) | The controller, HTTP 8080 |
| volumeset `{release}-jenkins-vs` (ext4, 10 GiB) | `/var/jenkins_home` — jobs, history, plugin state; daily snapshots kept 7 d from 1.1.0 (none were ever taken in 1.0.0) |
| secret `{release}-jenkins-cloud` (opaque, plain) | The JCasC cloud block, rendered by the chart, mounted at `/var/jenkins_conf/20-cloud.yaml` |
| identity + policy | `reveal` on exactly: the admin secret, the API key secret, the cloud secret |
| agent workloads | Created and deleted **by Jenkins**, not by this chart |

- Two REQUIRED prerequisite secrets: the admin password and a Control Plane API key. Both are `opaque`.
- Private by default (`publicAccess.enabled: false`); reach it with `cpln port-forward`, which works because Jenkins listens on container loopback.

## Key knobs (shipped 1.1.0 defaults)
`image` | `admin.username` (admin) / `admin.passwordSecretName` (`my-jenkins-admin-password`, **must exist before install**) | `cloud.enabled` (true) | `cloud.apiKeySecretName` (`my-jenkins-cpln-api-key`, **must exist before install**) | `cloud.gvc` (`""` = the GVC Jenkins runs in) | `cloud.labels` (`cpln`) | `cloud.useUniqueAgents` (true) | `cloud.allowJobsWithoutLabels` (true) | `cloud.executors` (1) | `cloud.cpu` (300) / `cloud.memory` (512) | `cloud.retentionMins` (5) | `resources.*` (500m-1000m / 1-2Gi) | `volumeset.capacity` (10) | `volumeset.snapshots.schedule` (`0 3 * * *`) / `.retentionDuration` (7d) | `publicAccess.enabled` (**false**) | `internalAccess.type` (`same-gvc`)

## What 1.1.0 changed

- Volume snapshots are scheduled, daily at 03:00 UTC by default (`volumeset.snapshots.schedule`, `""` = off; `retentionDuration` 7d). Earlier versions rendered `retentionDuration` with no schedule, so the platform never took one (work item 5219). A schedule more frequent than hourly fails at render (`cpln-jenkins.validateSnapshots`, mirrored in the wizard); the API would reject it only at apply.
- E2E tests onboarded (`admin-login`, `rejects-unknown-login`, `create-job`, `data-survives-upgrade`; upgrade from 1.0.0). The baseline gives the cloud a random API key: Jenkins boots with it, and no check provisions an agent.

## Troubleshooting / considerations
- **`securityOptions.filesystemGroupId: 1000` is load-bearing — do not remove it.** The image runs as `jenkins` (uid/gid 1000) but a freshly provisioned volumeset mounts root-owned. Without it, `JENKINS_HOME` is unwritable, the container exits 1 in a loop, and the only clue is a bare `Permission denied`. Same pattern as `n8n` and `sftpgo`.
- **The API key env var must NOT start with `CPLN_`.** The platform reserves that prefix and rejects the workload at apply with `Environment variable names starting with CPLN_ are reserved for system use`. It is called `CONTROLPLANE_API_KEY` for that reason, not for style. This is invisible to `helm template`.
- **`org` and `gvc` in the cloud config come from `${CPLN_ORG}` and the release, not from values.** Measured 2026-08-20: `CPLN_ORG` is a **bare name** (`jacob-cox`), unlike `CPLN_WORKLOAD`/`CPLN_LOCATION`, which are full resource links. That is why the user never supplies an org.
- **`jenkinsControllerUrl` must be the fully-qualified internal name.** Agents dial back over WebSocket; the short workload name is not reliably resolvable. Rendered as `{release}-jenkins.{gvc}.cpln.local:8080`.
- **The agent GVC must have exactly ONE location.** The plugin rejects multi-location GVCs. Not enforceable at render — documented only.
- **An API key with no policy bindings authenticates but provisions nothing.** It fails as `Failed to list workloads: 403` in the controller log; the Jenkins UI just shows an idle cloud. This is the most likely support question. The key needs workload `view`/`create`/`delete` in the agent GVC plus `view` on GVCs, identities and volumesets.
- **The admin password is applied on EVERY boot**, not just the first. Changing the secret and redeploying does change the login — unlike a first-boot bootstrap. Worth knowing before telling a user their password is fixed.
- **Renaming `admin.username` leaves the old admin behind (measured 2026-10-26, wizard-verifier round).** JCasC's `local.users` adds the new user and never removes the old one: after `ci-admin` → `ci-admin2` both logged in with full admin (200 on `/manage/`), and later password changes reach only the new account. The user must delete the old one under Manage Jenkins › Users; the README and the wizard (a warning note on upgrade) say so.
- **Console wizard (1.0.0):** blocks internal access None, Specific workloads with one agent per job (agent names get a random suffix), and Same GVC with a cross-GVC agent pool, because agents dial back to the controller's internal address.
- **Agent CPU/memory floors (50m / 128Mi) are enforced at render**, because below them the agent JVM fails to start or is OOM-killed. Upstream documents the floors; the chart makes them a hard failure.
- **Cross-GVC agents are untested.** With `cloud.gvc` set to another GVC, agents dial back to `{release}-jenkins.{gvc}.cpln.local:8080`, and the default `internalAccess.type: same-gvc` should refuse them; the README now says to widen it. Owed as a test row.
- **Credential rotation needs a forced redeployment** — updating a `cpln://`-referenced secret redeploys nothing (CLAUDE.md, 2026-08-25). README corrected 2026-10-01, together with the `values.yaml` comment on `cloud.apiKeySecretName`, which listed only the workload permissions.
- Drift gate clean: first no-op upgrade reported `Updated` on three resources, but the stored specs differed only in the release tag and platform-computed health fields; the second upgrade was fully `Unchanged`.

## 1.1.1 (2026-12-29, weekly health check #6103)

Image-only patch from 1.1.0: `cpln-jenkins:2.0.2`, published by the plugin repo's publish workflow from unchanged main (v2.0.1 = v2.0.2 source), rebuilt on `jenkins/jenkins:lts-jdk21` = Jenkins 2.580.3 (was 2.568.2) with plugins resolved fresh. Clears CVE-2026-111497 (Brotli, known exploited); trivy critical/high 15/293 → 1/113. User `jenkins`, port 8080, JCasC config unchanged. Upgrade: the image's entrypoint upgrades bundled plugins on `JENKINS_HOME`; README "Upgrading from 1.1.0". E2E: `jenkins-core-and-plugin` (`since: 1.1.1`), `upgradeFrom: 1.1.0`.
