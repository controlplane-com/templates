{{/* Resource Naming */}}

{{/*
Mongo Workload Name
*/}}
{{- define "mongo.name" -}}
{{- printf "%s-mongo" .Release.Name }}
{{- end }}

{{/*
Mongo Backup Workload Name
*/}}
{{- define "mongo.backup.name" -}}
{{- printf "%s-mongo-backup" .Release.Name }}
{{- end }}

{{/*
Restore Workload Name (not longer than the backup workload's, so a release name that fits today still fits)
*/}}
{{- define "mongo.restore.name" -}}
{{- printf "%s-db-restore" .Release.Name }}
{{- end }}

{{/*
Dump volume set the chart creates for backup.provider volume
*/}}
{{- define "mongo.dumps.volume.name" -}}
{{- printf "%s-mongo-dumps" .Release.Name }}
{{- end }}

{{/*
Dump volume set the backup and restore jobs mount: an existing one, or the chart's
*/}}
{{- define "mongo.dumps.mounted.name" -}}
{{- .Values.backup.volume.existingVolumeset | default (include "mongo.dumps.volume.name" .) }}
{{- end }}

{{/*
Environment the backup and the restore job share: the database and the destination.
On a volume the dumps are in the folder named after the release's database workload.
*/}}
{{- define "mongo.backup.env" -}}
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
  value: {{ include "mongo.name" . }}
{{- end }}
- name: MONGO_HOST
  value: {{ include "mongo.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local
- name: MONGO_PASSWORD
  value: 'cpln://secret/{{ .Values.config.credentialsSecretName }}.password'
- name: MONGO_PORT
  value: '27017'
- name: MONGO_USER
  value: 'cpln://secret/{{ .Values.config.credentialsSecretName }}.username'
{{- end }}

{{/*
Boot script of the mongo container. It runs the image's own entrypoint and passes
mongod's exit status on, with one exception: exit 62, which mongod returns when the
data files are at a feature compatibility version (FCV) this server does not accept.
mongod stops before it changes anything, so the data is intact. The script then
writes the fix to /tmp/mongo-fcv-guard and repeats it in the log, and the readiness
probe keeps the replica not ready, instead of a restart loop with one log line.
*/}}
{{- define "mongo.script.boot" -}}
G=/tmp/mongo-fcv-guard
rm -f "$G"
docker-entrypoint.sh mongod &
pid=$!
trap 'kill -TERM "$pid" 2>/dev/null' TERM INT
code=0
wait "$pid" || code=$?
# a signal ends `wait` early: wait again until mongod itself is gone
while kill -0 "$pid" 2>/dev/null; do code=0; wait "$pid" || code=$?; done
if [ "$code" -ne 62 ]; then exit "$code"; fi
{
  echo "[mongo-guard] REFUSING TO START: the data on this volume is at a feature compatibility version (FCV) that ${CPLN_IMAGE:-this MongoDB image} does not accept (mongod exited 62)."
  case "${CPLN_IMAGE##*:}" in
    9.*)
      echo "[mongo-guard] MongoDB 9.0 starts only on data at FCV 8.3. mongod stopped before changing anything. Your data is intact."
      echo "[mongo-guard] FIX: run your upgrade again with a MongoDB 8.3 image, which starts on this data:"
      echo "[mongo-guard]   cpln helm upgrade {{ .Release.Name }} <chart> --gvc {{ .Values.global.cpln.gvc }} -f <your values> --set image=mongo:8.3.18"
      echo "[mongo-guard] Then raise the FCV to 8.3 and upgrade once more without the image (README, \"Upgrading from 1.6.x\")."
      ;;
    *)
      echo "[mongo-guard] mongod stopped before changing anything. Your data is intact."
      echo "[mongo-guard] FIX: run your upgrade again with the image this data last ran on (--set image=...). Data whose FCV was raised to a newer release series does not start on an older one."
      ;;
  esac
} > "$G"
# Hold and repeat the message. Exiting instead would not bring the fix sooner: the
# platform replaces a replica that never became ready only when its startup window
# has passed, whether or not the container restarts (measured).
trap 'exit 0' TERM INT
while :; do cat "$G" >&2; sleep 30 & wait $!; done
{{- end -}}

