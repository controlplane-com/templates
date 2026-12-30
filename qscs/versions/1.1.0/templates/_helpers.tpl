{{/* Resource Naming */}}

{{- define "qscs.name" -}}
{{- printf "%s-qscs" .Release.Name }}
{{- end }}

{{- define "qscs.volume.name" -}}
{{- printf "%s-qscs-data" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{- define "qscs.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/*
Replicas per GVC location: one for initialLocation plus one per additionalNodes
entry. Returned as JSON ({"aws-us-east-1": 2, ...}).
*/}}
{{- define "qscs.replicasByLocation" -}}
{{- $counts := dict .Values.initialLocation 1 -}}
{{- range .Values.additionalNodes -}}
{{- $_ := set $counts . (add 1 (default 0 (get $counts .))) -}}
{{- end -}}
{{- $counts | toJson -}}
{{- end }}


{{/* Validation */}}

{{- define "qscs.validate" -}}
{{/* Upgrades reusing 1.0.x values can omit both opt-in flags. Reject quoted booleans such as "false". */}}
{{- range $key := list "localEnrollment" "instantAuth" "browserNavigation" "telemetryEnabled" -}}
{{- if and (hasKey $.Values $key) (not (kindIs "bool" (get $.Values $key))) -}}
{{- fail (printf "qscs: %s must be true or false" $key) -}}
{{- end -}}
{{- end -}}
{{- if gt (len .Values.additionalNodes) 199 -}}
{{- fail "qscs: a cluster supports one initial node and up to 199 additional nodes" -}}
{{- end -}}
{{/* An older image could silently ignore the requested enrollment or sign-in policy. Allow mirrors of the pinned digest. */}}
{{- if and (or .Values.localEnrollment .Values.instantAuth) (not (hasSuffix "@sha256:8488c5508e6d3b26208fe6afd09922ff7f89ec38d07c63396aeffaa5cab15053" (.Values.image | toString))) -}}
{{- fail "qscs: use the chart's pinned image digest for local enrollment or InstantAuth" -}}
{{- end -}}
{{- if gt (len .Release.Name) 44 -}}
{{- fail "qscs: the release name must be at most 44 characters" -}}
{{- end -}}
{{- $authority := "(\\[[0-9A-Fa-f:]+\\]|[A-Za-z0-9.-]+)(:[0-9]{1,5})?" -}}
{{- if not (regexMatch (printf "^(https?://%s/?|%s)$" $authority $authority) (.Values.origin | toString)) -}}
{{- fail "qscs: origin must be an http(s) URL or a bare hostname/IP with an optional port, without credentials, path, query or fragment — e.g. https://origin.example.com or 203.0.113.110:80" -}}
{{- end -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" (.Values.initialLocation | toString)) -}}
{{- fail "qscs: initialLocation is required — the name of a location of the GVC, e.g. aws-us-east-1" -}}
{{- end -}}
{{- range .Values.additionalNodes -}}
{{- if not (regexMatch "^[a-z0-9]([-a-z0-9]*[a-z0-9])?$" (. | toString)) -}}
{{- fail (printf "qscs: additionalNodes entries are GVC location names, e.g. aws-us-east-1 — got '%v'" .) -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.volumeset.fileSystemType (list "xfs" "ext4")) -}}
{{- fail "qscs: volumeset.fileSystemType must be xfs or ext4" -}}
{{- end -}}
{{- end }}
