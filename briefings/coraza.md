# Coraza WAF — maintainer briefing

**What it is.** A web application firewall — Coraza with the OWASP Core Rule Set — deployed as a reverse
proxy in front of a workload you already run. Traffic enters the WAF, is inspected, and is forwarded on.

**Common use cases.** Putting request inspection in front of an app that has none, satisfying a
"WAF required" control without changing the app, and adding custom blocking rules for a specific endpoint.

## Architecture

| Resource | Notes |
|---|---|
| workload | Coraza + CRS on Caddy, listening on `WAFPort`, proxying to `targetWorkload:targetPort` |
| secret `-startup` | the `postStart` hook that configures the image's reverse-proxy handler |
| secret `-custom-rules` | your own rules, layered on top of the Core Rule Set |
| identity + policy | `reveal` on those two secrets |

Does not create a GVC, and does not deploy the workload it protects. The container's `command`/`args` run
the image's own entrypoint behind a `tail` — see the hook-visibility trap below; do not "simplify" it away.

## Key knobs (shipped defaults, 1.2.1)

| Knob | Default | Notes |
|---|---|---|
| `image` | `coraza-crs@sha256:ed1e4a65…` | = tag `4.28-caddy-alpine-202608260808`, CRS 4.28.0, Caddy v2.11.3 |
| `targetWorkload` | `my-workload.my-gvc.cpln.local` | must be fully qualified |
| `targetPort` / `WAFPort` | `8080` / `80` | upstream port, and the port clients reach |
| `resources` | `500m` / `512Mi` | limits only, so bare `cpu`/`memory` naming is correct |
| `timeoutSeconds` | `30` | request timeout; was hardcoded at 5 before 1.2.0 |
| `multiZone` | `false` | spread replicas across zones |
| `auditLog.enabled` | `true` | `CORAZA_AUDIT_ENGINE` `RelevantOnly` (the image default) or `Off` (1.3.0) |
| `auditLog.parts` | `AHZ` | `CORAZA_AUDIT_LOG_PARTS`; render-validated `^A[B-K]*Z$` only while `auditLog.enabled` (1.3.0; 1.2.1 hardcoded `ABDEFHIJZ`) |

**Hardcoded, no values knob:** rule engine `On` (blocking; no detection-only mode, no paranoia-level
setting — image defaults), autoscaling 1-3 on CPU, external inbound `0.0.0.0/0` (always public), internal
`same-gvc`, egress `[]`, and every `CORAZA_*`/`ACCESSLOG` env var except the two `auditLog` ones. The custom-rules secret is chart-rendered
with no knob, so an upgrade writes the example rule back over user edits (README says so since 1.3.0; not
measured live).

`diskBodyInspection` was **removed** in 1.2.0. It did two things: set `SecRequestBodyNoFilesLimit`, which
this Coraza build does not enforce (at `NoFilesLimit=1000` a 5 KB benign body returns 200 while the same
body carrying SQLi returns 403), and `mkdir -p /tmp/coraza`, which is load-bearing on older images. The
startup hook now creates that directory unconditionally — see the disk-buffering trap below.

## The 1.2.0 incident, and why the hook changed

A customer's `coraza-waf` restart-looped with `PostStartHook failed`. On their side the cause was pinning
the **moving** tag `4.25-caddy-alpine-lts`; upstream repointed it and the deployment broke. But the
template is why a repointed digest could break anything: the `postStart` hook made three undeclared
assumptions about the image's internals. 1.2.0 turns each into a checked precondition with a named failure.

| Assumption (≤1.1.1) | Failure mode | 1.2.0 |
|---|---|---|
| admin API answers on `127.0.0.1:2019` — unbounded `until` loop | see the folded-scalar bug below | 30 s deadline, then exit 1 naming the likely cause |
| `reverse_proxy` sits at the **hardcoded** `…/handle/1` | only true for the current Caddyfile | reads `…/handle/N/handler`, patches the entry that *is* `reverse_proxy`, exits 1 if none |
| a failed patch logged `[WARN]` and **exited 0** | WAF serves unconfigured while reporting healthy | non-200 exits 1; the config is also read back and compared to the intended upstream |

**1.1.1's wait loop never ran, on any image.** Its `payload:` was a YAML **folded** (`>`) scalar, which
kept a newline inside the `until` condition (`until wget … ⏎ 2>/dev/null; do`). The newline terminates the
`wget`, so the condition's status comes from a bare redirection — always 0, loop body never entered. 1.1.1
therefore did not hang; it **failed open in 0 s**, reporting `ready: True` with an unconfigured proxy.
1.2.0 uses a literal (`|-`) block: anything reformatting this secret must keep literal block scalars.

