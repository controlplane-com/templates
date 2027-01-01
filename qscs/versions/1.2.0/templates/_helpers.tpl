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

{{- define "qscs.validate" -}}
{{/* Upgrades reusing 1.0.x values can omit the enrollment and InstantAuth keys. Reject quoted booleans. */}}
{{- range $key := list "localEnrollment" "instantAuth" "identityGate" "browserNavigation" "telemetryEnabled" -}}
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
{{- if and (or .Values.additionalOrigins .Values.originRoutes) (not .Values.localEnrollment) -}}
{{- fail "qscs: startup routing and additional origins require fresh local enrollment" -}}
{{- end -}}
{{- if and .Values.additionalOrigins (or .Values.instantAuth .Values.identityGate) -}}
{{- fail "qscs: sign-in protects one frontend only. Do not combine additionalOrigins with instantAuth or identityGate" -}}
{{- end -}}
{{- if and .Values.instantAuth .Values.identityGate -}}
{{- fail "qscs: choose either instantAuth or identityGate" -}}
{{- end -}}
{{- $url := get .Values "identityAuthUrl" -}}
{{- if or (not (kindIs "string" $url)) (gt (len $url) 2048) -}}
{{- fail "qscs: identityAuthUrl must be a string of up to 2048 characters" -}}
{{- end -}}
{{- if .Values.identityGate -}}
{{- if not (regexMatch `^(https://[A-Za-z0-9.-]+|http://(localhost|127[.]0[.]0[.]1))(:[0-9]{1,5})?(/[^[:space:]#]*)?$` $url) -}}
{{- fail "qscs: identityGate requires identityAuthUrl, an HTTPS verifier URL without credentials or fragment (HTTP only for loopback)" -}}
{{- end -}}
{{- include "qscs.checkAddress" (regexFind `^https?://[^/]+` $url) -}}
{{- else if $url -}}
{{- fail "qscs: identityAuthUrl requires identityGate" -}}
{{- end -}}
{{- $private := get .Values "allowPrivateBackend" -}}
{{- if not (or (kindIs "bool" $private) (and (kindIs "string" $private) (eq $private ""))) -}}
{{- fail "qscs: allowPrivateBackend must be empty, true or false" -}}
{{- end -}}
{{/* An older image would silently ignore the requested enrollment or sign-in policy. A mirror of the pinned digest is allowed. */}}
{{- if and (or .Values.localEnrollment .Values.instantAuth .Values.identityGate (kindIs "bool" $private)) (not (hasSuffix "@sha256:3626fbf1d26ddbab210c522660d3503fc89bdf3e088f5647a41c1a18008f8f9b" (.Values.image | toString))) -}}
{{- fail "qscs: local enrollment, sign-in and private backend settings need the chart's pinned image digest (a registry mirror of the same digest is fine)" -}}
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

{{/* The image accepts either ORIGIN or a first-boot [Origins] file, never both.
     Render only structured, validated values. Nothing here is a shell command. */}}
{{- define "qscs.originLines" -}}
{{- $seen := dict -}}
{{- $lines := list -}}
{{- $main := pick .Values "origin" "frontend" "upstream" -}}
{{- if kindIs "bool" .Values.allowPrivateBackend -}}
  {{- $_ := set $main "allowPrivateBackend" .Values.allowPrivateBackend -}}
{{- end -}}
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

