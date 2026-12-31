{{/* Resource Naming */}}

{{/*
Dashboard (REST API and web UI). The other workload names extend it, and every start script
derives another workload's canonical endpoint by rewriting its own name prefix (hatchet.script.derive).
*/}}
{{- define "hatchet.dashboard.name" -}}
{{- printf "%s-hatchet" .Release.Name }}
{{- end }}

{{- define "hatchet.engine.name" -}}
{{- printf "%s-hatchet-engine" .Release.Name }}
{{- end }}

{{- define "hatchet.exampleWorker.name" -}}
{{- printf "%s-hatchet-example-worker" .Release.Name }}
{{- end }}

{{- define "hatchet.identity.name" -}}
{{- printf "%s-hatchet-identity" .Release.Name }}
{{- end }}

{{- define "hatchet.policy.name" -}}
{{- printf "%s-hatchet-policy" .Release.Name }}
{{- end }}

{{- define "hatchet.engine.fqdn" -}}
{{- printf "%s.%s.cpln.local" (include "hatchet.engine.name" .) .Values.global.cpln.gvc }}
{{- end }}

{{- define "hatchet.dashboard.fqdn" -}}
{{- printf "%s.%s.cpln.local" (include "hatchet.dashboard.name" .) .Values.global.cpln.gvc }}
{{- end }}

{{- define "hatchet.image" -}}
{{- printf "%s/%s:%s" .root.Values.images.repository .name .root.Values.images.tag }}
{{- end }}

{{/* The tenant hatchet-admin seeds on first boot (upstream's fixed default tenant id). */}}
{{- define "hatchet.tenantId" -}}
707d0855-80ab-4e1f-a156-f1c4546cbf52
{{- end }}


{{/* Database */}}

