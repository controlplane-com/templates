{{/* Resource Naming */}}

{{/*
MariaDB Workload Name
*/}}
{{- define "maria.name" -}}
{{- printf "%s-maria" .Release.Name }}
{{- end }}

{{/*
MariaDB Backup Workload Name
*/}}
{{- define "maria.backup.name" -}}
{{- printf "%s-maria-backup" .Release.Name }}
{{- end }}

{{/*
Restore Workload Name (not longer than the backup workload's, so a release name that fits today still fits)
*/}}
{{- define "maria.restore.name" -}}
{{- printf "%s-db-restore" .Release.Name }}
{{- end }}

{{/*
Dump volume set the chart creates for backup.provider volume
*/}}
{{- define "maria.dumps.volume.name" -}}
{{- printf "%s-maria-dumps" .Release.Name }}
{{- end }}

{{/*
Dump volume set the backup and restore jobs mount: an existing one, or the chart's
*/}}
{{- define "maria.dumps.mounted.name" -}}
{{- .Values.backup.volume.existingVolumeset | default (include "maria.dumps.volume.name" .) }}
{{- end }}

{{/*
Environment the backup and the restore job share: the database and the destination.
On a volume the dumps are in the folder named after the release's database workload.
*/}}
{{- define "maria.backup.env" -}}
{{- if eq .Values.backup.provider "aws" }}
- name: AWS_REGION
  value: {{ .Values.backup.aws.region | quote }}
- name: BACKUP_PROVIDER
  value: aws
- name: BACKUP_BUCKET
  value: {{ .Values.backup.aws.bucket | quote }}
- name: BACKUP_PREFIX
  value: {{ .Values.backup.aws.prefix | quote }}
{{- end }}
{{- if eq .Values.backup.provider "gcp" }}
- name: BACKUP_PROVIDER
  value: gcp
- name: BACKUP_BUCKET
  value: {{ .Values.backup.gcp.bucket | quote }}
- name: BACKUP_PREFIX
  value: {{ .Values.backup.gcp.prefix | quote }}
{{- end }}
{{- if eq .Values.backup.provider "volume" }}
- name: BACKUP_PROVIDER
  value: volume
- name: BACKUP_DIR
  value: /backup
- name: BACKUP_PREFIX
  value: {{ include "maria.name" . }}
{{- end }}
- name: MYSQL_DATABASE
  value: 'cpln://secret/{{ .Values.credentialsSecretName }}.database'
