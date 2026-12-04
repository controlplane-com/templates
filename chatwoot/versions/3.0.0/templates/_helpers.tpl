{{/* Resource Naming */}}

{{/*
Chatwoot Web Workload Name
*/}}
{{- define "chatwoot.name" -}}
{{- printf "%s-chatwoot" .Release.Name }}
{{- end }}

{{/*
Chatwoot Sidekiq Worker Workload Name
*/}}
{{- define "chatwoot.worker.name" -}}
{{- printf "%s-chatwoot-worker" .Release.Name }}
{{- end }}

{{/*
Bundled Redis workload name
*/}}
{{- define "chatwoot.redis.name" -}}
{{- printf "%s-chatwoot-redis" .Release.Name }}
{{- end }}

{{/*
Whether FRONTEND_URL must be derived from the platform canonical endpoint at
runtime (no explicit chatwoot.frontendUrl, public access on). The canonical
hostname embeds the ORG alias, which is not injected as its own variable — it
only exists inside CPLN_GLOBAL_ENDPOINT — so it cannot be built at render time.
*/}}
{{- define "chatwoot.frontendUrl.derived" -}}
{{- if and (not .Values.chatwoot.frontendUrl) .Values.publicAccess.enabled -}}
true
{{- end -}}
{{- end }}

{{/*
Bundled Redis hostname, on port 6379.
*/}}
{{- define "chatwoot.redis.host" -}}
{{- printf "%s.%s.cpln.local" (include "chatwoot.redis.name" .) .Values.global.cpln.gvc }}
{{- end }}

{{/*
Local attachment storage volumeset name (/app/storage)
*/}}
{{- define "chatwoot.storage.volumeset.name" -}}
{{- printf "%s-chatwoot-storage" .Release.Name }}
{{- end }}

{{/*
Redis AOF persistence volumeset name (/data)
*/}}
{{- define "chatwoot.redis.volumeset.name" -}}
{{- printf "%s-chatwoot-redis-vs" .Release.Name }}
{{- end }}

{{/*
Redis password secret — a PREREQUISITE the user creates (key: password). Up to
1.2.x the chart created {release}-chatwoot-creds from redis.auth.password.
*/}}
{{- define "chatwoot.secret.redis.name" -}}
{{- .Values.redis.credentialsSecretName }}
{{- end }}

{{/*
Web start-script secret name
*/}}
{{- define "chatwoot.secret.webStart.name" -}}
{{- printf "%s-chatwoot-web-start" .Release.Name }}
{{- end }}

{{/*
Worker start-script secret name
*/}}
{{- define "chatwoot.secret.workerStart.name" -}}
{{- printf "%s-chatwoot-worker-start" .Release.Name }}
{{- end }}

{{/*
Identity name of the web tier and the bundled Redis. Since 3.0.0 the worker has
its own identity: only it may reveal the first super admin's secret.
*/}}
{{- define "chatwoot.identity.name" -}}
{{- printf "%s-chatwoot-identity" .Release.Name }}
{{- end }}

{{/*
Policy name (web + Redis identity)
*/}}
{{- define "chatwoot.policy.name" -}}
{{- printf "%s-chatwoot-policy" .Release.Name }}
{{- end }}

{{/*
Worker identity and policy (3.0.0): the web secrets' set plus the worker start
script and the admin secret, which the web identity cannot reveal.
*/}}
{{- define "chatwoot.worker.identity.name" -}}
{{- printf "%s-chatwoot-worker-identity" .Release.Name }}
{{- end }}

{{- define "chatwoot.worker.policy.name" -}}
{{- printf "%s-chatwoot-worker-policy" .Release.Name }}
{{- end }}

{{/*
Secrets both the web and the worker containers reference through
chatwoot.env.common (the Redis workload reads the Redis password, also here).
*/}}
{{- define "chatwoot.policy.commonTargets" -}}
- //secret/{{ .Values.secrets.name }}
- //secret/{{ include "chatwoot.postgres.secret.name" . }}
- //secret/{{ include "chatwoot.secret.redis.name" . }}
{{- if eq .Values.storage.type "s3-compatible" }}
- //secret/{{ .Values.storage.s3Compatible.auth.secretName }}
{{- end }}
{{- if and .Values.smtp.enabled .Values.smtp.auth.secretName }}
- //secret/{{ .Values.smtp.auth.secretName }}
{{- end }}
{{- end }}

