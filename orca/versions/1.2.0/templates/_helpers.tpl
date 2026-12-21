{{/* Resource Naming */}}

{{- define "orca.name" -}}
{{- printf "%s-orca" .Release.Name }}
{{- end }}

{{- define "orca.volumeset.name" -}}
{{- printf "%s-orca-data" .Release.Name }}
{{- end }}

{{- define "orca.identity.name" -}}
{{- printf "%s-orca-identity" .Release.Name }}
{{- end }}

{{/* Workspace sandboxes: the identity they run as lives in the org's sandbox GVC. */}}
{{- define "orca.ws.name" -}}
{{- printf "%s-orca-ws" .Release.Name }}
{{- end }}

{{- define "orca.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/* Double every $ (container args expand $(VAR) and collapse $$). */}}
{{- define "orca.inlineScript" -}}
{{- . | replace "$" "$$" -}}
{{- end }}

{{/* "500m" -> 500, "2" -> 2000, "1.5" -> 1500 */}}
{{- define "orca.millicores" -}}
{{- $v := toString . -}}
{{- if hasSuffix "m" $v -}}
{{- int (trimSuffix "m" $v) -}}
{{- else -}}
{{- int (mulf (float64 $v) 1000) -}}
{{- end -}}
{{- end }}

{{/* Validation */}}

{{- define "orca.validate" -}}
{{- $o := .Values.orca -}}
{{- if not (regexMatch "^[0-9]+\\.[0-9]+\\.[0-9]+$" (toString $o.version)) -}}
{{- fail (printf "orca: orca.version must be a release number such as 1.4.310, without a leading v (got %q)" (toString $o.version)) -}}
{{- end -}}
{{- if not (regexMatch "^[0-9a-f]{64}$" (toString $o.sha256)) -}}
{{- fail "orca: orca.sha256 must be the 64-character lowercase SHA-256 of orca-server-linux-x64.tar.gz for orca.version (the x64 line of that release's orca-server-sha256sums.txt)" -}}
{{- end -}}
{{- if not (kindIs "slice" $o.agents) -}}
{{- fail "orca: orca.agents must be a list (claude, codex, or [] for none)" -}}
{{- end -}}
{{- $seen := dict -}}
{{- range $o.agents -}}
{{- if not (has (toString .) (list "claude" "codex")) -}}
{{- fail (printf "orca: orca.agents may list only claude and codex (got %q)" (toString .)) -}}
{{- end -}}
{{- if hasKey $seen (toString .) -}}
{{- fail (printf "orca: orca.agents lists %s twice" (toString .)) -}}
{{- end -}}
{{- $_ := set $seen (toString .) true -}}
{{- end -}}
{{- $min := int (include "orca.millicores" .Values.resources.minCpu) -}}
{{- $max := int (include "orca.millicores" .Values.resources.maxCpu) -}}
{{- if or (le $min 0) (gt $max (mul $min 4)) -}}
{{- fail (printf "orca: resources.maxCpu (%v) may be at most 4 times resources.minCpu (%v) on this stateful workload" .Values.resources.maxCpu .Values.resources.minCpu) -}}
{{- end -}}
{{- if lt (int .Values.volumeset.capacity) 10 -}}
{{- fail (printf "orca: volumeset.capacity must be at least 10 GiB (got %v)" .Values.volumeset.capacity) -}}
{{- end -}}
{{- if and .Values.volumeset.autoscaling.enabled (lt (int .Values.volumeset.autoscaling.maxCapacity) (int .Values.volumeset.capacity)) -}}
{{- fail "orca: volumeset.autoscaling.maxCapacity must be at least volumeset.capacity" -}}
{{- end -}}
{{- if .Values.backup.enabled -}}
{{- $minute := index (splitList " " (trim (toString .Values.backup.schedule))) 0 -}}
{{- if not (regexMatch "^[0-5]?[0-9]$" $minute) -}}
{{- fail (printf "orca: backup.schedule %q runs more often than hourly; snapshots need a single fixed minute, such as \"0 3 * * *\"" (toString .Values.backup.schedule)) -}}
{{- end -}}
{{- end -}}
{{- $t := toString .Values.internalAccess.type -}}
{{- if not (has $t (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "orca: internalAccess.type must be one of none, same-gvc, same-org, workload-list (got %q)" $t) -}}
{{- end -}}
{{- if and (eq $t "workload-list") (not .Values.internalAccess.workloads) -}}
{{- fail "orca: internalAccess.workloads must list at least one workload link (//gvc/GVC_NAME/workload/WORKLOAD_NAME) when internalAccess.type is workload-list" -}}
{{- end -}}
{{- end }}

{{- define "orca.validateSandbox" -}}
{{- $s := .Values.workspaceSandbox -}}
{{- if $s.enabled -}}
{{- if not $s.gvc -}}
{{- fail "orca: workspaceSandbox.gvc is required when workspaceSandbox.enabled is true: the name of your org's sandbox GVC (cpln rest get /org/ORG_NAME/gvc/-sandbox prints it). See Per-workspace sandboxes in the README." -}}
{{- end -}}
{{- if not (regexMatch "^[a-z][a-z0-9-]*$" (toString $s.gvc)) -}}
{{- fail (printf "orca: workspaceSandbox.gvc %q must be a GVC name (lowercase letters, digits and dashes), not a link" (toString $s.gvc)) -}}
{{- end -}}
{{- if eq (toString $s.gvc) (toString .Values.global.cpln.gvc) -}}
{{- fail "orca: workspaceSandbox.gvc must be your org's sandbox GVC, not the GVC Orca is installed in: sandboxes run only in the sandbox GVC" -}}
{{- end -}}
{{- if and $s.identity (not (regexMatch "^[a-z][a-z0-9-]*[a-z0-9]$" (toString $s.identity))) -}}
{{- fail (printf "orca: workspaceSandbox.identity %q must be the name of an identity in the sandbox GVC (lowercase letters, digits and dashes), not a link" (toString $s.identity)) -}}
{{- end -}}
{{- $z := int $s.scaleToZeroDelay -}}
{{- if or (lt $z 30) (gt $z 3600) -}}
{{- fail (printf "orca: workspaceSandbox.scaleToZeroDelay must be between 30 and 3600 seconds (got %v)" $s.scaleToZeroDelay) -}}
{{- end -}}
{{- if lt (int $s.diskGb) 10 -}}
{{- fail (printf "orca: workspaceSandbox.diskGb must be at least 10 (got %v)" $s.diskGb) -}}
{{- end -}}
{{- if not (regexMatch "^[0-9]+(\\.[0-9]+)?m?$" (toString $s.cpu)) -}}
{{- fail (printf "orca: workspaceSandbox.cpu %q must be a CPU quantity, such as 2 or 1500m" (toString $s.cpu)) -}}
{{- end -}}
{{- if not (regexMatch "^[0-9]+(Mi|Gi)$" (toString $s.memory)) -}}
{{- fail (printf "orca: workspaceSandbox.memory %q must be a memory quantity in Mi or Gi, such as 4Gi" (toString $s.memory)) -}}
{{- end -}}
{{- end -}}
{{- end }}
