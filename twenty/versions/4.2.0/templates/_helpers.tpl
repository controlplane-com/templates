{{/* Resource Naming */}}

{{- define "twenty.name" -}}
{{- printf "%s-twenty" .Release.Name }}
{{- end }}

{{- define "twenty.worker.name" -}}
{{- printf "%s-twenty-worker" .Release.Name }}
{{- end }}

{{- define "twenty.redis.name" -}}
{{- printf "%s-twenty-redis" .Release.Name }}
{{- end }}

{{- define "twenty.storage.volumeset.name" -}}
{{- printf "%s-twenty-storage" .Release.Name }}
{{- end }}

{{- define "twenty.redis.volumeset.name" -}}
{{- printf "%s-twenty-redis-vs" .Release.Name }}
{{- end }}

{{- define "twenty.secret.workerStart.name" -}}
{{- printf "%s-twenty-worker-start" .Release.Name }}
{{- end }}

{{- define "twenty.secret.serverStart.name" -}}
{{- printf "%s-twenty-server-start" .Release.Name }}
{{- end }}

{{/*
Postgres readiness gate. The twenty image is Alpine (no bash → no /dev/tcp) but
always ships node, and a bare TCP connect is a no-op on this platform (the mesh
sidecar completes the handshake even when nothing listens). So send a Postgres
SSLRequest and require the one-byte 'S'/'N' reply only a live backend gives,
before the image entrypoint runs `database:migrate:prod`. Without this the
migration races a not-yet-ready Postgres and the container exits non-zero (the
observed first-boot "exit 2"), restart-looping until PG happens to be up. Capped
well inside the readiness deadline so the diagnostic prints instead of a probe kill.
*/}}
{{- define "twenty.dbGate" -}}
PGHOST="{{ include "twenty.postgres.host" . }}"
echo "twenty: waiting for Postgres at ${PGHOST}:5432"
i=0
until node -e '
  const net=require("net");
  const s=net.connect(5432, process.argv[1]);
  s.setTimeout(5000);
  s.on("connect", () => s.write(Buffer.from([0,0,0,8,4,210,22,47])));
  s.on("data", d => { const c=String.fromCharCode(d[0]); process.exit((c==="S"||c==="N")?0:1); });
  s.on("timeout", () => process.exit(1));
  s.on("error",   () => process.exit(1));
  s.on("end",     () => process.exit(1));
' "$PGHOST" 2>/dev/null; do
  i=$((i+1))
  [ "$i" -ge 50 ] && { echo "twenty: Postgres not ready after 250s; exiting for restart" >&2; exit 1; }
  echo "twenty: waiting for Postgres... (attempt ${i})"
  sleep 5
done
echo "twenty: Postgres is ready"
{{- end }}

{{/*
Boot: run the image entrypoint's setup/migrate/upgrade, then retry a failed upgrade, then exec CMD.
Twenty v2.74's first boot after v2.26 can leave a workspace FAILED (step 2.72.0
SwitchRemainingWorkspacesToChatAccessRules, ROLE_LABEL_ALREADY_EXISTS) while the server reports
healthy; a second `upgrade` pass between metadata-cache flushes completes it. On the container
that owns migrations (DISABLE_DB_MIGRATIONS != "true") the entrypoint runs once with `true` as its
command, upgrade:status is read, and up to two more passes run while the instance is behind or a
workspace failed. The final exec skips migrations and cron registration (already done).
Usage: {{ include "twenty.boot" (list . "node dist/main") }}
*/}}
{{- define "twenty.boot" -}}
{{- $cmd := index . 1 -}}
if [ "${DISABLE_DB_MIGRATIONS:-false}" != "true" ]; then
  /app/entrypoint.sh true
  upgrade_incomplete() {
    yarn command:prod upgrade:status 2>&1 | sed 's/\x1b\[[0-9;]*m//g' \
      | grep -Eq '^ *Instance: *Behind|[^0-9][1-9][0-9]* failed'
  }
  n=0
  while [ "$n" -lt 2 ] && upgrade_incomplete; do
    n=$((n+1))
    echo "twenty: upgrade incomplete; retry ${n} of 2"
    yarn command:prod cache:flush --namespace engine:workspace,engine:core-entity || true
    yarn command:prod upgrade --disable-database-pause || true
    yarn command:prod cache:flush --namespace engine:workspace,engine:core-entity || true
  done
  if [ "$n" -gt 0 ] && upgrade_incomplete; then
    echo "twenty: WARNING: upgrade still incomplete after ${n} retries; see README, Upgrading from 4.1.0" >&2
  fi
  export DISABLE_DB_MIGRATIONS=true DISABLE_CRON_JOBS_REGISTRATION=true
