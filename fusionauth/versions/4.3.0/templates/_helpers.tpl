{{/* Resource Naming */}}

{{/*
Fusionauth Workload Name
*/}}
{{- define "fusionauth.name" -}}
{{- printf "%s-fusionauth" .Release.Name }}
{{- end }}

{{/*
Fusionauth Postgres Workload Name
*/}}
{{- define "fusionauth.postgres.name" -}}
{{- printf "%s-postgres" .Release.Name }}
{{- end }}

{{/*
Name of the bundled database's credential secret — a PREREQUISITE the user creates
(keys: username, password, database). The postgres subchart requires it by name,
so FusionAuth requires the same secret rather than building one from plaintext
values; both sides read it. 2.4.x created it from postgres.credentials.*.
*/}}
{{- define "fusionauth.secretPostgres.name" -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}

{{/*
Fusionauth Secret Startup Name
*/}}
{{- define "fusionauth.secretStartup.name" -}}
{{- printf "%s-fusionauth-startup" .Release.Name }}
{{- end }}

{{/*
Kickstart file secret (opaque, chart-created). Holds no credentials: the admin
login and the API key come in as env vars from the admin secret (#{ENV.X}).
*/}}
{{- define "fusionauth.secretKickstart.name" -}}
{{- printf "%s-fusionauth-kickstart" .Release.Name }}
{{- end }}

{{/*
Name of the admin secret — a PREREQUISITE the user creates (dictionary; keys:
email, password, apiKey). Kickstart creates the first administrator and API key
from it on first boot.
*/}}
{{- define "fusionauth.secretAdmin.name" -}}
{{- .Values.admin.secretName }}
{{- end }}

{{/*
Fusionauth Identity Name
*/}}
{{- define "fusionauth.identity.name" -}}
{{- printf "%s-fusionauth-identity" .Release.Name }}
{{- end }}

{{/*
Fusionauth Policy Name
*/}}
{{- define "fusionauth.policy.name" -}}
{{- printf "%s-fusionauth-policy" .Release.Name }}
{{- end }}


{{/* Validation */}}

{{/*
Keys removed in 2.5.0. An upgrader carrying a 2.4.x values file forward is told
exactly what to do instead of silently getting a default. There are deliberately
NO compatibility fallbacks — the version bump IS the migration path.
(The postgres subchart ignores postgres.credentials, so this guard is live.)
*/}}
{{- define "fusionauth.validateRemovedKeys" -}}
{{- if hasKey .Values.postgres "credentials" -}}
  {{- fail "postgres.credentials was removed in 2.5.0. The database credentials are now a prerequisite dictionary secret (keys: username, password, database) named by postgres.config.credentialsSecretName. Upgrading from 2.4.x: create it under a NEW name holding your EXISTING values, set postgres.config.credentialsSecretName to that name, and remove postgres.credentials — see \"Upgrading from 2.4.1\" in the README." -}}
{{- end -}}
{{- end }}


{{/*
The admin secret is required (4.0.0). Without it FusionAuth starts with no
administrator and serves its setup wizard to whoever reaches it first.
*/}}
{{- define "fusionauth.validateAdmin" -}}
{{- if not (.Values.admin).secretName -}}
  {{- fail "fusionauth: admin.secretName is required. It names the prerequisite dictionary secret (keys: email, password, apiKey) that FusionAuth Kickstart creates the first administrator and API key from; it must exist BEFORE install or upgrade. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}


{{/*
Refuse a FusionAuth image open to the account-takeover vulnerabilities fixed in FusionAuth 1.69.2 and 1.69.4
(4.3.0). Through 4.2.0 the chart ran controlplanecorporation/fusionauth (every tag is FusionAuth 1.60.2 or
older), and the Console wizard stores `image` in the release values, so an upgrade that reuses them would keep
it. Refused: any controlplanecorporation/fusionauth tag, and an official fusionauth/fusionauth-app tag older
than 1.69.4. Tags this cannot read as a version (latest, digests) and other registries are left to the user.
*/}}
{{- define "fusionauth.validateImage" -}}
{{- $image := trimPrefix "docker.io/" (.Values.image | default "" | toString) -}}
{{- if hasPrefix "controlplanecorporation/fusionauth:" $image -}}
  {{- fail (printf "fusionauth: image %s is FusionAuth 1.60.2 or older, which is open to account takeover (fixed in FusionAuth 1.69.2 and 1.69.4). Set image to fusionauth/fusionauth-app:1.72.0, or remove `image` from your values to use the chart default. See \"Upgrading from 4.2.0\" in the README." $image) -}}
{{- end -}}
{{- $prefix := "fusionauth/fusionauth-app:" -}}
{{- if hasPrefix $prefix $image -}}
{{- $ver := regexFind "^[0-9]+\\.[0-9]+\\.[0-9]+" (trimPrefix $prefix $image) -}}
{{- if and $ver (semverCompare "<1.69.4" $ver) -}}
  {{- fail (printf "fusionauth: image %s is open to account takeover (fixed in FusionAuth 1.69.2 and 1.69.4). Set image to fusionauth/fusionauth-app:1.72.0, or remove `image` from your values to use the chart default." $image) -}}
{{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "fusionauth.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "fusionauth.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{- define "fusionauth.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}
