{{/* Only the issuer installs the plan. Resolve location/ordinal against this release's nodes. */}}
{{- define "qscs.routeEnv" -}}
{{- $v := .Values -}}
{{- if and (hasKey $v "fallbackReplica") (not (kindIs "string" $v.fallbackReplica)) -}}
  {{- fail "qscs: fallbackReplica must be a location/ordinal string" -}}
{{- end -}}
{{- if and (hasKey $v "originRoutes") (not (kindIs "slice" $v.originRoutes)) -}}
  {{- fail "qscs: originRoutes must be a list" -}}
{{- end -}}
{{- if or $v.fallbackReplica $v.originRoutes -}}
  {{- $replicas := dict -}}
  {{- range $location, $count := include "qscs.replicasByLocation" . | fromJson -}}
    {{- range $ordinal := until (int $count) -}}
      {{- $_ := set $replicas (printf "%s/%d" $location $ordinal) (printf "%s/%s-%d" $location (include "qscs.name" $) $ordinal) -}}
    {{- end -}}
  {{- end -}}
  {{- $env := list -}}
  {{- $standby := not (empty $v.fallbackReplica) -}}
  {{- with $v.fallbackReplica -}}
    {{- if or (not (hasKey $replicas .)) (eq . (printf "%s/0" $v.initialLocation)) -}}
      {{- fail "qscs: fallbackReplica must name an existing location/ordinal other than the initial node" -}}
    {{- end -}}
    {{- $env = append $env (printf "- name: QSCS_FALLBACK_REPLICA\n  value: %s" (get $replicas . | quote)) -}}
  {{- end -}}

  {{- if and $v.originRoutes (not $v.frontend) -}}
    {{- fail "qscs: originRoutes requires an explicit frontend" -}}
  {{- end -}}
  {{- $hosts := dict (lower (default "" $v.frontend)) true -}}
  {{- range $v.additionalOrigins -}}
    {{- $_ := set $hosts (lower .frontend) true -}}
  {{- end -}}
  {{- if or (gt (len (default (list) $v.originRoutes)) 64) (and $v.fallbackReplica (gt (len $hosts) 64)) -}}
    {{- fail "qscs: startup routing supports at most 64 origins including default fallback routes" -}}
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
      {{- else if not (has $key (list "origin" "primary" "fallback" "fallback_backend" "fallback_host" "healthcheck_uri")) -}}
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

    {{- with $row.fallback_backend -}}
      {{- if not $row.fallback -}}{{- fail (printf "%s.fallback_backend requires fallback" $where) -}}{{- end -}}
      {{- include "qscs.checkAddress" . -}}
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
    {{- fail "qscs: automatic fallback requires at least three nodes" -}}
  {{- end -}}

  {{- if $routes -}}
    {{- $json := mustToJson $routes -}}
    {{- if gt (len $json) 65536 -}}{{- fail "qscs: originRoutes exceeds 64 KiB after replica expansion" -}}{{- end -}}
    {{- $env = append $env (printf "- name: QSCS_ORIGIN_ROUTES\n  value: %s" (quote $json)) -}}
  {{- end -}}
  {{- join "\n" $env -}}
{{- end -}}
{{- end -}}
