{{/* Resource Naming */}}

{{/*
Postgres Workload Name
*/}}
{{- define "postgres.name" -}}
{{- printf "%s-postgres" .Release.Name }}
{{- end }}

{{/*
Postgres Backup Workload Name
*/}}
{{- define "postgres.backup.name" -}}
{{- printf "%s-postgres-backup" .Release.Name }}
{{- end }}

{{/*
Postgres Identity Name
*/}}
{{- define "postgres.identity.name" -}}
{{- printf "%s-pg-identity" .Release.Name }}
{{- end }}

{{/*
Postgres Policy Name
*/}}
{{- define "postgres.policy.name" -}}
{{- printf "%s-pg-policy" .Release.Name }}
{{- end }}

{{/*
Backup MinIO credential reveal: its own policy, created when backups are turned on (see policy.yaml)
*/}}
{{- define "postgres.backup.reveal.policy.name" -}}
{{- printf "%s-pg-backup-reveal" .Release.Name }}
{{- end }}

{{/*
Postgres Volume Set Name
*/}}
{{- define "postgres.volume.name" -}}
{{- printf "%s-pg-vs" .Release.Name }}
{{- end }}

{{/*
Backup retention cleanup: workload, identity and policy names
*/}}
{{- define "postgres.cleanup.name" -}}
{{- printf "%s-postgres-backup-cleanup" .Release.Name }}
{{- end }}

{{- define "postgres.cleanup.identity.name" -}}
{{- printf "%s-pg-cleanup-identity" .Release.Name }}
{{- end }}

{{- define "postgres.cleanup.policy.name" -}}
{{- printf "%s-pg-cleanup-policy" .Release.Name }}
{{- end }}

{{/*
Restore job, the dump volume set, and the volume set the backup and restore jobs mount
*/}}
{{- define "postgres.restore.name" -}}
{{- printf "%s-postgres-restore" .Release.Name }}
{{- end }}

{{- define "postgres.dumps.volume.name" -}}
{{- printf "%s-postgres-dumps" .Release.Name }}
{{- end }}

{{- define "postgres.dumps.mounted.name" -}}
{{- .Values.backup.volume.existingVolumeset | default (include "postgres.dumps.volume.name" .) }}
{{- end }}

{{/*
Provider settings shared by the backup and the restore job
*/}}
{{- define "postgres.backup.providerEnv" -}}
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
{{- if eq .Values.backup.provider "minio" }}
- name: BACKUP_PROVIDER
  value: minio
- name: BACKUP_BUCKET
  value: {{ .Values.backup.minio.bucket | quote }}
- name: BACKUP_PREFIX
  value: {{ .Values.backup.minio.prefix | quote }}
- name: MINIO_ENDPOINT
  value: {{ .Values.backup.minio.endpoint | quote }}
- name: MINIO_ACCESS_KEY
  value: 'cpln://secret/{{ .Values.backup.minio.credentialsSecretName }}.accessKey'
- name: MINIO_SECRET_KEY
  value: 'cpln://secret/{{ .Values.backup.minio.credentialsSecretName }}.secretKey'
{{- end }}
{{- if eq .Values.backup.provider "volume" }}
- name: BACKUP_DIR
  value: /backup
- name: BACKUP_PREFIX
  value: {{ include "postgres.name" . }}
- name: BACKUP_PROVIDER
  value: volume
{{- end }}
- name: PG_HOST
  value: {{ include "postgres.backup.source" . }}
- name: PG_PASSWORD
  value: 'cpln://secret/{{ .Values.config.credentialsSecretName }}.password'
- name: PG_PORT
  value: '5432'
- name: PG_USER
  value: 'cpln://secret/{{ .Values.config.credentialsSecretName }}.username'
{{- end }}

{{/*
The address the backup job dumps from. The backup records it in each manifest as `source`,
and the cleanup counts only manifests with the same source.
*/}}
{{- define "postgres.backup.source" -}}
{{- printf "%s.%s.cpln.local" (include "postgres.name" .) .Values.global.cpln.gvc }}
{{- end }}

{{/*
PgBouncer Workload Name
*/}}
{{- define "postgres.pgbouncer.name" -}}
{{- printf "%s-pgbouncer" .Release.Name }}
{{- end }}


{{/* Validation */}}

{{/*
Top-level validation - included by every rendered resource
*/}}
{{- define "pg.validate" -}}
{{- include "pg.validateCredentials" . -}}
{{- include "pg.validateBackupConfig" . -}}
{{- include "pg.validateRetention" . -}}
{{- include "pg.validateVolumeBackup" . -}}
{{- include "pg.validateCapacityAI" . -}}
{{- include "pg.validateMajorUpgrade" . -}}
{{- end }}

