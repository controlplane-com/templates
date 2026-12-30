{{/* Only set overrides that differ from the image defaults. Omission preserves
     upgrades from 1.0.x. A private-network exception can be explicitly revoked. */}}
{{- define "qscs.deliveryEnv" -}}
{{- $v := .Values -}}
{{- range $key := list "cookieDomainMapping" "redirectMapping" -}}
  {{- if and (hasKey $v $key) (not (kindIs "bool" (get $v $key))) -}}
    {{- fail (printf "qscs: %s must be true or false" $key) -}}
  {{- end -}}
{{- end -}}
{{- $private := get $v "allowPrivateBackend" | toString -}}
{{- if not (has $private (list "" "true" "false")) -}}
  {{- fail "qscs: allowPrivateBackend must be empty, true or false" -}}
{{- end -}}
{{- $limit := get $v "variantLimit" | toString -}}
{{- if not (hasKey $v "variantLimit") }}{{ $limit = "16" }}{{ end -}}
{{- if or (not (regexMatch "^[1-9][0-9]{0,2}$" $limit)) (gt (int $limit) 128) -}}
  {{- fail "qscs: variantLimit must be an integer between 1 and 128" -}}
{{- end -}}
{{- $settings := dict -}}
{{- if $private }}{{ $_ := set $settings "ALLOW_PRIVATE_BACKEND" $private }}{{ end -}}
{{- if ne $limit "16" }}{{ $_ := set $settings "VARIANT_LIMIT" $limit }}{{ end -}}
{{- if $v.cookieDomainMapping }}{{ $_ := set $settings "COOKIE_DOMAIN_MAPPING" "on" }}{{ end -}}
{{- if $v.redirectMapping }}{{ $_ := set $settings "REDIRECT_MAPPING" "on" }}{{ end -}}
{{- range $spec := list
  (list "deltaRegistry" "DELTA_REGISTRY" (list "auto" "force"))
  (list "headlessCookies" "HEADLESS_COOKIES" (list "off" "anonymous"))
  (list "trustedProxyHeaders" "TRUSTED_PROXY_HEADERS" (list "off" "http" "https")) -}}
  {{- $key := first $spec -}}
  {{- $options := last $spec -}}
  {{- if hasKey $v $key -}}
    {{- $value := get $v $key -}}
    {{- if not (has $value $options) }}{{ fail (printf "qscs: %s must be one of %s" $key (join ", " $options)) }}{{ end -}}
    {{- if ne $value (first $options) }}{{ $_ := set $settings (index $spec 1) $value }}{{ end -}}
  {{- end -}}
{{- end -}}
{{- range $name, $value := $settings }}
- name: QSCS_{{ $name }}
  value: {{ $value | quote }}
{{- end -}}
{{- end }}
