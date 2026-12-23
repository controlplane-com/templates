{{/* Resource Naming */}}

{{/*
OpenBao Workload Name
*/}}
{{- define "openbao.name" -}}
{{- printf "%s-openbao" .Release.Name }}
{{- end }}

{{/*
OpenBao Volume Set Name (raft data)
*/}}
{{- define "openbao.volume.name" -}}
{{- printf "%s-openbao-data" .Release.Name }}
{{- end }}

{{/*
OpenBao Config Secret Name (opaque: rendered HCL server config)
*/}}
{{- define "openbao.secret.config.name" -}}
{{- printf "%s-openbao-config" .Release.Name }}
{{- end }}

{{/*
OpenBao Identity Name
*/}}
{{- define "openbao.identity.name" -}}
{{- printf "%s-openbao-identity" .Release.Name }}
{{- end }}

{{/*
OpenBao Policy Name
*/}}
{{- define "openbao.policy.name" -}}
{{- printf "%s-openbao-policy" .Release.Name }}
{{- end }}

{{/*
Internal service DNS host — advertised api_addr / cluster_addr base
*/}}
{{- define "openbao.internal.host" -}}
{{- printf "%s.%s.cpln.local" (include "openbao.name" .) .Values.global.cpln.gvc }}
{{- end }}


{{/* Validation */}}

{{/*
Validate configuration — seal mode enum + per-mode required fields, internal access enum.
*/}}
{{- define "openbao.validate" -}}
{{- $seal := .Values.seal.type -}}
{{- if not (or (eq $seal "static") (eq $seal "awskms") (eq $seal "gcpckms")) -}}
  {{- fail "seal.type must be one of: static, awskms, gcpckms" -}}
{{- end -}}
{{- if eq $seal "static" -}}
  {{- if not .Values.seal.static.secretName -}}
    {{- fail "seal.static.secretName is required when seal.type is static (name of the prerequisite opaque secret holding the 32-byte unseal key)" -}}
  {{- end -}}
{{- end -}}
{{- if eq $seal "awskms" -}}
  {{- if not .Values.seal.aws.kmsKeyId -}}
    {{- fail "seal.aws.kmsKeyId is required when seal.type is awskms" -}}
  {{- end -}}
  {{- if not .Values.seal.aws.region -}}
    {{- fail "seal.aws.region is required when seal.type is awskms" -}}
  {{- end -}}
  {{- if not .Values.seal.aws.cloudAccountName -}}
    {{- fail "seal.aws.cloudAccountName is required when seal.type is awskms" -}}
  {{- end -}}
  {{- if not .Values.seal.aws.policyName -}}
    {{- fail "seal.aws.policyName is required when seal.type is awskms" -}}
  {{- end -}}
  {{- if not (regexMatch "@sha256:[a-f0-9]{64}$" (toString .Values.seal.aws.pluginImage)) -}}
    {{- fail "seal.aws.pluginImage must be an OCI image pinned by digest (…@sha256:<64 hex>): OpenBao verifies the seal plugin it downloads against that digest" -}}
  {{- end -}}
{{- end -}}
{{- if eq $seal "gcpckms" -}}
  {{- if not .Values.seal.gcp.project -}}
    {{- fail "seal.gcp.project is required when seal.type is gcpckms" -}}
  {{- end -}}
  {{- if not .Values.seal.gcp.region -}}
    {{- fail "seal.gcp.region is required when seal.type is gcpckms" -}}
  {{- end -}}
  {{- if not .Values.seal.gcp.keyRing -}}
    {{- fail "seal.gcp.keyRing is required when seal.type is gcpckms" -}}
  {{- end -}}
  {{- if not .Values.seal.gcp.cryptoKey -}}
    {{- fail "seal.gcp.cryptoKey is required when seal.type is gcpckms" -}}
  {{- end -}}
  {{- if not .Values.seal.gcp.cloudAccountName -}}
    {{- fail "seal.gcp.cloudAccountName is required when seal.type is gcpckms" -}}
  {{- end -}}
  {{- if not (regexMatch "@sha256:[a-f0-9]{64}$" (toString .Values.seal.gcp.pluginImage)) -}}
    {{- fail "seal.gcp.pluginImage must be an OCI image pinned by digest (…@sha256:<64 hex>): OpenBao verifies the seal plugin it downloads against that digest" -}}
  {{- end -}}
{{- end -}}
{{- $type := .Values.internalAccess.type -}}
{{- if not (or (eq $type "none") (eq $type "same-gvc") (eq $type "same-org") (eq $type "workload-list")) -}}
  {{- fail "internalAccess.type must be one of: none, same-gvc, same-org, workload-list" -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "openbao.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "openbao.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "openbao: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
A fresh server is uninitialized, and whoever initializes it first holds its root token. Public access
is refused until the user has run `bao operator init` through `cpln workload exec` and says so with
initialized: true.
*/}}
{{- define "openbao.validateInitialized" -}}
{{- if and .Values.publicAccess.enabled (ne (toString .Values.initialized) "true") -}}
{{- fail (printf "openbao: publicAccess.enabled requires initialized: true. A fresh OpenBao server is uninitialized, and whoever reaches it first can initialize it and hold its root token. If this release has already run `bao operator init`, set initialized: true. Otherwise install with publicAccess.enabled: false, run `cpln workload exec %s-openbao --gvc %s --container openbao -- bao operator init`, store the recovery keys and root token it prints, then upgrade with initialized: true and publicAccess.enabled: true." .Release.Name .Values.global.cpln.gvc) -}}
{{- end -}}
{{- end -}}
