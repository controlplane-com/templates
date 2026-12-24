{{/* Resource Naming */}}

{{/*
Paraph Workload Name
*/}}
{{- define "paraph.name" -}}
{{- printf "%s-paraph" .Release.Name }}
{{- end }}

{{/*
Paraph Volumeset Name
*/}}
{{- define "paraph.volume.name" -}}
{{- printf "%s-paraph-data" .Release.Name }}
{{- end }}

{{/*
Paraph Identity Name
*/}}
{{- define "paraph.identity.name" -}}
{{- printf "%s-paraph-identity" .Release.Name }}
{{- end }}

{{/*
Paraph Policy Name (reveal on the admin secret and the optional OIDC and SMTP secrets)
*/}}
{{- define "paraph.policy.name" -}}
{{- printf "%s-paraph-policy" .Release.Name }}
{{- end }}

{{/*
Name of the OIDC client secret, or empty: only a confidential client with OIDC on has one.
*/}}
{{- define "paraph.oidc.secretName" -}}
{{- if trim (toString (.Values.oidc.issuerUrl | default "")) -}}
{{- trim (toString (.Values.oidc.clientSecretName | default "")) -}}
{{- end -}}
{{- end }}

{{/*
Name of the SMTP login secret, or empty: only an authenticated relay with SMTP on has one.
*/}}
{{- define "paraph.smtp.secretName" -}}
{{- if trim (toString (.Values.smtp.host | default "")) -}}
{{- trim (toString (.Values.smtp.authSecretName | default "")) -}}
{{- end -}}
{{- end }}

{{/*
The one address Paraph serves documents at, when it is known at render time:
the custom domain, or privateUrl while public access is off. Empty for the
public default, where the start script derives it from CPLN_GLOBAL_ENDPOINT.
*/}}
{{- define "paraph.publicUrl" -}}
{{- if .Values.customDomain -}}
{{- printf "https://%s" .Values.customDomain -}}
{{- else if not .Values.publicAccess.enabled -}}
{{- trimSuffix "/" (trim (toString .Values.privateUrl)) -}}
{{- end -}}
{{- end }}

{{/*
Addresses whose X-Forwarded-For Paraph trusts. Not a values knob: it is a fact
of how the platform delivers requests, not something a user can know.
*/}}
{{- define "paraph.trustedProxies" -}}
127.0.0.6/32
{{- end }}

{{/*
Render a shell script into container args: the platform expands $(VAR) and
collapses $$ in args, so every $ is doubled and reaches the shell unchanged.
*/}}
{{- define "paraph.inlineScript" -}}
{{- . | replace "$" "$$" -}}
{{- end }}


{{/* Validation */}}

{{- define "paraph.validate" -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "paraph: internalAccess.type must be 'none', 'same-gvc', 'same-org', or 'workload-list', got '%v'" .Values.internalAccess.type) -}}
{{- end -}}
{{- if not (trim (toString ((.Values.admin).secretName | default ""))) -}}
{{- fail "paraph: admin.secretName must name a dictionary secret with the keys email and password. Paraph does not start without an admin login." -}}
{{- end -}}
{{- if lt (int .Values.volumeset.capacity) 10 -}}
{{- fail (printf "paraph: volumeset.capacity must be at least 10 (GiB, platform minimum), got '%v'" .Values.volumeset.capacity) -}}
{{- end -}}
{{- with .Values.customDomain -}}
{{- if not (regexMatch "^([a-z0-9]([a-z0-9-]*[a-z0-9])?\\.)+[a-z]{2,63}$" (toString .)) -}}
{{- fail (printf "paraph: customDomain %q must be a bare lowercase hostname such as docs.example.com, with no scheme, path or port" .) -}}
{{- end -}}
{{- end -}}
{{- if and .Values.customDomain (not .Values.publicAccess.enabled) -}}
{{- fail "paraph: customDomain requires publicAccess.enabled: the domain routes public traffic to Paraph" -}}
{{- end -}}
{{- if and (not .Values.publicAccess.enabled) (not (regexMatch "^https?://[^\\s/]+/?$" (toString (.Values.privateUrl | default "")))) -}}
{{- fail (printf "paraph: privateUrl %q must be an address such as http://localhost:8080: http:// or https://, a host and an optional port, with no path and no spaces" (toString (.Values.privateUrl | default ""))) -}}
{{- end -}}
{{- end }}