{{/*
The keyless S3 binding, carried by both identities (web and worker both use ActiveStorage).
*/}}
{{- define "chatwoot.identity.aws" -}}
{{- if eq .Values.storage.type "s3" }}
aws:
  cloudAccountLink: //cloudaccount/{{ .Values.storage.s3.cloudAccountName }}
  policyRefs:
    - "{{ .Values.storage.s3.policyName }}"
{{- end }}
{{- end }}


{{/* Dependency Helpers (names are deterministic on .Release.Name — mirror the subchart helpers) */}}

{{/*
Database hostname: the HAProxy leader-only endpoint (HA mode) or the single
postgres workload (dev mode), both on port 5432. Names must match the dependency
charts' own helpers (pg-ha.proxy.name / postgres.name), which are deterministic
on .Release.Name (glitchtip/unleash parent-chart pattern).
*/}}
{{- define "chatwoot.postgres.host" -}}
{{- if .Values.postgresHA.enabled -}}
{{- printf "%s-postgres-ha-proxy.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- else -}}
{{- printf "%s-postgres.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- end }}
{{- end }}

{{/*
Credentials secret of the ACTIVE database — a PREREQUISITE the user creates
(keys: username, password, database). Both database subcharts require it by
name, so Chatwoot requires the same secret rather than building one from
plaintext values; the subchart and Chatwoot both read it. 1.2.1 and earlier
created it from postgres.credentials.*.
HA path: named by postgresHA.config.credentialsSecretName.
Single-instance path: named by postgres.config.credentialsSecretName.
A subchart value cannot be templated by its parent, so each name is a plain
value that both sides read.
*/}}
{{- define "chatwoot.postgres.secret.name" -}}
{{- if .Values.postgresHA.enabled -}}
{{- .Values.postgresHA.config.credentialsSecretName }}
{{- else -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}
{{- end }}


{{/* Shared Environment */}}

{{/*
Environment variables common to the web and worker workloads. Chatwoot is
configured entirely through env vars — there is no config file to mount.
*/}}
{{- define "chatwoot.env.common" -}}
# ── Rails runtime ──
- name: RAILS_ENV
  value: production
# without this Rails writes to log/production.log and nothing reaches cpln logs
- name: RAILS_LOG_TO_STDOUT
  value: "true"
- name: INSTALLATION_ENV
  value: controlplane
# ── Root-of-trust keys (user prerequisite dictionary secret) ──
- name: SECRET_KEY_BASE
  value: cpln://secret/{{ .Values.secrets.name }}.SECRET_KEY_BASE
- name: ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY
  value: cpln://secret/{{ .Values.secrets.name }}.ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY
- name: ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY
  value: cpln://secret/{{ .Values.secrets.name }}.ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY
- name: ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT
  value: cpln://secret/{{ .Values.secrets.name }}.ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT
{{- if .Values.postgresHA.enabled }}
# ── Database (postgres-highly-available subchart, HAProxy leader endpoint) ──
{{- else }}
# ── Database (postgres subchart, single instance — pgvector image) ──
{{- end }}
- name: POSTGRES_HOST
  value: {{ include "chatwoot.postgres.host" . }}
- name: POSTGRES_PORT
  value: "5432"
{{- /* All three come from the user's prerequisite credentials secret — the same
  one the active database subchart initializes from, in either mode. */}}
- name: POSTGRES_DATABASE
  value: cpln://secret/{{ include "chatwoot.postgres.secret.name" . }}.database
- name: POSTGRES_USERNAME
  value: cpln://secret/{{ include "chatwoot.postgres.secret.name" . }}.username
- name: POSTGRES_PASSWORD
  value: cpln://secret/{{ include "chatwoot.postgres.secret.name" . }}.password
# ── Redis (bundled single node) — Sidekiq, ActionCable, cache, onboarding flag ──
# A SINGLE node, deliberately: config/cable.yml builds its own connection from
# REDIS_URL/REDIS_PASSWORD and has no Sentinel support, so a Sentinel master name
# is taken literally and every ActionCable broadcast dies on DNS. A plain,
# resolvable URL is also the only way pub/sub stays on one authoritative node —
# Redis does not propagate published messages from a replica.
- name: REDIS_PASSWORD
  value: cpln://secret/{{ include "chatwoot.secret.redis.name" . }}.password
- name: REDIS_URL
  value: redis://:$(REDIS_PASSWORD)@{{ include "chatwoot.redis.host" . }}:6379
# ── Public base URL (widget snippet, email links, callbacks) ──
# Only the two tier-independent cases are set here. The derived-public case is
# set per tier: CPLN_GLOBAL_ENDPOINT is per-workload, and the worker's own
# endpoint is not publicly reachable — see chatwoot.frontendUrl.derived.
{{- if .Values.chatwoot.frontendUrl }}
- name: FRONTEND_URL
  value: {{ .Values.chatwoot.frontendUrl | quote }}
{{- else if not .Values.publicAccess.enabled }}
- name: FRONTEND_URL
  value: http://{{ include "chatwoot.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local:3000
{{- end }}
# ── Attachment storage (ActiveStorage) ──
{{- if eq .Values.storage.type "local" }}
- name: ACTIVE_STORAGE_SERVICE
  value: local
{{- else if eq .Values.storage.type "s3" }}
# keyless: no AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY — the SDK's default
# credential chain picks up the identity's cloud-account credentials
- name: ACTIVE_STORAGE_SERVICE
  value: amazon
- name: S3_BUCKET_NAME
  value: {{ .Values.storage.s3.bucket | quote }}
- name: AWS_REGION
  value: {{ .Values.storage.s3.region | quote }}
{{- else }}
- name: ACTIVE_STORAGE_SERVICE
  value: s3_compatible
- name: STORAGE_BUCKET_NAME
  value: {{ .Values.storage.s3Compatible.bucket | quote }}
- name: STORAGE_REGION
  value: {{ .Values.storage.s3Compatible.region | quote }}
- name: STORAGE_ENDPOINT
  value: {{ .Values.storage.s3Compatible.endpoint | quote }}
- name: STORAGE_FORCE_PATH_STYLE
  value: {{ .Values.storage.s3Compatible.forcePathStyle | quote }}
- name: STORAGE_ACCESS_KEY_ID
  value: cpln://secret/{{ .Values.storage.s3Compatible.auth.secretName }}.STORAGE_ACCESS_KEY_ID
- name: STORAGE_SECRET_ACCESS_KEY
  value: cpln://secret/{{ .Values.storage.s3Compatible.auth.secretName }}.STORAGE_SECRET_ACCESS_KEY
{{- end }}
{{- if .Values.smtp.enabled }}
# ── Outbound email (off = invites, password resets and email replies fail) ──
- name: SMTP_ADDRESS
  value: {{ .Values.smtp.address | quote }}
- name: SMTP_PORT
  value: {{ .Values.smtp.port | quote }}
- name: SMTP_ENABLE_STARTTLS_AUTO
  value: {{ .Values.smtp.enableStarttlsAuto | quote }}
- name: MAILER_SENDER_EMAIL
  value: {{ .Values.smtp.fromEmail | quote }}
{{- if .Values.smtp.domain }}
- name: SMTP_DOMAIN
  value: {{ .Values.smtp.domain | quote }}
{{- end }}
{{- if .Values.smtp.authentication }}
- name: SMTP_AUTHENTICATION
  value: {{ .Values.smtp.authentication | quote }}
{{- end }}
{{- if .Values.smtp.auth.secretName }}
- name: SMTP_USERNAME
  value: cpln://secret/{{ .Values.smtp.auth.secretName }}.SMTP_USERNAME
- name: SMTP_PASSWORD
  value: cpln://secret/{{ .Values.smtp.auth.secretName }}.SMTP_PASSWORD
{{- end }}
{{- end }}
{{- end }}


{{/* Validation */}}

{{- define "chatwoot.validate" -}}
{{- include "chatwoot.validatePostgresHAImage" . -}}
{{- include "chatwoot.validateDatabaseSecret" . -}}
{{- include "chatwoot.validateRedisSecret" . -}}
{{- include "chatwoot.validateAdmin" . -}}
{{- if not .Values.secrets.name -}}
{{- fail "chatwoot: secrets.name is required — the name of the prerequisite dictionary secret holding SECRET_KEY_BASE and the three ACTIVE_RECORD_ENCRYPTION_* keys (must exist BEFORE install)" -}}
{{- end -}}
{{- if lt (int .Values.chatwoot.replicas) 1 -}}
{{- fail (printf "chatwoot: chatwoot.replicas must be at least 1, got '%v'" .Values.chatwoot.replicas) -}}
{{- end -}}
{{- if lt (int .Values.worker.concurrency) 1 -}}
{{- fail (printf "chatwoot: worker.concurrency must be at least 1, got '%v'" .Values.worker.concurrency) -}}
{{- end -}}
{{- if not (has .Values.storage.type (list "local" "s3" "s3-compatible")) -}}
{{- fail (printf "chatwoot: storage.type must be 'local', 's3', or 's3-compatible', got '%s'" .Values.storage.type) -}}
{{- end -}}
{{- if and (gt (int .Values.chatwoot.replicas) 1) (eq .Values.storage.type "local") -}}
{{- fail "chatwoot: chatwoot.replicas > 1 requires storage.type 's3' or 's3-compatible' — local attachments live on a per-replica volumeset and would 404 across replicas" -}}
{{- end -}}
{{- if eq .Values.storage.type "s3" -}}
{{- if not .Values.storage.s3.bucket -}}
{{- fail "chatwoot: storage.s3.bucket is required when storage.type is s3" -}}
{{- end -}}
{{- if not .Values.storage.s3.region -}}
{{- fail "chatwoot: storage.s3.region is required when storage.type is s3" -}}
{{- end -}}
{{- if or (not .Values.storage.s3.cloudAccountName) (not .Values.storage.s3.policyName) -}}
{{- fail "chatwoot: storage.type s3 is keyless-only — set storage.s3.cloudAccountName and storage.s3.policyName (a bucket-scoped IAM policy). For a non-AWS S3 server use storage.type: s3-compatible with static keys" -}}
{{- end -}}
{{- end -}}
{{- if eq .Values.storage.type "s3-compatible" -}}
{{- if not .Values.storage.s3Compatible.bucket -}}
{{- fail "chatwoot: storage.s3Compatible.bucket is required when storage.type is s3-compatible" -}}
{{- end -}}
{{- if not .Values.storage.s3Compatible.endpoint -}}
{{- fail "chatwoot: storage.s3Compatible.endpoint is required when storage.type is s3-compatible (the S3 API address, with scheme and port)" -}}
{{- end -}}
{{- if not .Values.storage.s3Compatible.auth.secretName -}}
{{- fail "chatwoot: storage.s3Compatible.auth.secretName is required when storage.type is s3-compatible — a dictionary secret with STORAGE_ACCESS_KEY_ID and STORAGE_SECRET_ACCESS_KEY, created BEFORE install" -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "chatwoot: internalAccess.type must be 'none', 'same-gvc', 'same-org', or 'workload-list', got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- if and (eq .Values.internalAccess.type "workload-list") (not .Values.internalAccess.workloads) -}}
{{- fail "chatwoot: internalAccess.workloads must list at least one workload link when internalAccess.type is workload-list" -}}
{{- end -}}
{{- if .Values.smtp.enabled -}}
{{- if not .Values.smtp.address -}}
{{- fail "chatwoot: smtp.address is required when smtp.enabled is true (the SMTP server host — Chatwoot reads SMTP_ADDRESS, not SMTP_HOST)" -}}
{{- end -}}
{{- if not .Values.smtp.fromEmail -}}
{{- fail "chatwoot: smtp.fromEmail is required when smtp.enabled is true (MAILER_SENDER_EMAIL)" -}}
{{- end -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled .Values.postgres.enabled -}}
{{- fail "chatwoot: enable exactly one database — set either postgresHA.enabled or postgres.enabled to true, not both" -}}
{{- end -}}
{{- if and (not .Values.postgresHA.enabled) (not .Values.postgres.enabled) -}}
{{- fail "chatwoot: enable exactly one database — postgresHA.enabled (production, pgvector native) or postgres.enabled (dev/lightweight, needs a pgvector image)" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled (not (dig "proxy" "enabled" true .Values.postgresHA)) -}}
{{- fail "chatwoot: postgresHA.proxy.enabled must remain true — the HAProxy leader endpoint is Chatwoot's stable database endpoint" -}}
{{- end -}}
{{- if and .Values.postgres.enabled (hasPrefix "postgres:" .Values.postgres.image) -}}
{{- fail (printf "chatwoot: postgres.image '%s' is the stock PostgreSQL image, which does not ship pgvector — Chatwoot's schema load runs CREATE EXTENSION \"vector\" and would fail. Use a pgvector-carrying image (default: pgvector/pgvector:0.8.7-pg19) or switch to postgresHA.enabled" .Values.postgres.image) -}}
{{- end -}}
{{- end }}


{{/*
3.0.0 seeds the first super admin from a prerequisite secret instead of leaving
/installation/onboarding open to whoever reaches the public endpoint first (5618).
The name and account name are plain values; an empty one would fail the seed at
boot (Chatwoot requires a user name), so both are refused at render instead.
*/}}
{{- define "chatwoot.validateAdmin" -}}
{{- if not .Values.admin.secretName -}}
{{- fail "chatwoot: admin.secretName is required — the name of the prerequisite dictionary secret holding the first super admin's email and password (keys: email, password). It must exist BEFORE install; see Prerequisites in the README." -}}
{{- end -}}
{{- if not (trim (toString (.Values.admin.name | default ""))) -}}
{{- fail "chatwoot: admin.name is required — the first super admin's display name (Chatwoot refuses a user without a name)." -}}
{{- end -}}
{{- if not (trim (toString (.Values.admin.accountName | default ""))) -}}
{{- fail "chatwoot: admin.accountName is required — the name of the first Chatwoot account the super admin owns." -}}
{{- end -}}
{{- end }}


{{/*
The bundled Redis password became a user-created prerequisite secret in 1.3.0, like
the database credentials. A values file still carrying redis.auth.password fails at
render, naming its replacement and the upgrade procedure. The value never reaches
Helm any more, so its URL-safe character set is documented rather than checked.
*/}}
{{- define "chatwoot.validateRedisSecret" -}}
{{- if and (hasKey .Values.redis "auth") (hasKey (.Values.redis.auth | default dict) "password") -}}
{{- fail "chatwoot: redis.auth.password was REMOVED in 1.3.0. The Redis password is now a prerequisite `dictionary` secret you create (key: password), named by redis.credentialsSecretName. Upgrading from 1.2.x: create it under a NEW name holding your CURRENT Redis password, set redis.credentialsSecretName to that name, and remove redis.auth — see \"Upgrading from 1.2.x\" in the README." -}}
{{- end -}}
{{- if not .Values.redis.credentialsSecretName -}}
{{- fail "chatwoot: redis.credentialsSecretName is required — the name of the prerequisite dictionary secret holding the Redis password (key: password; letters, digits, - and _ only). It must exist BEFORE install." -}}
{{- end -}}
{{- end }}


{{/*
The bundled database's credentials became a user-created prerequisite secret in
1.3.0: both database subcharts require a pre-existing secret, so Chatwoot requires
the same one instead of rendering it from plaintext values. The removed key is
named explicitly so a 1.2.x values file fails at render with its replacement and
the upgrade procedure. No compatibility shims — the version bump IS the migration
path.
*/}}
{{- define "chatwoot.validateDatabaseSecret" -}}
{{- if hasKey .Values.postgres "credentials" -}}
{{- fail "chatwoot: postgres.credentials was REMOVED in 1.3.0. The database credentials are now a prerequisite `dictionary` secret you create (keys: username, password, database), named by postgresHA.config.credentialsSecretName (HA mode) or postgres.config.credentialsSecretName (single-instance mode). Upgrading from 1.2.x: create it under a NEW name holding your EXISTING values, set the credentialsSecretName of the mode you use to that name, and remove postgres.credentials — see \"Upgrading from 1.2.x\" in the README." -}}
{{- end -}}
{{- if not (include "chatwoot.postgres.secret.name" .) -}}
{{- fail "chatwoot: the database credentials secret name is required — set postgresHA.config.credentialsSecretName (HA mode) or postgres.config.credentialsSecretName (single-instance mode) to your pre-created `dictionary` secret holding username, password and database. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common tags
*/}}
{{- define "chatwoot.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
Refuse controlplanecorporation/patroni-postgres 0.1-0.7 for the HA database: they carry a pgvector older
than 0.8.7 (CVE-2026-103484). Added in 1.3.1, when the vendored postgres-highly-available 2.5.0 had no
guard of its own; postgres-highly-available 3.0.0 (2.0.0) refuses them too, and this check is kept so the
error names Chatwoot's own key. An empty value is refused as well, since it would hand the subchart an
empty image. Same matching as pg-ha.validateImage: other registries, digests and non-version tags pass.
*/}}
{{- define "chatwoot.validatePostgresHAImage" -}}
{{- if .Values.postgresHA.enabled -}}
{{- $raw := .Values.postgresHA.image | default "" | toString -}}
{{- if not $raw -}}
{{- fail "chatwoot: postgresHA.image is required — the HA database has no image without it. Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove it from your values to use the chart default." -}}
{{- end -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "controlplanecorporation/patroni-postgres:" -}}
{{- if hasPrefix $prefix $image -}}
{{- if regexMatch "^0\\.[0-7](\\.[0-9]+)?$" (trimPrefix $prefix $image) -}}
{{- fail (printf "chatwoot: postgresHA.image %s carries a pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove it from your values to use the chart default." $raw) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/* A volume snapshot schedule runs at most hourly: a 5-field cron with a single fixed minute. */}}
{{- define "chatwoot.validateSnapshots" -}}
{{- $s := trim (toString (.Values.storage.local.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "chatwoot: storage.local.volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
