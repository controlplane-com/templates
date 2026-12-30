{{/* Leave optional settings absent on upgrades that reuse older values. */}}
{{- define "qscs.identityEnv" -}}
{{- $v := .Values -}}
{{- $env := dict -}}
{{- range $key, $name := dict "enableMgmtApi" "QSCS_ENABLE_MGMT_API" "identityGate" "QSCS_IDENTITY_GATE" -}}
  {{- if and (hasKey $v $key) (not (kindIs "bool" (get $v $key))) -}}
    {{- fail (printf "qscs: %s must be true or false" $key) -}}
  {{- end -}}
  {{- if get $v $key }}{{ $_ := set $env $name "true" }}{{ end -}}
{{- end -}}
{{- if and $v.identityGate $v.instantAuth -}}
  {{- fail "qscs: choose either identityGate or instantAuth for the frontend" -}}
{{- end -}}
{{- if and (not $v.enableMgmtApi) (or $v.managementHost $v.customerDirectoryZone) -}}
  {{- fail "qscs: managementHost and customerDirectoryZone require enableMgmtApi" -}}
{{- end -}}
{{- if and (not $v.identityGate) (or $v.identityAuthUrl $v.trustedAuthOrigins $v.federatedIdentityAudiences) -}}
  {{- fail "qscs: identityAuthUrl and federation rules require identityGate" -}}
{{- end -}}

{{- $label := "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?" -}}
{{- $dns := printf "^%s([.]%s)+$" $label $label -}}
{{- range $key, $name := dict "managementHost" "QSCS_MANAGEMENT_HOST" "customerDirectoryZone" "QSCS_CUSTOMER_DIRECTORY_ZONE" -}}
  {{- $host := get $v $key -}}
  {{- if or (not (kindIs "string" $host)) (gt (len $host) 253) (and $host (not (regexMatch $dns $host))) -}}
    {{- fail (printf "qscs: %s must be a lowercase DNS hostname" $key) -}}
  {{- end -}}
  {{- if $host }}{{ $_ := set $env $name $host }}{{ end -}}
{{- end -}}
{{- if and $v.identityGate $v.customerDirectoryZone $v.frontend -}}
  {{- $frontend := trimSuffix "/" (regexReplaceAll "^https?://" (lower $v.frontend) "") -}}
  {{- if hasSuffix (print "." $v.customerDirectoryZone) (print "." $frontend) -}}
    {{- fail "qscs: the application Identity Gate frontend must be outside customerDirectoryZone" -}}
  {{- end -}}
{{- end -}}

{{- $url := get $v "identityAuthUrl" -}}
{{- $verifier := printf "^https://(?i:%s([.]%s)*)(:[0-9]{1,5})?(/[^[:space:]#]*)?$" $label $label -}}
{{- if or (not (kindIs "string" $url)) (gt (len $url) 2048) (and $url (not (regexMatch $verifier $url))) -}}
  {{- fail "qscs: identityAuthUrl must be an HTTPS verifier URL without credentials or a fragment" -}}
{{- end -}}
{{- if $url }}{{ $_ := set $env "QSCS_IDENTITY_AUTH_URL" $url }}{{ end -}}

{{/* QSCS validates the rule syntax and matches the local hostname at startup. */}}
{{- range $key, $name := dict "trustedAuthOrigins" "QSCS_TRUSTED_AUTH_ORIGINS" "federatedIdentityAudiences" "QSCS_FEDERATED_IDENTITY_AUDIENCES" -}}
  {{- $rules := get $v $key -}}
  {{- if and (hasKey $v $key) (or (not (kindIs "slice" $rules)) (gt (len $rules) 128)) -}}
    {{- fail (printf "qscs: %s must be an array of up to 128 rules" $key) -}}
  {{- end -}}
  {{- if $rules -}}
    {{- range $rules -}}
      {{- if or (not (kindIs "string" .)) (not (trim .)) (regexMatch "[\r\n]" .) -}}
        {{- fail (printf "qscs: %s entries must be nonempty single-line rule strings" $key) -}}
      {{- end -}}
    {{- end -}}
    {{- $_ := set $env $name (toJson $rules) -}}
  {{- end -}}
{{- end -}}
{{- range $name, $value := $env }}
- name: {{ $name }}
  value: {{ $value | quote }}
{{- end -}}
{{- end -}}
