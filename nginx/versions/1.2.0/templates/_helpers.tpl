{{/* Resource Naming */}}

{{/*
Nginx Workload Name
*/}}
{{- define "nginx.name" -}}
{{- printf "%s-nginx" .Release.Name }}
{{- end }}

{{/*
Nginx Example Workload Name
*/}}
{{- define "nginx.example.name" -}}
{{- printf "%s-example" .Release.Name }}
{{- end }}

{{/*
Nginx Secret Config Name
*/}}
{{- define "nginx.secretConfig.name" -}}
{{- printf "%s-nginx-config" .Release.Name }}
{{- end }}

{{/*
Nginx Identity Name
*/}}
{{- define "nginx.identity.name" -}}
{{- printf "%s-nginx-identity" .Release.Name }}
{{- end }}

{{/*
Nginx Policy Name
*/}}
{{- define "nginx.policy.name" -}}
{{- printf "%s-nginx-policy" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "nginx.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "nginx.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{- define "nginx.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Refuse settings the platform or the proxy cannot honour.
*/}}
{{- define "nginx.validate" -}}
{{- $types := list "none" "same-gvc" "same-org" "workload-list" -}}
{{- if not (has .Values.internalAccess.type $types) -}}
{{- fail (printf "nginx: internalAccess.type must be one of none, same-gvc, same-org, workload-list (got %q)" (toString .Values.internalAccess.type)) -}}
{{- end -}}
{{- if and (eq .Values.internalAccess.type "workload-list") (empty .Values.internalAccess.workloads) -}}
{{- fail "nginx: internalAccess.type workload-list needs at least one entry in internalAccess.workloads (//gvc/GVC_NAME/workload/WORKLOAD_NAME)" -}}
{{- end -}}
{{- end -}}