{{/*
OIDC is on when oidc.issuerUrl is set. Settings that would be silently ignored
with it off (an access rule that does not apply, a secret granted with nothing
reading it) are refused, and so is a list item holding a comma: Paraph reads
each list as one comma-separated value.
*/}}
{{- define "paraph.validateOidc" -}}
{{- $o := .Values.oidc -}}
{{- $issuer := trim (toString ($o.issuerUrl | default "")) -}}
{{- if $issuer -}}
{{- if not (regexMatch "^https?://[^\\s]+$" $issuer) -}}
{{- fail (printf "paraph: oidc.issuerUrl %q must start with http:// or https:// and hold no spaces" $issuer) -}}
{{- end -}}
{{- if not (trim (toString ($o.clientId | default ""))) -}}
{{- fail "paraph: oidc.clientId is required when oidc.issuerUrl is set" -}}
{{- end -}}
{{- else -}}
{{- if or (trim (toString ($o.clientId | default ""))) (trim (toString ($o.clientSecretName | default ""))) $o.allowedGroups $o.adminGroups $o.syncGroupsToTeams -}}
{{- fail "paraph: oidc.clientId, oidc.clientSecretName, oidc.allowedGroups, oidc.adminGroups and oidc.syncGroupsToTeams need oidc.issuerUrl. Without it OIDC is off and they would be ignored; set oidc.issuerUrl or clear them." -}}
{{- end -}}
{{- end -}}
{{- range $key := list "scopes" "allowedGroups" "adminGroups" -}}
{{- range (index $o $key | default list) -}}
{{- if or (contains "," (toString .)) (not (trim (toString .))) -}}
{{- fail (printf "paraph: oidc.%s entry %q must not be empty or contain a comma" $key (toString .)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
SMTP is on when smtp.host is set. Paraph checks the sender only when it sends,
so a display-name form ("Paraph <p@example.com>") would start healthy and then
fail every email; it is refused here instead.
*/}}
{{- define "paraph.validateSmtp" -}}
{{- $s := .Values.smtp -}}
{{- $host := trim (toString ($s.host | default "")) -}}
{{- $from := toString ($s.from | default "") -}}
{{- if and $host (not $from) -}}
{{- fail "paraph: smtp.from is required when smtp.host is set, e.g. paraph@example.com" -}}
{{- end -}}
{{- if and $from (not (regexMatch "^[!-;=?-~]+@[!-;=?-~]+$" $from)) -}}
{{- fail (printf "paraph: smtp.from %q must be the address only, such as paraph@example.com. A display name, angle brackets or spaces make every email fail." $from) -}}
{{- end -}}
{{- if not (has (toString $s.tlsMode) (list "starttls" "smtps" "none")) -}}
{{- fail (printf "paraph: smtp.tlsMode must be 'starttls', 'smtps', or 'none', got '%v'" $s.tlsMode) -}}
{{- end -}}
{{- if not (regexMatch "^[0-9]+$" (toString $s.port)) -}}
{{- fail (printf "paraph: smtp.port must be a number from 1 to 65535, got '%v'" $s.port) -}}
{{- end -}}
{{- if or (lt (int $s.port) 1) (gt (int $s.port) 65535) -}}
{{- fail (printf "paraph: smtp.port must be a number from 1 to 65535, got '%v'" $s.port) -}}
{{- end -}}
{{- if and (not $host) (trim (toString ($s.authSecretName | default ""))) -}}
{{- fail "paraph: smtp.authSecretName needs smtp.host. Without it email is off and the secret would be granted with nothing reading it; set smtp.host or clear smtp.authSecretName." -}}
{{- end -}}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "paraph.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "paraph: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}


{{/* Labeling */}}

{{/*
Common tags
*/}}
{{- define "paraph.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}