{{/* A script as one container arg: every $ doubled (the platform expands $(VAR) and collapses $$). */}}
{{- define "mongo.inlineArg" -}}
{{- . | replace "$" "$$" | toJson -}}
{{- end -}}

{{/*
Mongo Identity Name
*/}}
{{- define "mongo.identity.name" -}}
{{- printf "%s-mongo-identity" .Release.Name }}
{{- end }}

{{/*
Mongo Policy Name
*/}}
{{- define "mongo.policy.name" -}}
{{- printf "%s-mongo-policy" .Release.Name }}
{{- end }}

{{/*
Mongo Volume Set Name
*/}}
{{- define "mongo.volume.name" -}}
{{- printf "%s-mongo-vs" .Release.Name }}
{{- end }}


{{/* Validation */}}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be 'aws', 'gcp' or 'volume'
*/}}
{{- define "mongo.validateBackupConfig" -}}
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

{{- define "mongo.isInteger" -}}
{{- if or (kindIs "int" .) (kindIs "int64" .) (and (kindIs "float64" .) (eq (float64 .) (floor .))) -}}true{{- end -}}
{{- end }}

{{/*
backup.provider volume: the dump volume set and the retention the backup job applies to it.
*/}}
{{- define "mongo.validateVolumeBackup" -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "volume") -}}
  {{- $v := .Values.backup.volume -}}
  {{- $r := .Values.backup.retention -}}
  {{- if not $v.existingVolumeset -}}
  {{- if not (and (include "mongo.isInteger" $v.capacity) (ge (int $v.capacity) 10)) -}}
    {{- fail "mongodb: backup.volume.capacity must be a whole number of GiB, at least 10." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $v.keepOnUninstall) -}}
    {{- fail "mongodb: backup.volume.keepOnUninstall must be true or false (unquoted)." -}}
  {{- end -}}
  {{- end -}}
  {{- if not (and (include "mongo.isInteger" $r.keepDaily) (ge (int $r.keepDaily) 1)) -}}
    {{- fail "mongodb: backup.retention.keepDaily must be a whole number, at least 1." -}}
  {{- end -}}
  {{- if not (and (include "mongo.isInteger" $r.keepWeekly) (ge (int $r.keepWeekly) 0)) -}}
    {{- fail "mongodb: backup.retention.keepWeekly must be a whole number, 0 or more." -}}
  {{- end -}}
  {{- if not (and (include "mongo.isInteger" $r.maxAgeHours) (ge (int $r.maxAgeHours) 1)) -}}
    {{- fail "mongodb: backup.retention.maxAgeHours must be a whole number of hours, at least 1." -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
capacityAI is a switch on the database workload.
*/}}
{{- define "mongo.validateCapacityAI" -}}
{{- if not (kindIs "bool" .Values.capacityAI) -}}
{{- fail "mongodb: capacityAI must be true or false (unquoted)." -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "mongo.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "mongo.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{- define "mongo.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}

{{/* Validation — included from identity.yaml, so a bad value fails the render before anything is applied. */}}
{{- define "mongo.validate" -}}
{{- if or (hasKey .Values.config "username") (hasKey .Values.config "password") -}}
{{- fail "mongodb: config.username and config.password were REMOVED — they are now a `dictionary` secret you create, named by config.credentialsSecretName, holding the keys `username`, `password` and `database`. Delete them from your values. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.config.credentialsSecretName -}}
{{- fail "mongodb: config.credentialsSecretName is required — it names the `dictionary` secret holding `username`, `password` and `database`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- include "mongo.validateBackupConfig" . -}}
{{- include "mongo.validateVolumeBackup" . -}}
{{- include "mongo.validateCapacityAI" . -}}
{{- end -}}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "mongo.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "mongodb: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