{{/* HAProxy leader endpoint (HA mode) or the single postgres workload. */}}
{{- define "hatchet.db.host" -}}
{{- if .Values.postgresHA.enabled -}}
{{- printf "%s-postgres-ha-proxy.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- else -}}
{{- printf "%s-postgres.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- end }}
{{- end }}

{{/* Credentials secret of the ACTIVE database (prerequisite; keys username, password, database). */}}
{{- define "hatchet.db.secretName" -}}
{{- if .Values.postgresHA.enabled -}}
{{- .Values.postgresHA.config.credentialsSecretName }}
{{- else -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}
{{- end }}

{{/*
Connection budget. Both bundled PostgreSQL templates allow 100 connections. Reserve 16 for the
database's own tooling and 4 for this chart's transient clients (bootstrap psql, migrate, the
token CLI), leaving 80. Measured per Hatchet process (pg_stat_activity): its main pool
(DATABASE_MAX_CONNS), a DDL pool (DATABASE_DDL_POOL_MAX_CONNS=2) and the Postgres message
queue's pub/sub pool (3) plus one LISTEN connection, so 6 fixed. One surge replica of each
workload is counted. The API keeps a main pool of 6 (12 per dashboard replica); the engine
gets the rest:
  engine pool = floor((80 - 12 x (dashboards + 1)) / (engines + 1)) - 6
  1x1 -> 22, 2x1 -> 12, 3x1 -> 8, 2x2 -> 8, 3x2 -> 5 (refused: below 6).
*/}}
{{- define "hatchet.dbPools.engine" -}}
{{- $e := int .Values.engine.replicas -}}
{{- $d := int .Values.dashboard.replicas -}}
{{- sub (div (sub 80 (mul 12 (add $d 1))) (add $e 1)) 6 -}}
{{- end }}

{{- define "hatchet.dbPools.api" -}}
6
{{- end }}


{{/* Environment */}}

{{/*
Server environment shared by every Hatchet process (engine, API, the admin CLI in the bootstrap
sidecar and the example worker's token minter): they load one config, and API tokens are
signed and checked with the same keys and SERVER_URL. The start scripts add DATABASE_URL,
SERVER_URL, SERVER_AUTH_COOKIE_DOMAIN and SERVER_GRPC_BROADCAST_ADDRESS at boot
(hatchet.script.derive). Args: dict root, pool (main pool size), internalGrpc (address the
process uses to call the engine).
*/}}
{{- define "hatchet.env.server" -}}
{{- $r := .root -}}
- name: DB_HOST
  value: {{ include "hatchet.db.host" $r }}
- name: DB_USER
  value: 'cpln://secret/{{ include "hatchet.db.secretName" $r }}.username'
- name: DB_PASSWORD
  value: 'cpln://secret/{{ include "hatchet.db.secretName" $r }}.password'
- name: DB_NAME
  value: 'cpln://secret/{{ include "hatchet.db.secretName" $r }}.database'
- name: DATABASE_MAX_CONNS
  value: {{ .pool | quote }}
- name: DATABASE_DDL_POOL_MAX_CONNS
  value: "2"
- name: SERVER_MSGQUEUE_PUBSUB_POSTGRES_MAX_CONNS
  value: "3"
- name: SERVER_MSGQUEUE_KIND
  value: postgres
- name: SERVER_ENCRYPTION_MASTER_KEYSET
  value: 'cpln://secret/{{ $r.Values.keys.secretName }}.masterKeyset'
- name: SERVER_ENCRYPTION_JWT_PRIVATE_KEYSET
  value: 'cpln://secret/{{ $r.Values.keys.secretName }}.jwtPrivateKeyset'
- name: SERVER_ENCRYPTION_JWT_PUBLIC_KEYSET
  value: 'cpln://secret/{{ $r.Values.keys.secretName }}.jwtPublicKeyset'
- name: SERVER_AUTH_COOKIE_SECRETS
  value: 'cpln://secret/{{ $r.Values.keys.secretName }}.cookieSecrets'
- name: SERVER_GRPC_INSECURE
  value: "t"
- name: SERVER_INTERNAL_CLIENT_BASE_STRATEGY
  value: none
- name: SERVER_INTERNAL_CLIENT_INTERNAL_GRPC_BROADCAST_ADDRESS
  value: {{ .internalGrpc }}
- name: SERVER_SECURITY_CHECK_ENABLED
  value: "false"
- name: SERVER_PROMETHEUS_ENABLED
  value: "false"
- name: SERVER_ALLOW_SIGNUP
  value: "false"
- name: SERVER_ALLOW_CREATE_TENANT
  value: "false"
- name: SERVER_ALLOW_INVITES
  value: "true"
- name: SERVER_ALLOW_CHANGE_PASSWORD
  value: "true"
- name: SERVER_AUTH_SET_EMAIL_VERIFIED
  value: "false"
{{- if $r.Values.smtp.enabled }}
- name: SERVER_EMAIL_KIND
  value: smtp
- name: SERVER_EMAIL_SMTP_ENABLED
  value: "true"
- name: SERVER_EMAIL_SMTP_SERVER_ADDR
  value: {{ $r.Values.smtp.serverAddress | quote }}
- name: SERVER_EMAIL_SMTP_FROM_EMAIL
  value: {{ $r.Values.smtp.fromEmail | quote }}
- name: SERVER_EMAIL_SMTP_FROM_NAME
  value: {{ $r.Values.smtp.fromName | quote }}
- name: SERVER_EMAIL_SMTP_SUPPORT_EMAIL
  value: {{ $r.Values.smtp.supportEmail | quote }}
{{- if $r.Values.smtp.credentialsSecretName }}
- name: SERVER_EMAIL_SMTP_AUTH_USERNAME
  value: 'cpln://secret/{{ $r.Values.smtp.credentialsSecretName }}.username'
- name: SERVER_EMAIL_SMTP_AUTH_PASSWORD
  value: 'cpln://secret/{{ $r.Values.smtp.credentialsSecretName }}.password'
{{- end }}
{{- end }}
# Read by the start script (hatchet.script.derive), never by Hatchet itself.
- name: HATCHET_DASHBOARD_WORKLOAD
  value: {{ include "hatchet.dashboard.name" $r }}
- name: HATCHET_ENGINE_WORKLOAD
  value: {{ include "hatchet.engine.name" $r }}
- name: HATCHET_GRPC_PUBLIC
  value: {{ ternary "true" "false" (eq (toString $r.Values.engine.publicAccess.enabled) "true") | quote }}
- name: HATCHET_GRPC_INTERNAL_ADDRESS
  value: {{ include "hatchet.engine.fqdn" $r }}:7070
{{- end }}

{{/*
Container args expand $(VAR) and collapse $$, so every $ in an inline script is doubled
(pgedge 3.0.0). A |- block scalar keeps heredoc terminators at column 0.
*/}}
{{- define "hatchet.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}


{{/* Firewall */}}

{{/*
Internal firewall shared by the engine and the dashboard. This chart's own workloads always reach
each other (the API calls the engine, the dashboard waits on its health port, the example worker
connects to both), so `none` and `workload-list` both render a workload list that includes them.
*/}}
{{- define "hatchet.firewall.internal" -}}
{{- $t := .Values.internalAccess.type -}}
{{- if or (eq $t "none") (eq $t "workload-list") }}
inboundAllowType: workload-list
{{- $gvc := .Values.global.cpln.gvc }}
{{- $own := list (printf "//gvc/%s/workload/%s" $gvc (include "hatchet.engine.name" .)) (printf "//gvc/%s/workload/%s" $gvc (include "hatchet.dashboard.name" .)) }}
{{- if .Values.exampleWorker.enabled }}
{{- $own = append $own (printf "//gvc/%s/workload/%s" $gvc (include "hatchet.exampleWorker.name" .)) }}
{{- end }}
{{- $list := $own }}
{{- if eq $t "workload-list" }}
{{- $list = concat $own (.Values.internalAccess.workloads | default list) | uniq }}
{{- end }}
inboundAllowWorkload:
{{- range $list }}
  - {{ . }}
{{- end }}
{{- else }}
inboundAllowType: {{ $t }}
inboundAllowWorkload: []
{{- end }}
{{- end }}

{{- define "hatchet.firewall.external" -}}
{{- if .enabled }}
inboundAllowCIDR:
{{- range .cidrs }}
  - {{ . }}
{{- end }}
{{- else }}
inboundAllowCIDR: []
{{- end }}
inboundBlockedCIDR: []
outboundAllowCIDR:
  - 0.0.0.0/0
outboundAllowHostname: []
outboundBlockedCIDR: []
{{- end }}

{{- define "hatchet.rolloutOptions" -}}
rolloutOptions:
  maxSurgeReplicas: "1"
  maxUnavailableReplicas: "0"
  minReadySeconds: 0
  scalingPolicy: Parallel
  terminationGracePeriodSeconds: 90
{{- end }}

{{- define "hatchet.defaultOptions" -}}
defaultOptions:
  autoscaling:
    maxConcurrency: 0
    maxScale: {{ .replicas }}
    metric: disabled
    minScale: {{ .replicas }}
    scaleToZeroDelay: 300
    target: 100
  capacityAI: false
  debug: false
  suspend: false
  timeoutSeconds: {{ .timeout }}
{{- end }}


{{/* Validation */}}

{{- define "hatchet.validate" -}}
{{- include "hatchet.validateImage" . -}}
{{- include "hatchet.validateDatabase" . -}}
{{- include "hatchet.validateSecrets" . -}}
{{- include "hatchet.validateReplicas" . -}}
{{- include "hatchet.validateSmtp" . -}}
{{- include "hatchet.validateAccess" . -}}
{{- end }}

{{- define "hatchet.validateImage" -}}
{{- if not (regexMatch "^v[0-9]+\\.[0-9]+\\.[0-9]+$" (toString .Values.images.tag)) -}}
{{- fail (printf "hatchet: images.tag %q must be a Hatchet release tag such as v0.120.24 (with the leading v). Every Hatchet image this chart runs uses this one tag." (toString .Values.images.tag)) -}}
{{- end -}}
{{- end }}

{{- define "hatchet.validateDatabase" -}}
{{- if and .Values.postgresHA.enabled .Values.postgres.enabled -}}
{{- fail "hatchet: enable exactly one database — set either postgresHA.enabled or postgres.enabled to true, not both" -}}
{{- end -}}
{{- if and (not .Values.postgresHA.enabled) (not .Values.postgres.enabled) -}}
{{- fail "hatchet: enable exactly one database — postgresHA.enabled (highly available) or postgres.enabled (single instance)" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled (not (dig "proxy" "enabled" true .Values.postgresHA)) -}}
{{- fail "hatchet: postgresHA.proxy.enabled must remain true — Hatchet connects through the HAProxy leader endpoint" -}}
{{- end -}}
{{- if or (and .Values.postgresHA.enabled (dig "pgbouncer" "enabled" false .Values.postgresHA)) (and .Values.postgres.enabled (dig "pgbouncer" "enabled" false .Values.postgres)) -}}
{{- fail "hatchet: pgbouncer.enabled must stay false — Hatchet's PostgreSQL message queue uses LISTEN/NOTIFY, which a transaction pooler breaks" -}}
{{- end -}}
{{- if not (include "hatchet.db.secretName" .) -}}
{{- fail "hatchet: the database credentials secret name is required — set postgresHA.config.credentialsSecretName (HA mode) or postgres.config.credentialsSecretName (single-instance mode) to your pre-created `dictionary` secret holding username, password and database. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}

{{- define "hatchet.validateSecrets" -}}
{{- if not .Values.admin.secretName -}}
{{- fail "hatchet: admin.secretName is required — it names the prerequisite `dictionary` secret holding the `email` and `password` of the admin account created on first boot. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.keys.secretName -}}
{{- fail "hatchet: keys.secretName is required — it names the prerequisite `dictionary` secret holding masterKeyset, jwtPrivateKeyset, jwtPublicKeyset and cookieSecrets. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}

{{- define "hatchet.validateReplicas" -}}
{{- $e := int .Values.engine.replicas -}}
{{- $d := int .Values.dashboard.replicas -}}
{{- if or (lt $e 1) (gt $e 3) -}}
{{- fail "hatchet: engine.replicas must be between 1 and 3 — every engine replica holds its own database connection pools, and the bundled PostgreSQL allows 100 connections" -}}
{{- end -}}
{{- if or (lt $d 1) (gt $d 2) -}}
{{- fail "hatchet: dashboard.replicas must be between 1 and 2" -}}
{{- end -}}
{{- if lt (int (include "hatchet.dbPools.engine" .)) 6 -}}
{{- fail (printf "hatchet: %d engine and %d dashboard replicas exceed the bundled PostgreSQL's 100-connection budget — use at most 2 engine replicas with 2 dashboard replicas" $e $d) -}}
{{- end -}}
{{- end }}

{{- define "hatchet.validateSmtp" -}}
{{- if .Values.smtp.enabled -}}
{{- if not (regexMatch "^[^:\\s]+:[0-9]+$" (toString .Values.smtp.serverAddress)) -}}
{{- fail (printf "hatchet: smtp.serverAddress %q must be host:port, such as smtp.example.com:587" (toString .Values.smtp.serverAddress)) -}}
{{- end -}}
{{- if not .Values.smtp.fromEmail -}}
{{- fail "hatchet: smtp.fromEmail is required when smtp.enabled is true" -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "hatchet.validateAccess" -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "hatchet: internalAccess.type must be 'none', 'same-gvc', 'same-org' or 'workload-list', got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- $cidr := "^([0-9]{1,3}\\.){3}[0-9]{1,3}/[0-9]{1,2}$" -}}
{{- range $name, $pa := dict "engine" .Values.engine.publicAccess "dashboard" .Values.dashboard.publicAccess -}}
{{- if and $pa.enabled (empty $pa.allowedCIDRs) -}}
{{- fail (printf "hatchet: %s.publicAccess.allowedCIDRs must list at least one IP range when %s.publicAccess.enabled is true (0.0.0.0/0 for anywhere)" $name $name) -}}
{{- end -}}
{{- range $pa.allowedCIDRs -}}
{{- if not (regexMatch $cidr (toString .)) -}}
{{- fail (printf "hatchet: %s.publicAccess.allowedCIDRs entry %q is not an IPv4 CIDR such as 203.0.113.0/24" $name (toString .)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{- define "hatchet.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}