- name: MYSQL_HOST
  value: {{ include "maria.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local
- name: MYSQL_ROOT_PASSWORD
  value: 'cpln://secret/{{ .Values.rootPasswordSecretName }}.payload'
- name: MYSQL_PASSWORD
  value: 'cpln://secret/{{ .Values.credentialsSecretName }}.password'
- name: MYSQL_PORT
  value: '3306'
- name: MYSQL_USER
  value: 'cpln://secret/{{ .Values.credentialsSecretName }}.username'
{{- end }}

{{/*
MariaDB Admin Workload Name
*/}}
{{- define "maria.phpAdmin.name" -}}
{{- printf "%s-phpmyadmin" .Release.Name }}
{{- end }}

{{/*
MariaDB Identity Name
*/}}
{{- define "maria.identity.name" -}}
{{- printf "%s-maria-identity" .Release.Name }}
{{- end }}

{{/*
MariaDB Policy Name
*/}}
{{- define "maria.policy.name" -}}
{{- printf "%s-maria-policy" .Release.Name }}
{{- end }}

{{/*
MariaDB Volume Set Name
*/}}
{{- define "maria.volume.name" -}}
{{- printf "%s-maria-vs" .Release.Name }}
{{- end }}


{{/* Validation */}}

{{/*
Validate the prerequisite credential secrets. Both must be named, and both must
exist in the org BEFORE install — the chart never creates them.
*/}}
{{- define "maria.validateCredentials" -}}
{{- if not .Values.credentialsSecretName -}}
{{- fail "mariadb: credentialsSecretName is required — it names a `dictionary` secret holding the `username`, `password` and `database` keys, which must EXIST BEFORE INSTALL. Create it with: cpln secret create-dictionary --name my-mariadb-credentials --entry username=appuser --entry password='YOUR-STRONG-PASSWORD' --entry database=appdb" -}}
{{- end -}}
{{- if not .Values.rootPasswordSecretName -}}
{{- fail "mariadb: rootPasswordSecretName is required — it names an `opaque` secret (encoding: plain) holding the MariaDB root password, which must EXIST BEFORE INSTALL. Create it with: printf '%s' 'YOUR-STRONG-ROOT-PASSWORD' | cpln secret create-opaque --name my-mariadb-root-password --encoding plain -f -" -}}
{{- end -}}
{{- end }}

{{/*
Reject values keys removed in 1.4.0, so an upgrade that still sets them fails
loudly instead of silently ignoring a credential the user thought they had set.
*/}}
{{- define "maria.validateRemovedKeys" -}}
{{- if hasKey .Values "config" -}}
{{- fail "mariadb: the `config` block was removed in 1.4.0 — database credentials are no longer values. Create a `dictionary` secret with `username`, `password` and `database`, an `opaque` secret with the root password, and set `credentialsSecretName` and `rootPasswordSecretName` to their names. See Prerequisites in the README." -}}
{{- end -}}
{{- if hasKey .Values "enablePhpMyAdmin" -}}
{{- fail "mariadb: `enablePhpMyAdmin` was renamed in 1.4.0 — use `phpMyAdmin.enabled` instead. Note phpMyAdmin now defaults to OFF, and to internal-only access when enabled (`phpMyAdmin.publicAccess.enabled`)." -}}
{{- end -}}
{{- end }}

{{/*
Validate an internal-access block: the enum, and workload-list needing workloads.
*/}}
{{- define "maria.validateInternalAccess" -}}
{{- $access := .access -}}
{{- $path := .path -}}
{{- if not (has $access.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "mariadb: %s.type must be 'none', 'same-gvc', 'same-org' or 'workload-list', got '%s'" $path $access.type) -}}
{{- end -}}
{{- if and (eq $access.type "workload-list") (not $access.workloads) -}}
{{- fail (printf "mariadb: %s.workloads must list at least one workload link when %s.type is 'workload-list', e.g. //gvc/GVC_NAME/workload/WORKLOAD_NAME" $path $path) -}}
{{- end -}}
{{- end }}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be 'aws', 'gcp' or 'volume'
*/}}
{{- define "maria.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (has $provider (list "aws" "gcp" "volume")) -}}
    {{- fail "Invalid backup configuration: backup.provider must be set to 'aws', 'gcp' or 'volume'." -}}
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

{{- define "maria.isInteger" -}}
{{- if or (kindIs "int" .) (kindIs "int64" .) (and (kindIs "float64" .) (eq (float64 .) (floor .))) -}}true{{- end -}}
{{- end }}

{{/*
backup.provider volume: the dump volume set and the retention the backup job applies to it.
*/}}
{{- define "maria.validateVolumeBackup" -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "volume") -}}
  {{- $v := .Values.backup.volume -}}
  {{- $r := .Values.backup.retention -}}
  {{- if not $v.existingVolumeset -}}
  {{- if not (and (include "maria.isInteger" $v.capacity) (ge (int $v.capacity) 10)) -}}
    {{- fail "mariadb: backup.volume.capacity must be a whole number of GiB, at least 10." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $v.keepOnUninstall) -}}
    {{- fail "mariadb: backup.volume.keepOnUninstall must be true or false (unquoted)." -}}
  {{- end -}}
  {{- end -}}
  {{- if not (and (include "maria.isInteger" $r.keepDaily) (ge (int $r.keepDaily) 1)) -}}
    {{- fail "mariadb: backup.retention.keepDaily must be a whole number, at least 1." -}}
  {{- end -}}
  {{- if not (and (include "maria.isInteger" $r.keepWeekly) (ge (int $r.keepWeekly) 0)) -}}
    {{- fail "mariadb: backup.retention.keepWeekly must be a whole number, 0 or more." -}}
  {{- end -}}
  {{- if not (and (include "maria.isInteger" $r.maxAgeHours) (ge (int $r.maxAgeHours) 1)) -}}
    {{- fail "mariadb: backup.retention.maxAgeHours must be a whole number of hours, at least 1." -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
capacityAI is a switch on the database workload.
*/}}
{{- define "maria.validateCapacityAI" -}}
{{- if not (kindIs "bool" .Values.capacityAI) -}}
{{- fail "mariadb: capacityAI must be true or false (unquoted)." -}}
{{- end -}}
{{- end }}

{{/*
Everything above, in one call.
*/}}
{{- define "maria.validate" -}}
{{- include "maria.validateRemovedKeys" . -}}
{{- include "maria.validateCredentials" . -}}
{{- include "maria.validateInternalAccess" (dict "access" .Values.internalAccess "path" "internalAccess") -}}
{{- if .Values.phpMyAdmin.enabled -}}
{{- include "maria.validateInternalAccess" (dict "access" .Values.phpMyAdmin.internalAccess "path" "phpMyAdmin.internalAccess") -}}
{{- end -}}
{{- include "maria.validateBackupConfig" . -}}
{{- include "maria.validateVolumeBackup" . -}}
{{- include "maria.validateCapacityAI" . -}}
{{- end }}


{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "maria.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "maria.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{- define "maria.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "maria.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "mariadb: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
