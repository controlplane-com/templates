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
{{/* Upgrades reusing 1.0.x values can omit the enrollment and InstantAuth keys. Reject quoted booleans. */}}
{{- range $key := list "localEnrollment" "instantAuth" "browserNavigation" "telemetryEnabled" -}}
{{- if and (hasKey $.Values $key) (not (kindIs "bool" (get $.Values $key))) -}}
{{- fail (printf "qscs: %s must be true or false" $key) -}}
{{- end -}}
{{- end -}}
{{- if gt (len .Values.additionalNodes) 199 -}}
{{- fail "qscs: a cluster supports one initial node and up to 199 additional nodes" -}}
{{- end -}}
{{- if and (hasKey .Values "additionalOrigins") (not (kindIs "slice" .Values.additionalOrigins)) -}}
{{- fail "qscs: additionalOrigins must be a list" -}}
{{- end -}}
{{- if or .Values.additionalOrigins .Values.originRoutes .Values.fallbackReplica -}}
{{- if or (not .Values.localEnrollment) .Values.instantAuth .Values.identityGate .Values.customerDirectoryZone -}}
{{- fail "qscs: startup routing and additional origins require fresh local enrollment without identity gates or directory zones" -}}
{{- end -}}
{{- end -}}
{{- $advanced := or .Values.identityGate .Values.enableMgmtApi (include "qscs.deliveryEnv" . | trim) -}}
{{/* An older image could silently ignore the requested enrollment or sign-in policy. Allow mirrors of the pinned digest. */}}
{{- if and (or .Values.localEnrollment .Values.instantAuth $advanced) (not (hasSuffix "@sha256:16d8a56d69429d78a6f69e44c5fb874f4e5900fbedc34ced1e16a4f44c424b6f" (.Values.image | toString))) -}}
{{- fail "qscs: use the chart's pinned image digest for local enrollment, identity or delivery options" -}}
{{- end -}}
{{- if gt (len .Release.Name) 44 -}}
{{- fail "qscs: the release name must be at most 44 characters" -}}
{{- end -}}
{{- include "qscs.checkAddress" .Values.origin -}}
{{- with .Values.upstream -}}
{{- if contains "/" . }}{{ fail "qscs: upstream must be a host with optional port" }}{{ end -}}
{{- include "qscs.checkAddress" . -}}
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
