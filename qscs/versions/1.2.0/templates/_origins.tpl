{{/* The image accepts either ORIGIN or a first-boot [Origins] file, never both.
     Render only structured, validated values. Nothing here is a shell command. */}}
{{- define "qscs.originLines" -}}
{{- $seen := dict -}}
{{- $lines := list -}}
{{- $main := pick .Values "origin" "frontend" "upstream" -}}
{{- range $i, $site := prepend .Values.additionalOrigins $main -}}
  {{- if not (kindIs "map" $site) }}{{ fail "qscs: each additional origin must be an object" }}{{ end -}}
  {{- range $key, $_ := $site -}}
    {{- if not (has $key (list "frontend" "origin" "upstream" "allowPrivateBackend")) }}{{ fail (printf "qscs: unsupported additional origin setting %s" $key) }}{{ end -}}
  {{- end -}}
  {{- $host := get $site "frontend" -}}
  {{- if or (not (kindIs "string" $host)) (gt (len $host) 253) (not (regexMatch "^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?([.][a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?)+$" $host)) (hasKey $seen $host) -}}
    {{- fail "qscs: additionalOrigins requires a unique, explicit lowercase frontend hostname for every origin, including the first" -}}
  {{- end -}}
  {{- $_ := set $seen $host true -}}
  {{- include "qscs.checkAddress" $site.origin -}}
  {{- $upstream := default (trimSuffix "/" (regexReplaceAll "^https?://" $site.origin "")) $site.upstream -}}
  {{- if not (regexMatch "^(\\[[0-9A-Fa-f:]+\\]|[A-Za-z0-9.-]+)(:[0-9]{1,5})?$" $upstream) }}{{ fail "qscs: invalid upstream Host" }}{{ end -}}
  {{- include "qscs.checkAddress" $upstream -}}
  {{- $line := printf "%s = %s BackendHost=%s CorsAllowedOrigins=none" $host $site.origin $upstream -}}
  {{- if hasKey $site "allowPrivateBackend" -}}
    {{- if not (kindIs "bool" $site.allowPrivateBackend) }}{{ fail "qscs: additionalOrigins allowPrivateBackend must be boolean" }}{{ end -}}
    {{- $line = printf "%s AllowPrivateBackend=%t" $line $site.allowPrivateBackend -}}
  {{- end -}}
  {{- $lines = append $lines $line -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end }}
