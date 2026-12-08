{{/* Resource Naming */}}

{{/*
SEVS Workload Name
*/}}
{{- define "sevs.name" -}}
{{- printf "%s-sevs" .Release.Name }}
{{- end }}

{{/*
SEVS Identity Name
*/}}
{{- define "sevs.identity.name" -}}
{{- printf "%s-sevs-identity" .Release.Name }}
{{- end }}

{{/*
SEVS Policy Name
*/}}
{{- define "sevs.policy.name" -}}
{{- printf "%s-sevs-policy" .Release.Name }}
{{- end }}

{{/*
SEVS Secret Config Name
*/}}
{{- define "sevs.secret.name" -}}
{{- printf "%s-sevs-config" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "sevs.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "sevs.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{- define "sevs.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}


{{/* Entry validation and policy targets */}}

{{/*
Refuse an entry the syncer cannot run and the policies cannot scope: the GVC and workload policies grant
`edit` only on the targets named here (1.1.0), so every target must be an exact Control Plane resource name.
The syncer matches names exactly; there are no wildcards, and a `*` would never match a resource.
*/}}
{{- define "sevs.validateEntries" -}}
{{- $namePattern := "^[a-z]([-a-z0-9]*[a-z0-9])?$" -}}
{{- $entries := (.Values.sevsConfig | default dict).entries | default list -}}
{{- if not $entries -}}
{{- fail "sevsConfig.entries must list at least one entry: the syncer refuses an empty configuration." -}}
{{- end -}}
{{- range $i, $e := $entries -}}
{{- $t := $e.target | default dict -}}
{{- if not (has $t.type (list "gvc" "workload")) -}}
{{- fail (printf "sevsConfig.entries[%d].target.type must be gvc or workload." $i) -}}
{{- end -}}
{{- if not (regexMatch $namePattern (toString ($t.name | default ""))) -}}
{{- fail (printf "sevsConfig.entries[%d].target.name %q is not a Control Plane resource name (lowercase letters, digits and '-'). Wildcards are not supported: name each GVC or workload exactly." $i (toString ($t.name | default ""))) -}}
{{- end -}}
{{- if eq $t.type "workload" -}}
{{- if not (regexMatch $namePattern (toString ($t.gvc | default ""))) -}}
{{- fail (printf "sevsConfig.entries[%d].target.gvc %q must name the workload's GVC exactly (lowercase letters, digits and '-')." $i (toString ($t.gvc | default ""))) -}}
{{- end -}}
{{- if not $t.container -}}
{{- fail (printf "sevsConfig.entries[%d].target.container is required for a workload target." $i) -}}
{{- end -}}
{{- end -}}
{{- if not $e.secret -}}
{{- fail (printf "sevsConfig.entries[%d].secret is required." $i) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
GVC targets: one `//gvc/NAME` per distinct `type: gvc` entry, sorted. Renders a YAML list item per link.
*/}}
{{- define "sevs.gvcTargetLinks" -}}
{{- $links := list -}}
{{- range (.Values.sevsConfig.entries | default list) -}}
{{- if eq .target.type "gvc" -}}
{{- $links = append $links (printf "//gvc/%s" .target.name) -}}
{{- end -}}
{{- end -}}
{{- range ($links | uniq | sortAlpha) }}
- {{ . }}
{{- end -}}
{{- end }}

{{/*
Workload targets: one `//gvc/GVC/workload/NAME` per distinct `type: workload` entry, sorted. The policy is
org-scoped, so a workload in another GVC than the release's is named by its full link.
*/}}
{{- define "sevs.workloadTargetLinks" -}}
{{- $links := list -}}
{{- range (.Values.sevsConfig.entries | default list) -}}
{{- if eq .target.type "workload" -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" .target.gvc .target.name) -}}
{{- end -}}
{{- end -}}
{{- range ($links | uniq | sortAlpha) }}
- {{ . }}
{{- end -}}
{{- end }}
