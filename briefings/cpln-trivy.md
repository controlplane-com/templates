# cpln-trivy — Maintainer Briefing

_Reconciled against 1.3.0 `values.yaml` on 2026-12-10 (security bundle C, tickets 5630 + 5631)._

**What it is:** a first-party (not upstream) template that scans every image in the org's Control Plane registry with [Trivy](https://trivy.dev), renders an HTML report per image, stores it in the customer's own S3 bucket or Azure file share, and writes the report URL back onto the image as a `cpln/trivy-scan` tag — so vulnerability results show up where the image already lives, in the console. The three images (`cpln-trivy-daemon`, `cpln-trivy-trivy-api`, `cpln-trivy-web-server`) are ours; their source lives in the `cpln-trivy` repo, not here.

**Common use cases**
- Standing CVE visibility over an org's registry with no CI changes — it scans what is already pushed
- Compliance evidence: a dated HTML report per image, retained in the customer's own bucket
- Periodic re-scan so an image built months ago still reflects today's CVE feed (`rescanAfter`)

**Scope warning:** a run covers **every image in the org**, not only images this install created — it writes two tags (`cpln/trivy-scan`, `cpln/trivy-scan-time`) on each image it scans.

**Architecture on cpln**

| Resource | Purpose |
|---|---|
| Cron workload `daemon` | Runs on `schedule`; queries the registry for unscanned/stale images, drives the scans, tags the results |
| Sidecar `trivy-api` (on the daemon) | Wraps the Trivy CLI, returns HTML. The heavy container: 2 CPU / 4 GiB |
| Serverless workload `web-server` | Accepts report uploads on `POST /URL` (bearer-authenticated), writes them under `v2/` in S3 or the Azure share, serves them on `GET /URL/v2/{name}` only |
| Identity + 3 policies | Cloud-account binding for storage; `reveal` on exactly the two prerequisite secrets; `edit` on images (view + write tags; `manage` until 1.2.0); `pull`/`view` for the scanning service account |

**Key knobs (shipped defaults):** `storage.type: s3` (`s3` keyless via cloud account, or `azureFileshare`) · `postToken.secretName: my-cpln-trivy-post-token` (prerequisite **opaque** secret) · `trivyAuth.secretName: trivy-credentials` (prerequisite **opaque** secret holding the service-account key) · `serviceAccountName: trivy-service-account` · `schedule: "*/59 * * * *"` · `rescanAfter: 7d` (`""` = scan once) · `trivyApi.resources: 2 CPU / 4Gi` · `webServer.autoscaling: 1–3` · `webServer.firewall.inboundAllowCIDR: 0.0.0.0/0`