**A positional patch deletes the WAF rather than misconfiguring it — confirmed live.** PATCHing `handle/0`
returns `200 OK` and leaves `0 -> reverse_proxy, 1 -> reverse_proxy`; every attack that had returned 403
then returned **200 with the upstream's real body**, rule evaluations dropped to zero, and every health
surface stayed green. Hence the handler-resolution loop.

## Troubleshooting traps

- **A `postStart` hook's output reaches NO log surface** — not `cpln logs`, `get-deployments`, or the
  event log the platform's own message points at, all three checked with positive controls. **And
  `/proc/1/fd/1` does not fix it here**: caddy marks its process non-dumpable, so the kernel makes
  `/proc/1/fd` root:root 0500 even though PID 1 runs as caddy(1000) (control: an alpine PID 1 at uid 1000
  *is* writable). So the hook writes `/tmp/coraza-hook.log` and the container command `tail -F`s it before
  `exec`ing the entrypoint. Those two ends must stay in step, and overriding `command`/`args` removes the
  only surface carrying the diagnosis.
- **Body inspection is CPU-bound, and `timeoutSeconds` is the wall it hits.** ~8.5 ms/KB at `cpu: 1000m`,
  scaling inversely with CPU and relatively worse below ~250m. The cliff is why the default is 500m
  rather than 250m: measured in Docker on the pinned digest, a 200 KB body took **13.2 s at 0.25 CPU
  and 1.53 s at 0.5** — an 8.6x gain for 2x the CPU, because quota throttling bites below roughly
  250m. (Docker figures on a faster core than the platform's; the platform rate is ~17.5 ms/KB at
  500m. Use the platform number for sizing, the Docker pair only as evidence for the cliff.)
  Rule of thumb:
  `largest body ≈ 120 KB × cpu-cores × timeoutSeconds`. The pre-1.2.0 defaults (`50m`, hardcoded 5 s)
  504'd every POST body over ~30 KB — measured 504 at 50 KB, 200 KB, 400 KB and 600 KB, all at ~5.2-5.3 s,
  with CPU alone fixing them. GET traffic is unaffected, so smoke tests never catch it. `timeoutSeconds`
  also caps how long the protected upstream may take, so a low value 504s slow application endpoints too.
- **Memory scales with body size.** A single inspected 3 MB body peaked at 123.8 MiB against a 128 MiB
  limit — 97%, with no concurrency at all. Hence the 512Mi default.
- **CRS rule 920450 blocks any request carrying `Expect: 100-continue`.** Size held constant, an identical
  2 KB body is 200 without the header and 403 with it; clients add it for large uploads. `SecRuleRemoveById
  920450` in the custom-rules secret fixes it (verified: the bundled custom rule and SQLi blocking both
  still fire afterwards). The rules.d file loads *after* CRS, which is what makes removal work.
- **Pin a datecode or a digest, never `-lts` or `caddy-alpine`.** Moving tags get repointed and change the
  image under a deployment nobody touched. This is the one knob that has caused a customer outage.
- **Only `*-caddy-alpine-*` variants work** — `-nginx-`/`-apache-` have no Caddy and no admin API. Upstream
  publishes a caddy-alpine build alongside them for each CRS release, so take the newest of those rather
  than the newest tag overall. On nginx the symptom is a misleading `invalid host in upstream`, because
  `BACKEND` carries a scheme that variant rejects.
- **Smaller ones:** it only protects traffic routed through it, so the protected workload must not stay
  publicly reachable; `targetWorkload` must be fully qualified; the image has no `jq` (hence the
  index-at-a-time handler resolution); Envoy normalizes paths before Caddy sees them, so an unencoded
  `/../../etc/passwd` arrives already collapsed (not a bypass, but the encoded form is what CRS inspects);
  and a custom rule whose ID collides with a CRS rule silently overrides it.