{{/* Only the issuer installs the plan. Resolve location/ordinal against this release's nodes. */}}
{{- define "qscs.routeEnv" -}}
{{- $v := .Values -}}
{{- if and (hasKey $v "originRoutes") (not (kindIs "slice" $v.originRoutes)) -}}
  {{- fail "qscs: originRoutes must be a list" -}}
{{- end -}}
{{- if $v.originRoutes -}}
  {{- $replicas := dict -}}
  {{- range $location, $count := include "qscs.replicasByLocation" . | fromJson -}}
    {{- range $ordinal := until (int $count) -}}
      {{- $_ := set $replicas (printf "%s/%d" $location $ordinal) (printf "%s/%s-%d" $location (include "qscs.name" $) $ordinal) -}}
    {{- end -}}
  {{- end -}}
  {{- $standby := false -}}
  {{- if not $v.frontend -}}
    {{- fail "qscs: originRoutes requires an explicit frontend" -}}
  {{- end -}}
  {{- $hosts := dict (lower (default "" $v.frontend)) true -}}
  {{- range $v.additionalOrigins -}}
    {{- $_ := set $hosts (lower .frontend) true -}}
  {{- end -}}
  {{- if gt (len $v.originRoutes) 64 -}}
    {{- fail "qscs: startup routing supports at most 64 origins" -}}
  {{- end -}}

  {{- $seen := dict -}}
  {{- $routes := list -}}
  {{- range $i, $row := $v.originRoutes -}}
    {{- $where := printf "qscs: originRoutes[%d]" $i -}}
    {{- if not (kindIs "map" $row) -}}{{- fail (printf "%s must be an object" $where) -}}{{- end -}}
    {{- $route := deepCopy $row -}}
    {{- range $key, $value := $row -}}
      {{- if eq $key "expected_status" -}}
        {{- if not (regexMatch "^[2-5][0-9]{2}$" (mustToJson $value)) -}}
          {{- fail (printf "%s.expected_status must be an integer from 200 to 599" $where) -}}
        {{- end -}}
      {{- else if not (has $key (list "origin" "primary" "fallback" "fallback_backend" "fallback_host" "failover_policy" "healthcheck_uri")) -}}
        {{- fail (printf "%s has unknown field %s" $where $key) -}}
      {{- else if or (not (kindIs "string" $value)) (empty $value) -}}
        {{- fail (printf "%s.%s must be a nonempty string" $where $key) -}}
      {{- end -}}
    {{- end -}}

    {{- $host := lower (required (printf "%s.origin is required" $where) $row.origin) -}}
    {{- if or (not (hasKey $hosts $host)) (hasKey $seen $host) -}}
      {{- fail (printf "%s.origin must name a configured frontend exactly once" $where) -}}
    {{- end -}}
    {{- $_ := set $seen $host true -}}
    {{- $_ := set $route "origin" $host -}}
    {{- if and (or $v.instantAuth $v.identityGate) (not $row.fallback) -}}
      {{- fail (printf "%s requires a fallback when instantAuth or identityGate is enabled" $where) -}}
    {{- end -}}
    {{- if and $row.fallback (eq $row.primary $row.fallback) -}}
      {{- fail (printf "%s.primary and fallback must be different nodes" $where) -}}
    {{- end -}}
    {{- range $key := list "primary" "fallback" -}}
      {{- if or (eq $key "primary") $row.fallback -}}
        {{- $selector := get $row $key -}}
        {{- if not (hasKey $replicas $selector) -}}
          {{- fail (printf "%s.%s must name an existing location/ordinal" $where $key) -}}
        {{- end -}}
        {{- $_ := set $route $key (get $replicas $selector) -}}
      {{- end -}}
    {{- end -}}
    {{- if $row.fallback -}}{{- $standby = true -}}{{- end -}}

    {{- with $row.failover_policy -}}
      {{- if not $row.fallback -}}{{- fail (printf "%s.failover_policy requires fallback" $where) -}}{{- end -}}
      {{- if not (has . (list "automatic" "fenced" "manual")) -}}
        {{- fail (printf "%s.failover_policy must be automatic, fenced or manual" $where) -}}
      {{- end -}}
    {{- end -}}
    {{- with $row.fallback_backend -}}
      {{- if not $row.fallback -}}{{- fail (printf "%s.fallback_backend requires fallback" $where) -}}{{- end -}}
      {{- include "qscs.checkAddress" . -}}
      {{- /* Internal mesh HTTP routing needs the destination authority, including a custom port. */ -}}
      {{- $authority := trimSuffix "/" (regexReplaceAll "(?i)^https?://" . "") -}}
      {{- if and (not $row.fallback_host) (regexMatch "(?i)[.]cpln[.]local(:[0-9]+)?$" $authority) -}}
        {{- $_ := set $route "fallback_host" $authority -}}
      {{- end -}}
    {{- end -}}
    {{- with $row.fallback_host -}}
      {{- if or (not $row.fallback_backend) (contains "/" .) -}}
        {{- fail (printf "%s.fallback_host requires fallback_backend and a host without scheme or path" $where) -}}
      {{- end -}}
      {{- include "qscs.checkAddress" . -}}
    {{- end -}}
    {{- with $row.healthcheck_uri -}}
      {{- /* Match the daemon's GET path grammar, including exclusions for escaped delimiters. */ -}}
      {{- if or (gt (len .) 256) (not (regexMatch `(?i)^/([a-z0-9/._!$&'()+:=@~-]|%[0-9a-f]{2})*$` .)) (regexMatch `(?i)//|/\.{1,2}(/|$)|%([0189a-f].|2[035ef]|3[bf]|5c|7f)` .) -}}
        {{- fail (printf "%s.healthcheck_uri must be an absolute read-only GET path of up to 256 characters without query or fragment" $where) -}}
      {{- end -}}
    {{- end -}}
    {{- $routes = append $routes $route -}}
  {{- end -}}

  {{- if and $standby (lt (len $replicas) 3) -}}
    {{- fail "qscs: fallback requires at least three nodes" -}}
  {{- end -}}

  {{- $json := mustToJson $routes -}}
  {{- if gt (len $json) 65536 -}}{{- fail "qscs: originRoutes exceeds 64 KiB after replica expansion" -}}{{- end -}}
  {{- printf "- name: QSCS_ORIGIN_ROUTES\n  value: %s" (quote $json) -}}
{{- end -}}
{{- end -}}
