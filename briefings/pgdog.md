# PgDog — Maintainer Briefing

## What it is
- A **PostgreSQL connection pooler, load balancer and read/write splitter** (`ghcr.io/pgdogdev/pgdog`, Rust). It speaks the full Postgres wire protocol on **port 6432**, so applications change only their connection string.
- **It deploys no Postgres.** It points at an existing `postgres` / `postgres-highly-available` deployment or any external endpoint. Stateless: no volumeset, `type: standard`.
- Parses queries to route writes to `primary` backends and `SELECT`s to `replica` backends; several `[[databases]]` entries sharing a `name` form one cluster.

## Common use cases
- Cutting backend connection count for an app that opens far more connections than Postgres can serve.
- Read/write splitting across a primary and its replicas without app changes.
- One stable endpoint in front of a failover-capable Postgres.

## Architecture on cpln
| Resource | Purpose |
|---|---|
| workload `{release}-pgdog` (**standard**, 1 replica) | The proxy. Container command is `/bin/bash /scripts/start.sh`, not the image CMD |
| secret `{release}-pgdog-config` (opaque, plain) | The **static half** of `pgdog.toml`: `[general]` + every `[[databases]]` block. Mounted read-only at `/etc/pgdog/pgdog.base.toml` |
| secret `{release}-pgdog-startup` (opaque, plain) | Assembles `/tmp/pgdog/{pgdog,users}.toml` at boot, then `exec`s pgdog with `--config`/`--users` |
| identity + policy | `reveal` on the two chart secrets, the admin-password secret, **one target per pooled user's credentials secret** (deduped, sorted) and, when public, the tls secret |
| *(user-created)* dictionary secret per pooled user | `username` + `password` |
| *(user-created)* opaque secret | The admin-database password |
| *(user-created, public only)* tls secret | Mounted whole at `/tls` (`/tls/cert`, `/tls/key`); `[general]` gets `tls_certificate`, `tls_private_key`, `tls_client_required = true` |

## Key knobs (shipped 2.0.0 defaults)
`image` (`ghcr.io/pgdogdev/pgdog:v0.1.45`) | `resources.minCpu`/`.minMemory`/`.maxCpu`/`.maxMemory` (100m / 128Mi / 500m / 256Mi) | `replicas` (1) | `pooling.mode` (`transaction`) | `pooling.defaultPoolSize` (10) | `databases[]` (`my-pgdog-database` @ `my-postgres-workload:5432`, `primary`) | `users[].credentialsSecretName` (`my-pgdog-user-credentials`, **must exist before install**) | `users[].database` | `admin.passwordSecretName` (`my-pgdog-admin-password`, **must exist before install**) | `auth.type` (`scram`) | `publicAccess.enabled` (false) | `publicAccess.tlsSecretName` (`""`; **required when public**, render-time `fail` + wizard rule) | `internalAccess.type` (`same-gvc`)

