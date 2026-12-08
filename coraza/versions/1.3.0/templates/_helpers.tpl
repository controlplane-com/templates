{{/* Resource Naming */}}

{{/*
Coraza Workload Name
*/}}
{{- define "coraza.name" -}}
{{- printf "%s-coraza-waf" .Release.Name }}
{{- end }}

{{/*
Coraza Secret Custom Rules Name
*/}}
{{- define "coraza.secretRules.name" -}}
{{- printf "%s-coraza-custom-rules" .Release.Name }}
{{- end }}

{{/*
Coraza Secret Startup Name
*/}}
{{- define "coraza.secretStartup.name" -}}
{{- printf "%s-coraza-startup" .Release.Name }}
{{- end }}

{{/*
Coraza Identity Name
*/}}
{{- define "coraza.identity.name" -}}
{{- printf "%s-coraza-identity" .Release.Name }}
{{- end }}

{{/*
Coraza Policy Name
*/}}
{{- define "coraza.policy.name" -}}
{{- printf "%s-coraza-policy" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels
*/}}
{{- define "coraza.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Validation */}}

{{/*
auditLog: Coraza refuses audit log parts that do not start with A or hold a
letter outside A-K and Z, and Caddy then exits at start ("invalid audit log
parts"), so check them at render. The chart also requires the closing Z.
Only when the audit log is on, like the wizard rule, which is hidden with it.
*/}}
{{- define "coraza.validate" -}}
{{- if not (kindIs "bool" .Values.auditLog.enabled) -}}
{{- fail (printf "coraza: auditLog.enabled must be true or false — got '%v'" .Values.auditLog.enabled) -}}
{{- end -}}
{{- if and .Values.auditLog.enabled (not (regexMatch "^A[B-K]*Z$" (printf "%v" .Values.auditLog.parts))) -}}
{{- fail (printf "coraza: auditLog.parts must be A, then any of the letters B to K, then Z (for example AHZ) — got '%v'. Parts B, C, E, F, I, J and K write request and response headers and bodies, such as cookies, Authorization headers and passwords, to the log; see the README." .Values.auditLog.parts) -}}
{{- end -}}
{{- end }}