**Troubleshooting / considerations**
- **The two workloads talk over the PUBLIC internet, not the GVC.** The web-server ships `internal.inboundAllowType: none`, and the daemon posts to `https://web-server-${CPLN_GVC_ALIAS}.${REGION}.controlplane.us` (hard-coded in the daemon image's `run.sh`, not in the chart). This is the single most surprising fact about the template and it drives everything below.
- **Therefore `postToken` is a PREREQUISITE OPAQUE SECRET as of 1.2.0, not bundled plumbing.** It gates a publicly reachable write endpoint that stores attacker-supplied HTML in the customer's bucket and serves it from their report URLs. The bundled-credential exception is explicitly premised on the credential being unreachable from outside the GVC, which is exactly what this is not. Through 1.1.0 it shipped as `postToken: changeme` — a working, publicly documented token on an internet-facing endpoint.
- **Rotating the token needs BOTH workloads force-redeployed.** Updating a `cpln://` secret redeploys nothing (CLAUDE.md, 2026-08-25), and the two compare the same string; a rotation that reaches one leaves uploads failing 401 while every status surface reads healthy. Rotate by applying the whole secret (`cpln secret update` cannot change a value), then `cpln workload force-redeployment` on `daemon` and `web-server`. On the 1.1.0 → 1.2.0 upgrade a *new* token is fine: both workloads switch to the secret in the same upgrade and the daemon is the only uploader (README corrected 2026-10-26; the `validatePostToken` fail text says so from 1.3.0). Copy the old token with `jq -j`, not `jq -r`: the trailing newline `-r` adds breaks the daemon's Authorization header.
- **Report reads are unauthenticated.** Until 1.2.0 the report name was a plain SHA-256 of `ORG.registry.cpln.io/NAME:TAG` — computable by anyone who knows an image name, so the "unguessable" claim was false (ticket 5630). **1.3.0** names it hex HMAC-SHA256(key = HMAC-SHA256(POST_TOKEN, "cpln-trivy/report-name/v2"), msg = image) under `v2/` (derived key, so the name key is separate from the bearer credential; the web-server never logs a report name); the web-server serves only `/URL/v2/{64 hex}`, so old flat links 404 even while the objects remain. The daemon re-scans every image whose `cpln/trivy-scan` tag lacks `/URL/v2/` regardless of `rescanAfter` — the first run after the upgrade is a full registry re-scan. The README tells upgraders to delete the un-prefixed objects afterwards (`aws s3 rm --recursive --exclude 'v2/*'`; Azure `az storage file delete-batch --pattern '[0-9a-f]*'`). Rotating the post token changes every report URL at each image's next scan; the old `v2/` objects stay readable until deleted, so withdrawing leaked links = rotate + delete `v2/` + clear tags. Bumped as a minor (no values or prerequisite change) by maintainer decision. Narrowing `webServer.firewall.inboundAllowCIDR` to make reports private also cuts off the daemon, since the daemon reaches the web-server by the same public path. Fixing that properly means teaching the daemon image to use internal DNS; that is a change in the `cpln-trivy` repo, not here.
- **Workload names are hard-coded `daemon` and `web-server`** — not release-prefixed. Two installs in one GVC collide. Worth fixing, but it changes the report URL host, so existing tagged links would break.
- **The images policy grants `edit` on `target: all` images** (1.3.0; it was `manage`, which also allowed deleting any image in the org — ticket 5631). `edit` = view + change tags only, which is all the daemon does (`cpln image query`, `cpln image tag`). Target stays `all` because the daemon scans the whole registry by design. The policy keeps its `RELEASE-manage-images` name so the upgrade updates it in place.
- **GCP is not a storage option** — only AWS S3 (keyless) and Azure file share. Azure additionally needs the full storage-account resource ID in `storage.azureFileshare.scope`, which the chart `fail`s without.
- First run over a large registry is slow (observed ~15–20 s per image, ~30 min per 100 — maintainer-only figure, removed from the README 2026-10-01). `concurrencyPolicy: Forbid` means a long run just delays the next tick rather than stacking.
- **`cpln image query` stops at 50 records by default** — the README's bulk tag-clear uses `--max 0`; the old form (`--remove`, a flag that does not exist) was fixed to `--remove-tag` 2026-10-01.
- **Missing prerequisite secret wedges `web-server` silently** — `cpln logs` is empty; read `status.versions[].message` via `cpln workload get-deployments web-server`. Self-heals after several minutes or on a forced redeployment.
- **Secret/SA name defaults lack the `my-` prefix** (`trivy-credentials`, `trivy-service-account`) though they name user-created prerequisites — a placeholder-convention gap; changing them is a values-default change, so it needs a new version.
- `trivyApi` at 2 CPU / 4 GiB is the cost driver, and it only exists while the cron job runs.
- **Image releases:** the three images are built by the `cpln-trivy` repo's manual workflow; from 1.3.0 it moves `latest` only for a tag without `-`, so a pre-release (`1.3.0-rc.1`) built from a branch never becomes `latest`. All three images are bumped together even when one is unchanged (trivy-api in 1.3.0).
- **E2E (onboarded at 1.3.0):** CI has no cloud account, bucket or service account, so the baseline names non-existent ones and runs the daemon yearly; checks call the web-server on loopback (token refusal, `/URL/v2/`-only routing). The scan → HMAC link → served report path needs a real bucket and lives in the live test report.

## Known limits (found in the 1.3.0 live round, pre-existing)
- The platform request log of the web-server records `GET /URL/v2/<name>`, so log-view access on that workload reveals report names (README says so).
- One very large image can exceed trivy-api's 2Gi ephemeral storage and fail the whole daemon job.
- Reports over the web-server's 30 MB upload cap are refused (413); those images never get a `/URL/v2/` tag and are re-scanned on every run.