{{/*
majorUpgrade swaps the server onto majorUpgrade.image; it must name one.
*/}}
{{- define "pg.validateMajorUpgrade" -}}
{{- if and .Values.majorUpgrade.enabled (not .Values.majorUpgrade.image) -}}
  {{- fail "majorUpgrade.image is required when majorUpgrade.enabled is true: the pgautoupgrade image that converts the data in place, e.g. pgautoupgrade/pgautoupgrade:19.0-trixie (README, \"Upgrading from 3.x\")." -}}
{{- end -}}
{{- if and .Values.majorUpgrade.enabled (include "pg.isPgvectorImage" .) (not (include "pg.pgvectorVersion" .)) -}}
  {{- fail (printf "majorUpgrade on a pgvector image needs the pgvector version from image, but %q has no version tag. Set image to the release you move to, e.g. pgvector/pgvector:0.8.7-pg19." (toString .Values.image)) -}}
{{- end -}}
{{- end }}

{{/*
Validate database credentials - they are a user-created prerequisite secret as of
3.4.0, never values. The three removed keys are named explicitly so an install
carrying the old values fails at render with the replacement rather than quietly
ignoring the credentials it was given.
*/}}
{{- define "pg.validateCredentials" -}}
{{- if hasKey .Values.config "username" -}}
  {{- fail "config.username was REMOVED in postgres 3.4.0. Database credentials are no longer values: create a `dictionary` secret holding the keys `username`, `password` and `database`, and set config.credentialsSecretName to its name. See Prerequisites in the README. If this chart is BUNDLED inside another template (umami, grafana, keycloak and others), do NOT create a secret yourself — that template creates it for you; set its own database values instead and see ITS README." -}}
{{- end -}}
{{- if hasKey .Values.config "password" -}}
  {{- fail "config.password was REMOVED in postgres 3.4.0. Database credentials are no longer values: create a `dictionary` secret holding the keys `username`, `password` and `database`, and set config.credentialsSecretName to its name. See Prerequisites in the README. If this chart is BUNDLED inside another template (umami, grafana, keycloak and others), do NOT create a secret yourself — that template creates it for you; set its own database values instead and see ITS README." -}}
{{- end -}}
{{- if hasKey .Values.config "database" -}}
  {{- fail "config.database was REMOVED in postgres 3.4.0. Database credentials are no longer values: create a `dictionary` secret holding the keys `username`, `password` and `database`, and set config.credentialsSecretName to its name. See Prerequisites in the README. If this chart is BUNDLED inside another template (umami, grafana, keycloak and others), do NOT create a secret yourself — that template creates it for you; set its own database values instead and see ITS README." -}}
{{- end -}}
{{- if not .Values.config.credentialsSecretName -}}
  {{- fail "config.credentialsSecretName is required — it names the `dictionary` secret holding the `username`, `password` and `database` keys. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- end }}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be set to 'aws', 'gcp', 'minio', or 'volume'
*/}}
{{- define "pg.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (or (eq $provider "aws") (eq $provider "gcp") (eq $provider "minio") (eq $provider "volume")) -}}
    {{- fail "Invalid backup configuration: backup.provider must be set to 'aws', 'gcp', 'minio', or 'volume'." -}}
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
  {{- if eq $provider "minio" -}}
    {{- if not .Values.backup.minio.endpoint -}}
      {{- fail "All fields are required for MinIO backup. Missing: backup.minio.endpoint" -}}
    {{- end -}}
    {{- if not .Values.backup.minio.bucket -}}
      {{- fail "All fields are required for MinIO backup. Missing: backup.minio.bucket" -}}
    {{- end -}}
    {{- if or (hasKey .Values.backup.minio "accessKey") (hasKey .Values.backup.minio "secretKey") -}}
      {{- fail "backup.minio.accessKey and backup.minio.secretKey were REMOVED in postgres 3.4.0. Create a `dictionary` secret holding the keys `accessKey` and `secretKey`, and set backup.minio.credentialsSecretName to its name. See Storage setup in the README." -}}
    {{- end -}}
    {{- if not .Values.backup.minio.credentialsSecretName -}}
      {{- fail "backup.minio.credentialsSecretName is required when backup.provider is 'minio' — it names the `dictionary` secret holding the `accessKey` and `secretKey` keys. Create that secret BEFORE installing; see Storage setup in the README." -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
Validate the backup retention cleanup - only when backups AND retention are on. The cleanup
deletes backups, so every value that decides what it deletes is checked here rather than
trusted: a string "false" must not silently mean "delete", an empty prefix would list the
whole bucket, and the cleanup must never share the backup job's credential.
*/}}
{{- define "pg.isInteger" -}}
{{- if or (kindIs "int" .) (kindIs "int64" .) (and (kindIs "float64" .) (eq (float64 .) (floor .))) -}}true{{- end -}}
{{- end }}

{{- define "pg.validateRetention" -}}
{{- if and .Values.backup.enabled .Values.backup.retention.enabled -}}
  {{- $r := .Values.backup.retention -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if eq $provider "gcp" -}}
    {{- fail "backup.retention is not available with backup.provider 'gcp' yet: Control Plane cannot grant the cleanup a delete-only GCS role. Set backup.retention.enabled to false, and expire old backups with a bucket lifecycle rule (README, Backup retention)." -}}
  {{- end -}}
  {{- if not (and (include "pg.isInteger" $r.keepDaily) (ge (int $r.keepDaily) 1)) -}}
    {{- fail "backup.retention.keepDaily must be a whole number of at least 1." -}}
  {{- end -}}
  {{- if not (and (include "pg.isInteger" $r.keepWeekly) (ge (int $r.keepWeekly) 0)) -}}
    {{- fail "backup.retention.keepWeekly must be a whole number of at least 0." -}}
  {{- end -}}
  {{- if not (and (include "pg.isInteger" $r.maxAgeHours) (ge (int $r.maxAgeHours) 1)) -}}
    {{- fail "backup.retention.maxAgeHours must be a whole number of at least 1." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $r.dryRun) -}}
    {{- fail "backup.retention.dryRun must be true or false (unquoted): a quoted \"false\" is refused so that a typo can never turn deleting on." -}}
  {{- end -}}
  {{- if not (regexMatch "^[^ ]+( +[^ ]+){4}$" (trim (toString ($r.schedule | default "")))) -}}
    {{- fail "backup.retention.schedule must be a 5-field cron expression in UTC, e.g. \"0 8 * * *\"." -}}
  {{- end -}}
  {{- $prefix := "" -}}
  {{- if eq $provider "aws" -}}{{- $prefix = .Values.backup.aws.prefix -}}{{- end -}}
  {{- if eq $provider "minio" -}}{{- $prefix = .Values.backup.minio.prefix -}}{{- end -}}
  {{- if eq $provider "volume" -}}{{- $prefix = include "postgres.name" $ -}}{{- end -}}
  {{- if not (trimAll "/" (trim (toString ($prefix | default "")))) -}}
    {{- fail (printf "backup.%s.prefix must name a folder when backup.retention is on: an empty prefix would make the cleanup list the whole bucket." $provider) -}}
  {{- end -}}
  {{- if eq $provider "aws" -}}
    {{- if not $r.aws.policyName -}}
      {{- fail "backup.retention.aws.policyName is required when backup.retention is on with provider 'aws' - the IAM policy that lets the cleanup list, read and delete under the prefix (README, Storage setup)." -}}
    {{- end -}}
    {{- if eq $r.aws.policyName .Values.backup.aws.policyName -}}
      {{- fail "backup.retention.aws.policyName must differ from backup.aws.policyName: the cleanup must not share the backup's policy, so the backup job never gets delete." -}}
    {{- end -}}
  {{- end -}}
  {{- if eq $provider "minio" -}}
    {{- if not $r.minio.credentialsSecretName -}}
      {{- fail "backup.retention.minio.credentialsSecretName is required when backup.retention is on with provider 'minio' - a dictionary secret with the accessKey and secretKey of a list/read/delete user (README, Storage setup)." -}}
    {{- end -}}
    {{- if eq $r.minio.credentialsSecretName .Values.backup.minio.credentialsSecretName -}}
      {{- fail "backup.retention.minio.credentialsSecretName must differ from backup.minio.credentialsSecretName: the cleanup and the backup job use separate MinIO users, so the backup job never gets delete." -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
Validate the volume backup provider. A volume has a fixed size and the job cannot see how full
it is, so dumps must be pruned for real: retention on, dry run off.
*/}}
{{- define "pg.validateVolumeBackup" -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "volume") -}}
  {{- $v := .Values.backup.volume -}}
  {{- if not (and (include "pg.isInteger" $v.capacity) (ge (int $v.capacity) 10)) -}}
    {{- fail "backup.volume.capacity must be a whole number of GiB, at least 10." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $v.keepOnUninstall) -}}
    {{- fail "backup.volume.keepOnUninstall must be true or false (unquoted)." -}}
  {{- end -}}
  {{- if not .Values.backup.retention.enabled -}}
    {{- fail "backup.provider 'volume' needs backup.retention.enabled: true and backup.retention.dryRun: false. The dump volume has a fixed size, so old backups must be deleted; the backup job does it after each backup, keeping keepDaily and keepWeekly." -}}
  {{- end -}}
  {{- if .Values.backup.retention.dryRun -}}
    {{- fail "backup.provider 'volume' needs backup.retention.dryRun: false. With a dry run nothing is deleted and the dump volume fills up." -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{- define "pg.validateCapacityAI" -}}
{{- if not (kindIs "bool" .Values.capacityAI) -}}
  {{- fail "capacityAI must be true or false (unquoted)." -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "pg.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "postgres.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "postgres: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
