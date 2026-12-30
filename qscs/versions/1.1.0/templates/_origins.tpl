{{/* The image accepts either ORIGIN or a first-boot [Origins] file, never both.
     Render only structured, validated values. Nothing here is a shell command. */}}
{{- define "qscs.checkAddress" -}}
{{- $authority := "(\\[[0-9A-Fa-f:]+\\]|[A-Za-z0-9.-]+)(:[0-9]{1,5})?" -}}
{{- if or (not (kindIs "string" .)) (gt (len .) 255) (not (regexMatch (printf "^(https?://%s/?|%s)$" $authority $authority) .)) -}}
{{- fail "qscs: origin must be an http(s) URL or a bare hostname/IP with an optional port, without credentials, path, query or fragment — e.g. https://origin.example.com or 203.0.113.110:80" -}}
{{- end -}}
{{- $endpoint := trimSuffix "/" (regexReplaceAll "^https?://" . "") -}}
{{- with regexFind ":[0-9]+$" $endpoint -}}
  {{- $port := int (trimPrefix ":" .) -}}
  {{- if or (lt $port 1) (gt $port 65535) }}{{ fail "qscs: backend port must be 1–65535" }}{{ end -}}
{{- end -}}
{{- $host := regexReplaceAll ":[0-9]+$" $endpoint "" -}}
{{- if and (not (hasPrefix "[" $host)) (or (gt (len $host) 253) (not (regexMatch "^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?([.][A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*[.]?$" $host))) -}}
{{- fail "qscs: invalid backend hostname" -}}
{{- end -}}
{{- end }}

{{- define "qscs.originLines" -}}
{{- $seen := dict -}}
{{- $lines := list -}}
{{- $main := pick .Values "origin" "frontend" "upstream" -}}
{{- range $i, $site := prepend .Values.additionalOrigins $main -}}
  {{- if not (kindIs "map" $site) }}{{ fail "qscs: each additional origin must be an object" }}{{ end -}}
  {{- range $key, $_ := $site -}}
    {{- if not (has $key (list "frontend" "origin" "upstream" "allowPrivateBackend" "browserNavigation")) }}{{ fail (printf "qscs: unsupported additional origin setting %s" $key) }}{{ end -}}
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
  {{- if hasKey $site "browserNavigation" -}}
    {{- if not (kindIs "bool" $site.browserNavigation) }}{{ fail "qscs: additionalOrigins browserNavigation must be boolean" }}{{ end -}}
    {{- $line = printf "%s BrowserNavigation=%t" $line $site.browserNavigation -}}
  {{- end -}}
  {{- $lines = append $lines $line -}}
{{- end -}}
{{- join "\n" $lines -}}
{{- end }}