fi
exec /app/entrypoint.sh {{ $cmd }}
{{- end }}

{{- define "twenty.identity.name" -}}
{{- printf "%s-twenty-identity" .Release.Name }}
{{- end }}

{{- define "twenty.policy.name" -}}
{{- printf "%s-twenty-policy" .Release.Name }}
{{- end }}


{{/* Dependency Helpers (names are deterministic on .Release.Name — mirror the subchart helpers) */}}

{{/*
Database hostname: the single postgres workload (default) or the HAProxy
leader-only endpoint (HA mode), both on port 5432. Names must match the
dependency charts' own helpers (postgres.name / pg-ha.proxy.name); those
helpers are deterministic on .Release.Name, so the parent duplicates the
derived name (glitchtip/unleash pattern).
*/}}
{{- define "twenty.postgres.host" -}}
{{- if .Values.postgresHA.enabled -}}
{{- printf "%s-postgres-ha-proxy.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- else -}}
{{- printf "%s-postgres.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- end }}
{{- end }}

{{/*
Credentials secret of the ACTIVE database — a PREREQUISITE the user creates
(keys: username, password, database). Both database subcharts require it by
name, so Twenty requires the same secret rather than building one from
plaintext values; the subchart and Twenty both read it. 1.3.0 and earlier
created it from postgres.credentials.*.
HA path: named by postgresHA.config.credentialsSecretName.
Single-instance path: named by postgres.config.credentialsSecretName.
A subchart value cannot be templated by its parent, so each name is a plain
value that both sides read.
*/}}
{{- define "twenty.postgres.secret.name" -}}
{{- if .Values.postgresHA.enabled -}}
{{- .Values.postgresHA.config.credentialsSecretName }}
{{- else -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}
{{- end }}

{{/*
Bundled Redis hostname, on port 6379.
*/}}
{{- define "twenty.redis.host" -}}
{{- printf "%s.%s.cpln.local" (include "twenty.redis.name" .) .Values.global.cpln.gvc }}
{{- end }}

{{/*
Whether S3 storage authenticates keyless via the AWS cloud account on the
identity (storage.type=s3 with no static-key secret supplied).
*/}}
{{- define "twenty.s3.keyless" -}}
{{- if and (eq .Values.storage.type "s3") (not .Values.storage.s3.auth.secretName) -}}
true
{{- end -}}
{{- end }}

{{/*
Whether SERVER_URL must be derived from the platform canonical endpoint at
runtime (no explicit twenty.serverUrl, public access on). The canonical hostname
is {workload}-{gvcAlias}.{orgAlias}.cpln.app, and the ORG alias is not injected
as its own variable — it exists only inside CPLN_GLOBAL_ENDPOINT — so the URL
cannot be assembled at render time.
*/}}
{{- define "twenty.serverUrl.derived" -}}
{{- if and (not .Values.twenty.serverUrl) .Values.publicAccess.enabled -}}
true
{{- end -}}
{{- end }}

{{/*
Migration / cron-registration owner. Twenty's `database:migrate:prod` takes no
advisory lock, so exactly ONE container may run boot migrations:
  twenty.replicas == 1  → the server owns them (upstream's compose shape)
  twenty.replicas  > 1  → the single-replica worker owns them; every server skips
Emits "server" or "worker".
*/}}
{{- define "twenty.migrationOwner" -}}
{{- if gt (int .Values.twenty.replicas) 1 -}}
worker
{{- else -}}
server
{{- end -}}
{{- end }}


{{/* Shared Environment */}}

{{/*
Environment common to the server and worker workloads. Twenty is configured
purely by environment variables (no config file); everything not listed here is
DB-backed and editable in Settings → Admin Panel → Configuration Variables.
*/}}
{{- define "twenty.env.common" -}}
# ── At-rest encryption / token signing (user prerequisite opaque secret) ──
# APP_SECRET and ENCRYPTION_KEY are set to the same value: ENCRYPTION_KEY falls
# back to APP_SECRET when unset, so equal values are correct either way.
- name: APP_SECRET
  value: cpln://secret/{{ .Values.secrets.name }}.payload
- name: ENCRYPTION_KEY
  value: cpln://secret/{{ .Values.secrets.name }}.payload
{{- if .Values.secrets.fallbackName }}
# Previous key, during a rotation — keeps rows encrypted with the old key readable.
- name: FALLBACK_ENCRYPTION_KEY
  value: cpln://secret/{{ .Values.secrets.fallbackName }}.payload
{{- end }}
# ── Public base URL (front-end origin, auth callbacks, links jobs build) ──
# Only the two tier-independent cases are set here. The derived-public case is
# set per tier: CPLN_GLOBAL_ENDPOINT is per-workload, and the worker's own
# endpoint is not publicly reachable — see twenty.serverUrl.derived.
{{- /*
Private with no serverUrl (the default since 3.0.0): the only browser path is
`cpln port-forward ... 3000:3000`, so advertise http://localhost:3000. Twenty
injects SERVER_URL into the served index.html as the front end's API origin,
so it must be the address the browser uses (2.x advertised the in-GVC
cpln.local name here, which no browser can resolve).
*/}}
{{- if .Values.twenty.serverUrl }}
- name: SERVER_URL
  value: {{ .Values.twenty.serverUrl | quote }}
{{- else if not .Values.publicAccess.enabled }}
- name: SERVER_URL
  value: http://localhost:3000
{{- end }}
{{- if .Values.postgresHA.enabled }}
# ── Database (postgres-highly-available subchart, HAProxy leader endpoint) ──
{{- else }}
# ── Database (postgres subchart, single instance) ──
{{- end }}
# All three parts come from the user's prerequisite credentials secret (the same
# one the active database subchart initializes from) and are assembled into the
# URL at container start by $(VAR) expansion, so they must be listed above it.
- name: PG_USER
  value: cpln://secret/{{ include "twenty.postgres.secret.name" . }}.username
- name: PG_PASSWORD
  value: cpln://secret/{{ include "twenty.postgres.secret.name" . }}.password
- name: PG_DATABASE
  value: cpln://secret/{{ include "twenty.postgres.secret.name" . }}.database
- name: PG_DATABASE_URL
  value: postgres://$(PG_USER):$(PG_PASSWORD)@{{ include "twenty.postgres.host" . }}:5432/$(PG_DATABASE)
- name: PG_POOL_MAX_CONNECTIONS
  value: {{ .Values.twenty.dbPoolMaxConnections | quote }}
# ── Redis (bundled single node) — BullMQ queues + cache. The password comes
# from the user's prerequisite Redis secret and is spliced into REDIS_URL at
# container start (unencoded: URL-safe values only). ──
- name: REDIS_PASSWORD
  value: cpln://secret/{{ .Values.redis.credentialsSecretName }}.password
- name: REDIS_URL
  value: redis://:$(REDIS_PASSWORD)@{{ include "twenty.redis.host" . }}:6379
# ── Attachment storage ──
{{- if eq .Values.storage.type "s3" }}
- name: STORAGE_TYPE
  value: "S_3"
- name: STORAGE_S3_NAME
  value: {{ .Values.storage.s3.bucket | quote }}
- name: STORAGE_S3_REGION
  value: {{ .Values.storage.s3.region | quote }}
{{- if .Values.storage.s3.endpoint }}
- name: STORAGE_S3_ENDPOINT
  value: {{ .Values.storage.s3.endpoint | quote }}
{{- end }}
{{- if .Values.storage.s3.auth.secretName }}
# Static S3 keys (S3-compatible servers only); empty = keyless AWS SDK chain
# resolved from the identity's cloud account.
- name: STORAGE_S3_ACCESS_KEY_ID
  value: cpln://secret/{{ .Values.storage.s3.auth.secretName }}.STORAGE_S3_ACCESS_KEY_ID
- name: STORAGE_S3_SECRET_ACCESS_KEY
  value: cpln://secret/{{ .Values.storage.s3.auth.secretName }}.STORAGE_S3_SECRET_ACCESS_KEY
{{- end }}
{{- else }}
- name: STORAGE_TYPE
  value: "LOCAL"
{{- end }}
{{- end }}


{{/* Labeling */}}

{{- define "twenty.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Validation */}}

{{- define "twenty.validate" -}}
{{- include "twenty.validatePostgresHAImage" . -}}
{{- include "twenty.validateDatabaseSecret" . -}}
{{- include "twenty.validateRedisSecret" . -}}
{{- if not .Values.secrets.name -}}
{{- fail "twenty: secrets.name is required — the name of the prerequisite opaque secret (encoding: plain) whose payload is the app key used as APP_SECRET and ENCRYPTION_KEY (must exist BEFORE install; changing it without secrets.fallbackName makes stored OAuth/TOTP secrets undecryptable and logs everyone out)" -}}
{{- end -}}
{{- if lt (int .Values.twenty.replicas) 1 -}}
{{- fail (printf "twenty: twenty.replicas must be at least 1, got '%v'" .Values.twenty.replicas) -}}
{{- end -}}
{{- if lt (int .Values.twenty.dbPoolMaxConnections) 1 -}}
{{- fail (printf "twenty: twenty.dbPoolMaxConnections must be at least 1, got '%v'" .Values.twenty.dbPoolMaxConnections) -}}
{{- end -}}
{{- if not (has .Values.storage.type (list "local" "s3")) -}}
{{- fail (printf "twenty: storage.type must be 'local' or 's3', got '%s'" .Values.storage.type) -}}
{{- end -}}
{{- if and (gt (int .Values.twenty.replicas) 1) (ne .Values.storage.type "s3") -}}
{{- fail "twenty: twenty.replicas > 1 requires storage.type: s3 — local attachments live on a per-replica volumeset and would 404 across replicas" -}}
{{- end -}}
{{- if eq .Values.storage.type "s3" -}}
{{- if not .Values.storage.s3.bucket -}}
{{- fail "twenty: storage.s3.bucket is required when storage.type is s3" -}}
{{- end -}}
{{- if and .Values.storage.s3.auth.secretName (not .Values.storage.s3.endpoint) -}}
{{- fail "twenty: static keys (storage.s3.auth.secretName) are only for S3-compatible servers (storage.s3.endpoint set). For AWS S3 leave auth.secretName empty and use the keyless cloud-account path (cloudAccountName + policyName)" -}}
{{- end -}}
{{- if and (not .Values.storage.s3.auth.secretName) (or (not .Values.storage.s3.cloudAccountName) (not .Values.storage.s3.policyName)) -}}
{{- fail "twenty: s3 storage needs credentials — AWS S3: set storage.s3.cloudAccountName + storage.s3.policyName (keyless); S3-compatible server: set storage.s3.endpoint + storage.s3.auth.secretName (static-key dictionary secret)" -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "twenty: internalAccess.type must be 'none', 'same-gvc', 'same-org', or 'workload-list', got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- if and .Values.postgres.enabled .Values.postgresHA.enabled -}}
{{- fail "twenty: enable exactly one database — set either postgres.enabled (single instance, default) or postgresHA.enabled (highly available), not both" -}}
{{- end -}}
{{- if and (not .Values.postgres.enabled) (not .Values.postgresHA.enabled) -}}
{{- fail "twenty: enable exactly one database — postgres.enabled (single instance, default) or postgresHA.enabled (highly available)" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled (not (dig "proxy" "enabled" true .Values.postgresHA)) -}}
{{- fail "twenty: postgresHA.proxy.enabled must remain true — the HAProxy leader endpoint is Twenty's stable write endpoint" -}}
{{- end -}}
{{- end }}


{{/*
The bundled database's credentials became a user-created prerequisite secret in
1.4.0: both database subcharts require a pre-existing secret, so Twenty requires
the same one instead of rendering it from plaintext values. The removed key is
named explicitly so a 1.3.x values file fails at render with its replacement and
the upgrade procedure. No compatibility shims — the version bump IS the migration
path. The 1.3.x render-time check that the password is URL-safe went with the
value: the password now lives only in the secret, so that constraint is README prose.
*/}}
{{- define "twenty.validateDatabaseSecret" -}}
{{- if hasKey .Values.postgres "credentials" -}}
{{- fail "twenty: postgres.credentials was REMOVED in 1.4.0. The database credentials are now a prerequisite `dictionary` secret you create (keys: username, password, database), named by postgres.config.credentialsSecretName (single-instance mode) or postgresHA.config.credentialsSecretName (HA mode). Upgrading from 1.3.x: create it under a NEW name holding your EXISTING values, set the credentialsSecretName of the mode you use to that name, and remove postgres.credentials — see \"Upgrading from 1.3.x\" in the README." -}}
{{- end -}}
{{- if not (include "twenty.postgres.secret.name" .) -}}
{{- fail "twenty: the database credentials secret name is required — set postgres.config.credentialsSecretName (single-instance mode) or postgresHA.config.credentialsSecretName (HA mode) to your pre-created `dictionary` secret holding username, password and database. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}


{{/*
The Redis password became a user-created prerequisite secret in 1.4.0 (1.3.x
rendered it from redis.auth.password into the chart-created
{release}-twenty-creds secret, which this version no longer creates). Redis
reads it at every start (requirepass; nothing is kept on disk) and the server
and worker splice it into REDIS_URL by $(VAR) expansion at container start, so
the README states the URL-safe constraint the render can no longer check.
*/}}
{{- define "twenty.validateRedisSecret" -}}
{{- if hasKey .Values.redis "auth" -}}
{{- fail "twenty: redis.auth was REMOVED in 1.4.0. The Redis password is now a prerequisite `dictionary` secret you create (key: password), named by redis.credentialsSecretName. Upgrading from 1.3.x: create it under a NEW name holding your CURRENT Redis password (do not reuse RELEASE_NAME-twenty-creds, which this upgrade deletes), set redis.credentialsSecretName to that name, and remove redis.auth — see \"Upgrading from 1.3.x\" in the README." -}}
{{- end -}}
{{- if not .Values.redis.credentialsSecretName -}}
{{- fail "twenty: redis.credentialsSecretName is required — the name of your pre-created `dictionary` secret holding the Redis password under the key `password`. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}

{{/*
In HA mode, refuse controlplanecorporation/patroni-postgres 0.1-0.7 for the
postgres-highly-available subchart: they carry a pgvector older than 0.8.7
(CVE-2026-103484). Added in 1.4.1, when the vendored postgres-highly-available
2.5.0 had no guard of its own; postgres-highly-available 3.0.0 (2.0.0) refuses
them too, and this check is kept so the error names Twenty's own key. An empty
value is refused as well, since it would hand the subchart an empty image. Same
matching as pg-ha.validateImage: other registries, digests and non-version tags pass.
*/}}
{{- define "twenty.validatePostgresHAImage" -}}
{{- if .Values.postgresHA.enabled -}}
{{- $raw := (.Values.postgresHA).image | default "" | toString -}}
{{- if not $raw -}}
{{- fail "twenty: postgresHA.image is required in HA mode — the HA database has no image without it. Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove the override from your values to use this chart's default." -}}
{{- end -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "controlplanecorporation/patroni-postgres:" -}}
{{- if hasPrefix $prefix $image -}}
{{- if regexMatch "^0\\.[0-7](\\.[0-9]+)?$" (trimPrefix $prefix $image) -}}
{{- fail (printf "twenty: postgresHA.image %s carries a pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove it from your values to use this chart's default." $raw) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}
