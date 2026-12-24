{{/* Resource Naming */}}

{{/*
Postgis Workload Name
*/}}
{{- define "postgis.name" -}}
{{- printf "%s-postgis" .Release.Name }}
{{- end }}

{{/*
Postgis Backup Workload Name
*/}}
{{- define "postgis.backup.name" -}}
{{- printf "%s-postgis-backup" .Release.Name }}
{{- end }}

{{/*
Postgis Secret Database Config Name
*/}}
{{- define "postgis.secretDatabase.name" -}}
{{- printf "%s-postgis-config" .Release.Name }}
{{- end }}

{{/*
Postgis Identity Name
*/}}
{{- define "postgis.identity.name" -}}
{{- printf "%s-postgis-identity" .Release.Name }}
{{- end }}

{{/*
Postgis Policy Name
*/}}
{{- define "postgis.policy.name" -}}
{{- printf "%s-postgis-policy" .Release.Name }}
{{- end }}

{{/*
Postgis Volume Set Name
*/}}
{{- define "postgis.volume.name" -}}
{{- printf "%s-postgis-vs" .Release.Name }}
{{- end }}


{{/* Validation */}}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be set to 'aws' or 'gcp'
*/}}
{{- define "postgis.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (or (eq $provider "aws") (eq $provider "gcp")) -}}
    {{- fail "Invalid backup configuration: backup.provider must be set to 'aws' or 'gcp'." -}}
  {{- end -}}
  {{- if eq $provider "aws" -}}
    {{- if not .Values.backup.aws.bucket -}}
      {{- fail "All fields are required for AWS backup. Missing: backup.aws.bucket" -}}
    {{- end -}}
    {{- if not .Values.backup.aws.region -}}
      {{- fail "All fields are required for AWS backup. Missing: backup.aws.region" -}}
    {{- end -}}
    {{- if not .Values.backup.aws.cloudAccountName -}}
      {{- fail "All fields are required for AWS backup. Missing: backup.aws.cloudAccountName" -}}
    {{- end -}}
    {{- if not .Values.backup.aws.policyName -}}
      {{- fail "All fields are required for AWS backup. Missing: backup.aws.policyName" -}}
    {{- end -}}
  {{- end -}}
  {{- if eq $provider "gcp" -}}
    {{- if not .Values.backup.gcp.bucket -}}
      {{- fail "All fields are required for GCP backup. Missing: backup.gcp.bucket" -}}
    {{- end -}}
    {{- if not .Values.backup.gcp.cloudAccountName -}}
      {{- fail "All fields are required for GCP backup. Missing: backup.gcp.cloudAccountName" -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "postgis.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "postgis.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{- define "postgis.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}

{{/* Validation — runs from every resource template, so a bad value fails before anything is applied. */}}
{{- define "postgis.validate" -}}
{{- if or (hasKey .Values.config "username") (hasKey .Values.config "password") -}}
{{- fail "postgis: config.username and config.password were REMOVED — they are now a `dictionary` secret you create, named by config.credentialsSecretName, holding the keys `username`, `password` and `database`. Delete them from your values. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.config.credentialsSecretName -}}
{{- fail "postgis: config.credentialsSecretName is required — it names the `dictionary` secret holding `username`, `password` and `database`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- include "postgis.validateMajorUpgrade" . -}}
{{- end -}}

{{/*
majorUpgrade swaps the server onto majorUpgrade.image and installs PostGIS at
the series of image, so both must be usable while it is on.
*/}}
{{- define "postgis.validateMajorUpgrade" -}}
{{- if .Values.majorUpgrade.enabled -}}
{{- if not .Values.majorUpgrade.image -}}
{{- fail "majorUpgrade.image is required when majorUpgrade.enabled is true: the pgautoupgrade image that converts the data in place, e.g. pgautoupgrade/pgautoupgrade:19.0-trixie (README, \"Upgrading from 1.x\")." -}}
{{- end -}}
{{- if not (include "postgis.imageExtVersion" .) -}}
{{- fail (printf "majorUpgrade needs the PostGIS series from image, but %q has none in its tag. Set image to the release you move to, e.g. postgis/postgis:19-3.7 (README, \"Upgrading from 1.x\")." (toString .Values.image)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "postgis.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "postgis: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
