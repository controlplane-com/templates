# Review QSCS 4.3.69 locally

From the templates repository root, run:

```sh
./qscs/tests/review/run.sh
```

Use Docker with Linux amd64 support. Allow a few minutes. The first build needs access to two pinned public images. The runner uses the QSCS binary and assets from the chart's image, with Node.js in the test image only.

The suite creates its own origins, nodes, readers, passwords, signing keys and authenticator codes. No cloud account, existing deployment, phone or manual sign-in is required. The container runs on loopback with no external network, published ports or host mounts. It prints `PASS` for each completed check and exits nonzero on failure. The container and its temporary volumes are discarded on exit.

To run only selected cases, append their names, for example `./qscs/tests/review/run.sh identity federation`.

| Case | What to expect |
|---|---|
| `identity` | Three nodes replicate signed sessions. After the issuer stops, the two remaining voters accept fresh password and authenticator sign-ins. Reusing the same code on the other node fails. |
| `federation` | An application verifier returns a subject without an email. The issuer limits signed bindings to the allowed path and reports no 2FA for this user. A federation block survives a full restart and can be lifted. |
| `delivery` | The proxy checks upstream consent for redirect and cookie mapping. A peer serves the matching anonymous language variant and stylesheet after the issuer and origin stop. Private responses, unknown variants and cookies are never replayed in this test. |
| `routing` | The primary's health check changes from the expected 204 to 200. The standby waits for isolation. The test closes the simulated primary before acknowledging isolation and verifying the alternate backend. |
| `private` | A local backend is reachable only while its origin has permission. Revocation is checked on the same volume with a fresh request. |
| `storage` | A dedicated 64 MiB memory filesystem reaches critical pressure and recovers. The node keeps its identity across restart. |

These checks exercise the daemon locally. The [template checks](../checks.yaml) and [1.1.0 baseline](../baselines/1.1.0.yaml) cover installation and the hosted upgrade from chart 1.0.1 on Control Plane. The offline template scenario provisions its own disposable reader. The local suite does not link an account, send telemetry, or create a GVC.
