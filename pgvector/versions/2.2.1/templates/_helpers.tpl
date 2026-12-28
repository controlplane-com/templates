{{/* Resource Naming */}}

{{/*
pgvector Workload Name
*/}}
{{- define "pgvector.name" -}}
{{- printf "%s-pgvector" .Release.Name }}
{{- end }}

{{/*
pgvector Backup Workload Name
*/}}
{{- define "pgvector.backup.name" -}}
{{- printf "%s-pgvector-backup" .Release.Name }}
{{- end }}

{{/*
PgBouncer Workload Name
*/}}
{{- define "pgvector.pgbouncer.name" -}}
{{- printf "%s-pgbouncer" .Release.Name }}
{{- end }}

{{/*
pgvector Identity Name
*/}}
{{- define "pgvector.identity.name" -}}
{{- printf "%s-pgvector-identity" .Release.Name }}
{{- end }}

{{/*
pgvector Policy Name
*/}}
{{- define "pgvector.policy.name" -}}
{{- printf "%s-pgvector-policy" .Release.Name }}
{{- end }}

{{/*
pgvector Volume Set Name
*/}}
{{- define "pgvector.volume.name" -}}
{{- printf "%s-pgvector-vs" .Release.Name }}
{{- end }}

{{/*
First-boot SQL Secret Name
*/}}
{{- define "pgvector.secret.init.name" -}}
{{- printf "%s-pgvector-init" .Release.Name }}
{{- end }}


{{/* Validation */}}

{{/*
Top-level validation - included by every rendered resource
*/}}
{{- define "pgvector.validate" -}}
{{- include "pgvector.validateCredentials" . -}}
{{- include "pgvector.validateExtensions" . -}}
{{- include "pgvector.validateBackupConfig" . -}}
{{- include "pgvector.validateImage" . -}}
{{- include "pgvector.validateMajorUpgrade" . -}}
{{- end }}

{{/*
Validate the image - refuse an official pgvector tag older than 0.8.7. Values
stored by an earlier install (the wizard stores image) would otherwise keep the
vulnerable extension through a helm upgrade -f. Other registries, digests and
non-version tags pass.
*/}}
{{- define "pgvector.validateImage" -}}
{{- $raw := .Values.image | default "" | toString -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "pgvector/pgvector:" -}}
{{- if hasPrefix $prefix $image -}}
{{- $ver := regexFind "^[0-9]+\\.[0-9]+\\.[0-9]+" (trimPrefix $prefix $image) -}}
{{- if and $ver (semverCompare "<0.8.7" $ver) -}}
{{- fail (printf "pgvector: image %s carries pgvector %s, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set image to pgvector/pgvector:0.8.7%s, keeping your PostgreSQL major version, or remove `image` from your values to use the chart default." $raw $ver (regexFind "-pg[0-9]+" $image | default "-pg19")) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
majorUpgrade swaps the server onto majorUpgrade.image and installs pgvector at
the version of image, so both must be usable while it is on.
*/}}
{{- define "pgvector.validateMajorUpgrade" -}}
{{- if .Values.majorUpgrade.enabled -}}
{{- if not .Values.majorUpgrade.image -}}
{{- fail "majorUpgrade.image is required when majorUpgrade.enabled is true: the pgautoupgrade image that converts the data in place, e.g. pgautoupgrade/pgautoupgrade:19.0-trixie (README, \"Upgrading from 1.x\")." -}}
{{- end -}}
{{- if not (include "pgvector.imageExtVersion" .) -}}
{{- fail (printf "majorUpgrade needs the pgvector version from image, but %q has no version tag. Set image to the release you move to, e.g. pgvector/pgvector:0.8.7-pg19 (README, \"Upgrading from 1.x\")." (toString .Values.image)) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Validate database credentials - they are a user-created prerequisite secret,
never values, because a standalone datastore's credential IS the product: the
user types it into every connection string.
*/}}
{{- define "pgvector.validateCredentials" -}}
{{- if or (hasKey .Values.config "username") (hasKey .Values.config "password") (hasKey .Values.config "database") -}}
  {{- fail "config.username, config.password and config.database are not values in this chart. Create a `dictionary` secret holding the keys `username`, `password` and `database`, and set config.credentialsSecretName to its name. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.config.credentialsSecretName -}}
  {{- fail "config.credentialsSecretName is required — it names the `dictionary` secret holding the `username`, `password` and `database` keys. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- end }}

{{/*
Validate config.extraExtensions - each entry is interpolated into a SQL body, so
anything that is not a bare lower-case identifier is rejected at render time.
*/}}
{{- define "pgvector.validateExtensions" -}}
{{- range .Values.config.extraExtensions -}}
  {{- if not (regexMatch "^[a-z][a-z0-9_]*$" .) -}}
    {{- fail (printf "Invalid config.extraExtensions entry %q: an extension name must match ^[a-z][a-z0-9_]*$ (e.g. pg_trgm, pgcrypto, btree_gin)." .) -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be set to 'aws', 'gcp', or 'minio'
*/}}
{{- define "pgvector.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (or (eq $provider "aws") (eq $provider "gcp") (eq $provider "minio")) -}}
    {{- fail "Invalid backup configuration: backup.provider must be set to 'aws', 'gcp', or 'minio'." -}}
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
      {{- fail "backup.minio.accessKey and backup.minio.secretKey are not values in this chart. Create a `dictionary` secret holding the keys `accessKey` and `secretKey`, and set backup.minio.credentialsSecretName to its name. See Storage setup in the README." -}}
    {{- end -}}
    {{- if not .Values.backup.minio.credentialsSecretName -}}
      {{- fail "backup.minio.credentialsSecretName is required when backup.provider is 'minio' — it names the `dictionary` secret holding the `accessKey` and `secretKey` keys. Create that secret BEFORE installing; see Storage setup in the README." -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "pgvector.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "pgvector.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "pgvector: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