## Troubleshooting / considerations
- **2.0.0 (ticket 5622): public access is TLS-only.** 1.x opened a direct TCP LB on 6432 to `0.0.0.0/0` with no TLS (SCRAM hid the password, not queries or rows). PgDog terminates TLS itself; platform TLS cannot, since Postgres TLS starts with a plaintext `SSLRequest`. `tls_client_required` is global, so with public on **every** client, in-GVC ones included, needs `sslmode=require`+ (`disable` gets `only TLS connections are allowed`; libpq's default `prefer` upgrades silently). Private installs render exactly as 1.1.0 (no TLS offered; `sslmode=require` gets `server does not support SSL`).
- **Cert source is the user's.** A `*.cpln.app` hostname cannot get a user cert, so a self-signed cert gives `require` only; `verify-full` needs the user's own CA and hostname. Not offered: a self-signed cert generated at boot (it would encrypt but prove nothing).
- **Upgrade 1.1.0 → 2.0.0:** private releases change nothing; public releases are refused at render until `tlsSecretName` is set. `cpln helm upgrade` has no `--reuse-values`, so an upgrade without the values file falls back to defaults (private, example secrets).
- **PgDog → backend stays plaintext** (in-GVC hop); out of scope for 5622.
- **Security history — 1.0.0 is dangerous.** It shipped `users[].password: mypassword` **and** `admin.password: changeme` as values defaults, published in this repo. Tier 2 of the 2026-08-14 catalog secrets audit. PgDog is the thing applications put in their connection strings, so the standalone-datastore ruling applies squarely and the bundled-plumbing exception does not.
- **THE LIST PROBLEM, and the shape chosen for it.** `users` is variable-length, so no fixed-key dictionary fits. 1.1.0 gives **each entry its own `credentialsSecretName`** naming a dictionary secret with `username` + `password`; the routing target (`database`) stays a value. Adding a pooled user = one more secret + one more entry, and the policy target list grows with it. The rejected alternative — one secret with keys like `myuser_password` — makes the key names depend on values, so renaming a user silently orphans a key and the policy/README cannot be stated concretely. **If another list-shaped credential comes up in the catalog, copy this.**
- **The username lives IN the secret, not in values.** That follows the catalog's take-username-with-password rule, and it buys something specific here: PgDog authenticates clients with that pair *and* opens backend connections with it, so it must be a real Postgres role — meaning you can point `credentialsSecretName` straight at the same secret the backing `postgres` template already uses.
- **PgDog has NO environment-variable interpolation** and reads credentials only from `pgdog.toml` / `users.toml` on disk. That is why 1.1.0 assembles those files in a startup script instead of rendering them into a secret. Confirmed against the docs and the upstream Dockerfile; do not "simplify" it back to a rendered `users.toml`.
- **The startup script and the e2e checks assume bash and psql.** Confirmed in `v0.1.45` (Ubuntu 26.04, psql 18.4, runs as root). A future distroless rebase upstream would break both, so re-check the base on any version bump.
- **`[admin]` is appended AFTER `[[databases]]`** in the assembled `pgdog.toml`. Valid TOML (tables may appear in any order), and verified by parsing the generated file. It looks wrong at a glance; it is not.
- **TOML escaping is real, and `exit` inside `$(...)` is not.** Passwords may contain `"` or `\`, so every value goes through a `toml_str` escaper; a first draft validated inside that function, where `exit 1` only left the command substitution and execution continued with an empty value. Validation lives in `require()`, called before `toml_str`. Round-tripped through `tomllib` with `"` and `\` in both admin and user passwords.
- **A trailing newline is a hard failure, on purpose.** `echo "$pw" | cpln secret create-opaque` produces `"pass\n"`, which cannot be a single-line TOML value and would otherwise become a proxy that silently rejects every admin login. The script fails at boot naming the secret and telling the user to use `printf`. The README's command uses `printf '%s'`.
- **`cpu:minCpu` is 5:1 (500m:100m), inherited from 1.0.0.** Fine because the workload is `standard` — the 4:1 cap is stateful-only. **Never flip this workload to `stateful`**; the same numbers become a hard install failure.
- **Credential rotation needs a redeployment.** The config files are assembled once at container start, so editing a secret's contents changes nothing until `cpln workload force-redeployment`.
- **A missing prerequisite secret wedges silently** — zero lines from `cpln logs`; the only diagnostic is `status.versions[].message` from `cpln workload get-deployments` (plain `get` has no `versions` key). Documented in the README.
- **Undocumented `databases[]` keys.** The config template also reads `databaseName`, `shard` and `poolSize` per entry (→ `database_name`, `shard`, `pool_size`). None is in values.yaml or the README and none has been tested; they need a ruling (document + test, or remove).
- **`pooling.mode` accepts `statement`** (validator and upstream both allow it); the values comment now lists it. Only `transaction` is the tested default.
- **`publicAccess.address`** is no longer in values; the template block remains and the wizard refuses a release that still sets it (the API rejects `loadBalancer.domains`).
- **No `aws::ReadOnlyAccess` here** — the identity has no cloud bindings at all, so the catalog-wide sweep had nothing to remove.

## Status
- **Deployed at 1.1.0 in a 2026-08-19 test round.** Two of its findings are recorded catalog-wide in CLAUDE.md: the bare short name `RELEASE_NAME-pgdog` is NXDOMAIN for this standard workload (README now documents only the FQDN), and a `publicAccess` firewall change took 255 s to propagate. Build-time verification also covered the bare and two-user renders, every `fail` guard, the startup script against special characters and both failure paths, and both generated TOML files.
- **2.0.0** built 2026-12-07 for ticket 5622 from a live TLS spike on 1.1.0 (`.pipeline-archive/sec-5622/spike-pgdog-tls.md`). `tests/` onboarded: private baseline with no backend (the runner installs nothing beside the chart), checks on SCRAM for the admin database and pooled users, and plaintext-only on the private default; upgrade from 1.1.0. The public+TLS path has no CI variant: the runner cannot create a `tls` secret.
- Not verified: `replicas > 1`, the `statement` pooler mode and the undocumented per-database keys above.
