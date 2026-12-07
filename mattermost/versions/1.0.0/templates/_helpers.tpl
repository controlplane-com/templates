{{/* Resource Naming */}}

{{- define "mattermost.name" -}}
{{- printf "%s-mattermost" .Release.Name }}
{{- end }}

{{- define "mattermost.identity.name" -}}
{{- printf "%s-mattermost-identity" .Release.Name }}
{{- end }}

{{- define "mattermost.policy.name" -}}
{{- printf "%s-mattermost-policy" .Release.Name }}
{{- end }}

{{- define "mattermost.gvcPolicy.name" -}}
{{- printf "%s-mattermost-gvc-policy" .Release.Name }}
{{- end }}

{{- define "mattermost.volume.name" -}}
{{- printf "%s-mattermost-data" .Release.Name }}
{{- end }}

{{/*
Credentials secret of the ACTIVE database — a PREREQUISITE the user creates
(dictionary: username, password, database). Both database subcharts require it
by name and initialize from it; Mattermost connects with the same keys. A parent
cannot template a subchart value, so each mode names it under its own key.
*/}}
{{- define "mattermost.secret.db.name" -}}
{{- if .Values.postgresHA.enabled -}}
{{- .Values.postgresHA.config.credentialsSecretName }}
{{- else -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}
{{- end }}

{{/*
Render a script for a container arg. The platform, like Kubernetes, expands
$(VAR) and turns $$ into $ inside container args, so every $ is doubled and
the shell receives the script byte for byte. Copied from directus.inlineScript /
pgedge.inlineScript.
*/}}
{{- define "mattermost.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}


{{/* Dependency Helpers (subchart names are deterministic on .Release.Name) */}}

{{/*
Workload name of the database endpoint Mattermost connects to: the HAProxy
leader-only endpoint in HA mode (pg-ha.proxy.name), or the single postgres
workload otherwise (postgres.name).
*/}}
{{- define "mattermost.postgres.workload" -}}
{{- if .Values.postgresHA.enabled -}}
{{- printf "%s-postgres-ha-proxy" .Release.Name }}
{{- else -}}
{{- printf "%s-postgres" .Release.Name }}
{{- end }}
{{- end }}

{{/* Fully-qualified internal hostname (the bare short name is not reliable). */}}
{{- define "mattermost.postgres.host" -}}
{{- printf "%s.%s.cpln.local" (include "mattermost.postgres.workload" .) .Values.global.cpln.gvc }}
{{- end }}

{{/*
The PostgreSQL connection URL, composed at CONTAINER START from the three
cpln://secret env vars DB_USERNAME, DB_PASSWORD and DB_NAME (declared before
the variables that use it: $(VAR) expands only previously defined variables).
No credential is ever rendered. The password must be URL-safe.
*/}}
{{- define "mattermost.dataSource" -}}
{{- printf "postgres://$(DB_USERNAME):$(DB_PASSWORD)@%s:5432/$(DB_NAME)?sslmode=disable&connect_timeout=10" (include "mattermost.postgres.host" .) }}
{{- end }}

{{/*
This release's OWN workloads, as firewall links. Merged into every
`workload-list` inbound list so a user-supplied list can never lock the release
out of itself.
*/}}
{{- define "mattermost.ownWorkloadLinks" -}}
- //gvc/{{ .Values.global.cpln.gvc }}/workload/{{ include "mattermost.name" . }}
{{- end -}}

{{/*
Whether S3 storage authenticates keyless via the AWS cloud account on the
identity (storage.type=s3 with no static-key secret supplied).
*/}}
{{- define "mattermost.s3.keyless" -}}
{{- if and (eq .Values.storage.type "s3") (not .Values.storage.s3.auth.secretName) -}}
true
{{- end -}}
{{- end }}

{{/*
FileSettings.AmazonS3Endpoint: host[:port] with no scheme. An S3-compatible
server names its own; AWS gets the bucket region's regional endpoint.
*/}}
{{- define "mattermost.s3.endpoint" -}}
{{- if .Values.storage.s3.endpoint -}}
{{- .Values.storage.s3.endpoint -}}
{{- else -}}
{{- printf "s3.%s.amazonaws.com" .Values.storage.s3.region -}}
{{- end -}}
{{- end }}

{{/*
SiteURL. Never assembled from parts: the canonical hostname shape is not
stable and there is no org-alias variable, so the public branch is this
container's own CPLN_GLOBAL_ENDPOINT (already a full https:// URL), expanded by
the platform at container start. With public access off the only route in is
`cpln port-forward`, so the browser's real origin is http://localhost:8065.
*/}}
{{- define "mattermost.siteUrl" -}}
{{- if .Values.mattermost.siteUrl -}}
{{- .Values.mattermost.siteUrl -}}
{{- else if .Values.publicAccess.enabled -}}
$(CPLN_GLOBAL_ENDPOINT)
{{- else -}}
http://localhost:8065
{{- end -}}
{{- end }}

{{/* EmailSettings.ConnectionSecurity from email.security. */}}
{{- define "mattermost.email.security" -}}
{{- $m := dict "none" "" "starttls" "STARTTLS" "tls" "TLS" -}}
{{- get $m (toString .Values.email.security) -}}
{{- end }}


{{/* Placement */}}

{{/*
`autoscaling` for one options entry. `scale` is the replica count to pin to — 0
for `defaultOptions`, 1 for the one `localOptions` entry.

A workload runs in EVERY location its GVC has, so `defaultOptions` at 0/0 is
what confines this release to one location BY CONSTRUCTION: a GVC location this
release did not ask for gets `desiredScale: 0` and starts nothing.

Every field is REPEATED in the localOptions entry: the API completes a partial
entry from its OWN platform defaults, not from defaultOptions.
*/}}
{{- define "mattermost.autoscaling" -}}
maxConcurrency: 0
maxScale: {{ .scale }}
metric: disabled
minScale: {{ .scale }}
scaleToZeroDelay: 300
target: 100
{{- end -}}

{{/* The single `localOptions` entry: one replica, in the one configured location. */}}
{{- define "mattermost.localOptions" -}}
- autoscaling:
    {{- include "mattermost.autoscaling" (dict "scale" 1) | nindent 4 }}
  capacityAI: false
  debug: false
  location: //location/{{ .Values.location }}
  suspend: false
  timeoutSeconds: 300
{{- end -}}


{{/* Labeling */}}

{{- define "mattermost.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Validation */}}

{{- define "mattermost.validate" -}}
{{- if hasKey .Values "gvc" -}}
{{- fail "mattermost: a `gvc` values key is not supported — this chart deploys into the GVC you install it into (global.cpln.gvc) and never creates one" -}}
{{- end -}}
{{- include "mattermost.validateLocation" . -}}
{{- if not .Values.admin.secretName -}}
{{- fail "mattermost: admin.secretName is required — it names the prerequisite `dictionary` secret holding username, email and password of the first administrator. Create it BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if .Values.mattermost.siteUrl -}}
{{- if not (regexMatch "^https?://[^/]+$" .Values.mattermost.siteUrl) -}}
{{- fail (printf "mattermost: mattermost.siteUrl must be a scheme and host with no path or trailing slash, e.g. https://chat.example.com — got '%s'" .Values.mattermost.siteUrl) -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.storage.type (list "local" "s3")) -}}
{{- fail (printf "mattermost: storage.type must be 'local' or 's3', got '%s'" .Values.storage.type) -}}
{{- end -}}
{{- if eq .Values.storage.type "local" -}}
{{- if lt (int .Values.storage.local.volumeset.capacity) 10 -}}
{{- fail (printf "mattermost: storage.local.volumeset.capacity must be at least 10 (GiB), got '%v'" .Values.storage.local.volumeset.capacity) -}}
{{- end -}}
{{- include "mattermost.validateSnapshots" . -}}
{{- end -}}
{{- if eq .Values.storage.type "s3" -}}
{{- if not .Values.storage.s3.bucket -}}
{{- fail "mattermost: storage.s3.bucket is required when storage.type is s3" -}}
{{- end -}}
{{- if contains "://" (toString .Values.storage.s3.endpoint) -}}
{{- fail (printf "mattermost: storage.s3.endpoint is host[:port] with no scheme, e.g. my-minio.my-gvc.cpln.local:9000 (use storage.s3.ssl for http/https) — got '%s'" .Values.storage.s3.endpoint) -}}
{{- end -}}
{{- if and .Values.storage.s3.auth.secretName (not .Values.storage.s3.endpoint) -}}
{{- fail "mattermost: static keys (storage.s3.auth.secretName) are only for S3-compatible servers (storage.s3.endpoint set). For AWS S3 leave auth.secretName empty and use the keyless cloud-account path (cloudAccountName + policyName)" -}}
{{- end -}}
{{- if and (not .Values.storage.s3.auth.secretName) (or (not .Values.storage.s3.cloudAccountName) (not .Values.storage.s3.policyName)) -}}
{{- fail "mattermost: s3 storage needs credentials — AWS S3: set storage.s3.cloudAccountName + storage.s3.policyName (keyless); S3-compatible server: set storage.s3.endpoint + storage.s3.auth.secretName (static-key dictionary secret)" -}}
{{- end -}}
{{- end -}}
{{- if .Values.email.enabled -}}
{{- if or (not .Values.email.host) (not .Values.email.fromAddress) -}}
{{- fail "mattermost: email.host and email.fromAddress are required when email.enabled is true" -}}
{{- end -}}
{{- if not (has (toString .Values.email.security) (list "none" "starttls" "tls")) -}}
{{- fail (printf "mattermost: email.security must be 'none', 'starttls' or 'tls', got '%v'" .Values.email.security) -}}
{{- end -}}
{{- $port := int .Values.email.port -}}
{{- if or (lt $port 1) (gt $port 65535) -}}
{{- fail (printf "mattermost: email.port must be between 1 and 65535, got '%v'" .Values.email.port) -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "mattermost: internalAccess.type must be 'none', 'same-gvc', 'same-org', or 'workload-list', got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- include "mattermost.validateDatabase" . -}}
{{- end }}

{{/* Volume snapshots run at most hourly: one fixed minute in a 5-field cron, or "" for none. */}}
{{- define "mattermost.validateSnapshots" -}}
{{- $s := trim (toString (.Values.storage.local.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "mattermost: storage.local.volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Exactly one database, its HAProxy endpoint kept on in HA mode, its prerequisite
credentials secret named, and the bundled postgres's own firewall still letting
this release in (a parent cannot template a subchart value, so a database
narrowed to a workload list without Mattermost is caught here instead of as a
boot loop).
*/}}
{{- define "mattermost.validateDatabase" -}}
{{- if and .Values.postgres.enabled .Values.postgresHA.enabled -}}
{{- fail "mattermost: enable exactly one database — set either postgres.enabled or postgresHA.enabled to true, not both" -}}
{{- end -}}
{{- if and (not .Values.postgres.enabled) (not .Values.postgresHA.enabled) -}}
{{- fail "mattermost: enable exactly one database — postgres.enabled (single instance, default) or postgresHA.enabled (Patroni + etcd + HAProxy)" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled (not (dig "proxy" "enabled" true .Values.postgresHA)) -}}
{{- fail "mattermost: postgresHA.proxy.enabled must remain true — the HAProxy leader endpoint is the database endpoint Mattermost connects to" -}}
{{- end -}}
{{- if not (include "mattermost.secret.db.name" .) -}}
{{- fail "mattermost: the database credentials secret name is required — set postgres.config.credentialsSecretName (single-instance mode) or postgresHA.config.credentialsSecretName (HA mode) to your pre-created `dictionary` secret holding username, password and database. See Prerequisites in the README." -}}
{{- end -}}
{{- if and .Values.postgres.enabled .Values.postgres.internalAccess -}}
{{- $pgAccess := .Values.postgres.internalAccess -}}
{{- $self := printf "//gvc/%s/workload/%s" .Values.global.cpln.gvc (include "mattermost.name" .) -}}
{{- if eq ($pgAccess.type | default "") "none" -}}
{{- fail "mattermost: postgres.internalAccess.type must not be 'none' — Mattermost reaches the bundled database over the GVC internal network. Use 'same-gvc' (default) or 'workload-list' including this release's Mattermost workload" -}}
{{- end -}}
{{- if eq ($pgAccess.type | default "") "workload-list" -}}
{{- if not (has $self ($pgAccess.workloads | default list)) -}}
{{- fail (printf "mattermost: postgres.internalAccess.type is 'workload-list' but the list does not include this release's Mattermost workload — add '%s', or the app cannot reach its own database" $self) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
`location` names the ONE GVC location Mattermost runs in. Helm cannot see the
live GVC at render time, so a `location` the GVC does NOT have is not checkable
here: the platform accepts it and the release runs nothing (README names the
symptom).
*/}}
{{- define "mattermost.validateLocation" -}}
{{- if not .Values.location -}}
{{- fail "mattermost: `location` is required — it names the ONE location of your GVC that Mattermost runs in, e.g. `location: aws-us-east-1`. List your GVC's locations with `cpln gvc get <gvc> -o yaml` (spec.staticPlacement.locationLinks)." -}}
{{- end -}}
{{- if not (kindIs "string" .Values.location) -}}
{{- fail "mattermost: `location` must be a single location NAME, e.g. `location: aws-us-east-1`. Mattermost Team Edition runs as one server in exactly one location." -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]+(-[a-z0-9]+)*$" .Values.location) -}}
{{- fail (printf "mattermost: `location` must be a bare location NAME like `aws-us-east-1`, got '%s'. A link form (`//location/x`) or a comma-separated list stores a placement that matches no real location — so Mattermost starts NOWHERE and the logs are silent." .Values.location) -}}
{{- end -}}
{{- if hasKey .Values "locations" -}}
{{- fail "mattermost: `locations` (plural) is not a key of this chart. Mattermost runs in exactly ONE location — use the singular `location`, e.g. `location: aws-us-east-1`." -}}
{{- end -}}
{{- end }}