**Needs live re-verification.** The `tail` forwarder was proven in Docker on the pinned digest, not on a
GVC: that the platform accepts the `command`/`args` override with the hook still gated by `postStart`, and
that `[INFO]`/`[FATAL]` then appear in `cpln logs`. The 30 s deadline is already settled — a probe hook ran
602 s unkilled.
- **Two failure signatures, and only one writes `[FATAL]`.** A non-Caddy image exits **127 in under a second** — the chart's `args` hand `caddy run ...` to the image entrypoint's `exec "$@"`, and an nginx or apache build has no caddy binary — so the container dies long before the hook's 30 s deadline and takes the log-forwarding tail with it. The operator sees `Launching caddy run ...` as the last line plus `exitCode: 127`, never a `[FATAL]`. Both signatures are in the README; do not "fix" the missing FATAL, it is structural.
- **`timeoutSeconds` is enforced at the PUBLIC edge only.** Measured: `/delay/40` through a WAF set to 30 returned 200 at 40 s internally but 504 at 30.12 s publicly. A body-size or latency test run from inside the GVC will find no 504 at any size and is a false negative.
- **Max inspected body at the shipped defaults is ~1.8 MB** (measured on the public path: 1700 KB → 200 at 29.77 s, 1900 KB → 504 at 30.04 s). Pre-1.2.0 defaults 504'd at **50 KB in 5.04 s**.
- **Unresolved:** back-to-back large POSTs returned fast 503s at one replica; re-issued singly the same 1 MB body returned 200 in 15.4 s, with no OOM and no restarts. Not root-caused.
- **Do not claim a CRS release has no Caddy build without paginating the tag list.** The registry returns 100 tags per page; a single unpaginated query showed caddy builds only up to 4.25 and that false claim reached the shipped README, the docs page and a customer. `?n=1000` returns 146 tags, 46 of them caddy, including four 4.28 variants. 1.2.1 pins `4.28-caddy-alpine-202608260808`.
- **Large-body disk buffering is real, and the `mkdir` is the load-bearing part.** Coraza spills a body over its in-memory limit to `/tmp/coraza/body<random>`. The 1.1.x `diskBodyInspection` knob did two things: `mkdir -p /tmp/coraza` (which WORKED and is what fixed a customer's large-body 500s) and setting `SecRequestBodyNoFilesLimit` (genuinely inert — swept 1 KB to 1 MB on both settings with a control shape that discriminates, identical at every size). The knob was briefly removed on the strength of the inert half alone, which threw out the working half. **Measured 2026-08-27 on the 4.7.0 image:** `/tmp/coraza` absent, a 600 KB POST returned 500; creating the directory took the identical request to 405. The 4.28 image creates it itself, so the mkdir is a no-op there — it is unconditional because `image` is user-settable and older builds still need it.
- **Lesson:** the knob's name described neither of its effects. When a knob does two things, test both before removing it — and test on the image the user actually reported against, not only the new pin.

## 1.3.0 — audit log no longer records credentials (work item 5631)
- **The leak:** 1.2.1 set `CORAZA_AUDIT_LOG_PARTS: ABDEFHIJZ` with the audit log on stdout, so every audited transaction (status 5xx or 4xx not ending in 4, i.e. every block) wrote request headers (B: `Cookie`, `Authorization`), bodies and response headers/bodies to `cpln logs`, readable by anyone with log access. Measured locally on the pinned digest: a blocked request's marker Authorization and Cookie headers appear in the 1.2.1 audit entry, in none of the 1.3.0 ones.
- **The fix:** default `parts: AHZ` (A = transaction, method, URI with query string; H = matched-rule messages, which quote the value that matched; Z = end) and two knobs, `auditLog.enabled` (→ `CORAZA_AUDIT_ENGINE` `RelevantOnly`/`Off`; the image templates `SecAuditEngine ${CORAZA_AUDIT_ENGINE}` into `/opt/coraza/config/coraza.conf`) and `auditLog.parts`. Residual exposure by design: query strings and matched fragments.
- **Validation (`coraza.validate`, wizard-mirrored):** Coraza refuses parts not starting with `A` or with letters outside A-K/Z, and Caddy then exits at start (`invalid audit log parts "AXZ"`, `audit log parts is required to start with A`; `AH` without Z is accepted by Coraza, the chart still requires Z). The wizard also warns on any of B C E F I J K.
- **Caddy's access log** (`ACCESSLOG=/dev/stdout`) already hides `Authorization` and `Cookie` (checked with the same markers).
- **Upgrade:** no values change; README tells upgraders to rotate credentials that passed through the WAF (old entries remain in log retention).
- **E2E onboarded in 1.3.0:** baselines 1.2.1 and 1.3.0 (target = a non-existent `{release}-e2e-target` address: blocked requests never reach it, a clean one gets the proxy's 502). `waf-blocks` (all versions: XSS 403, example custom rule 403, clean not 403) and `audit-log-omits-credentials` (since 1.3.0): a second Caddy in the WAF container runs the deployed generated Coraza config with only `SecAuditLog` pointed at a file, because a check cannot read the container's stdout; asserts request URI + CRS 941xxx rule in the audit entry and zero markers. Both simulated locally against 1.3.0 (pass) and 1.2.1 (audit check fails, LEAKED 2).
