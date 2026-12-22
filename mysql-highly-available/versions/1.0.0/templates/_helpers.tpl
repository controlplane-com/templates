{{/* Resource naming */}}

{{- define "mysql-ha.name" -}}
{{- printf "%s-mysql-ha" .Release.Name }}
{{- end }}

{{- define "mysql-ha.router.name" -}}
{{- printf "%s-mysql-ha-router" .Release.Name }}
{{- end }}

{{- define "mysql-ha.cleanup.name" -}}
{{- printf "%s-mysql-ha-backup-cleanup" .Release.Name }}
{{- end }}

{{- define "mysql-ha.volume.name" -}}
{{- printf "%s-mysql-ha-vs" .Release.Name }}
{{- end }}

{{- define "mysql-ha.secret.scripts.name" -}}
{{- printf "%s-mysql-ha-scripts" .Release.Name }}
{{- end }}

{{- define "mysql-ha.identity.name" -}}
{{- printf "%s-mysql-ha-identity" .Release.Name }}
{{- end }}

{{- define "mysql-ha.identity.router.name" -}}
{{- printf "%s-mysql-ha-router-identity" .Release.Name }}
{{- end }}

{{- define "mysql-ha.identity.cleanup.name" -}}
{{- printf "%s-mysql-ha-cleanup-identity" .Release.Name }}
{{- end }}

{{- define "mysql-ha.policy.name" -}}
{{- printf "%s-mysql-ha-policy" .Release.Name }}
{{- end }}

{{- define "mysql-ha.policy.router.name" -}}
{{- printf "%s-mysql-ha-router-policy" .Release.Name }}
{{- end }}

{{- define "mysql-ha.policy.cleanup.name" -}}
{{- printf "%s-mysql-ha-cleanup-policy" .Release.Name }}
{{- end }}

{{- define "mysql-ha.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/* The backup object prefix: backup.aws.prefix, or mysql-ha/RELEASE when empty. */}}
{{- define "mysql-ha.backup.prefix" -}}
{{- $p := trimAll "/" (toString (.Values.backup.aws.prefix | default "")) -}}
{{- if $p -}}{{ $p }}{{- else -}}{{ printf "mysql-ha/%s" .Release.Name }}{{- end -}}
{{- end }}

{{/* Whether the retention cleanup job renders. */}}
{{- define "mysql-ha.cleanup.enabled" -}}
{{- if and .Values.backup.enabled .Values.backup.retention.enabled -}}true{{- end -}}
{{- end }}

{{/*
Scripts are mounted from a secret, and a secret change alone restarts nothing:
this checksum rolls the workloads when a script changes.
*/}}
{{- define "mysql-ha.scriptsChecksum" -}}
{{- print (.Files.Get "files/start.sh") (.Files.Get "files/ready.sh") (.Files.Get "files/live.sh") (.Files.Get "files/backup.sh") | sha256sum | trunc 16 -}}
{{- end }}

{{/* Inline script: args expand $(VAR) and collapse $$, so double every $. */}}
{{- define "mysql-ha.inlineScript" -}}
{{- replace "$" "$$" . -}}
{{- end }}

{{/* Validation: runs from every resource template. */}}
{{- define "mysql-ha.validate" -}}
{{- include "mysql-ha.validateCredentials" . -}}
{{- include "mysql-ha.validateReplicas" . -}}
{{- include "mysql-ha.validateBufferPool" . -}}
{{- include "mysql-ha.validateInternalAccess" . -}}
{{- include "mysql-ha.validateRouter" . -}}
{{- include "mysql-ha.validateSnapshots" . -}}
{{- include "mysql-ha.validateBackupConfig" . -}}
{{- include "mysql-ha.validateRetention" . -}}
{{- include "mysql-ha.validateRestore" . -}}
{{- end }}

{{- define "mysql-ha.validateCredentials" -}}
{{- range $k := list "credentialsSecretName" "rootPasswordSecretName" "routerPasswordSecretName" -}}
{{- if not (get $.Values $k) -}}
{{- fail (printf "mysql-highly-available: %s is required (the name of a secret you create before installing; see Prerequisites in the README)" $k) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateReplicas" -}}
{{- $r := toString .Values.replicas -}}
{{- if not (has $r (list "3" "5" "7")) -}}
{{- fail (printf "mysql-highly-available: replicas must be 3, 5 or 7 (got %s)" $r) -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateBufferPool" -}}
{{- if not (regexMatch "^[0-9]+[KMG]$" (toString .Values.innodbBufferPoolSize)) -}}
{{- fail (printf "mysql-highly-available: innodbBufferPoolSize must be a number followed by K, M or G, e.g. 768M (got %v)" .Values.innodbBufferPoolSize) -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateInternalAccess" -}}
{{- $t := .Values.internalAccess.type -}}
{{- if not (has $t (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "mysql-highly-available: internalAccess.type must be none, same-gvc, same-org or workload-list (got %v)" $t) -}}
{{- end -}}
{{- if and (eq $t "workload-list") (not .Values.internalAccess.workloads) -}}
{{- fail "mysql-highly-available: internalAccess.workloads must list at least one workload when internalAccess.type is workload-list" -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateRouter" -}}
{{- if lt (int .Values.router.replicas) 1 -}}
{{- fail "mysql-highly-available: router.replicas must be at least 1" -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "mysql-highly-available: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.roleArnPattern" -}}^arn:aws[a-z-]*:iam::[0-9]{12}:role/.+${{- end }}

{{- define "mysql-ha.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
{{- $a := .Values.backup.aws -}}
{{- range $k := list "bucket" "region" "cloudAccountName" -}}
{{- if not (get $a $k) -}}
{{- fail (printf "mysql-highly-available: backup.aws.%s is required when backup.enabled is true" $k) -}}
{{- end -}}
{{- end -}}
{{- if and (not $a.policyName) (not $a.roleName) -}}
{{- fail "mysql-highly-available: set backup.aws.policyName (a bucket-scoped IAM policy) or backup.aws.roleName (an existing IAM role) when backup.enabled is true" -}}
{{- end -}}
{{- if and $a.assumeRoleArn (not (regexMatch (include "mysql-ha.roleArnPattern" .) $a.assumeRoleArn)) -}}
{{- fail (printf "mysql-highly-available: backup.aws.assumeRoleArn must be an IAM role ARN such as arn:aws:iam::123456789012:role/NAME (got %s)" $a.assumeRoleArn) -}}
{{- end -}}
{{- if lt (int .Values.backup.intervalSeconds) 3600 -}}
{{- fail "mysql-highly-available: backup.intervalSeconds must be at least 3600" -}}
{{- end -}}
{{- $f := int .Values.backup.binlogFlushSeconds -}}
{{- if or (lt $f 10) (gt $f 3600) -}}
{{- fail "mysql-highly-available: backup.binlogFlushSeconds must be between 10 and 3600" -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateRetention" -}}
{{- if include "mysql-ha.cleanup.enabled" . -}}
{{- $r := .Values.backup.retention -}}
{{- if lt (int $r.keepDays) 1 -}}
{{- fail "mysql-highly-available: backup.retention.keepDays must be at least 1" -}}
{{- end -}}
{{- if lt (int $r.maxAgeHours) 1 -}}
{{- fail "mysql-highly-available: backup.retention.maxAgeHours must be at least 1" -}}
{{- end -}}
{{- if and (not $r.aws.policyName) (not $r.aws.roleName) -}}
{{- fail "mysql-highly-available: set backup.retention.aws.policyName or backup.retention.aws.roleName when backup.retention.enabled is true" -}}
{{- end -}}
{{- if and $r.aws.assumeRoleArn (not (regexMatch (include "mysql-ha.roleArnPattern" .) $r.aws.assumeRoleArn)) -}}
{{- fail (printf "mysql-highly-available: backup.retention.aws.assumeRoleArn must be an IAM role ARN (got %s)" $r.aws.assumeRoleArn) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{- define "mysql-ha.validateRestore" -}}
{{- $r := .Values.backup.restore -}}
{{- if $r.enabled -}}
{{- if not .Values.backup.enabled -}}
{{- fail "mysql-highly-available: backup.restore.enabled needs backup.enabled (the restore reads the same bucket)" -}}
{{- end -}}
{{- $from := trimAll "/" (toString ($r.fromPrefix | default "")) -}}
{{- if not $from -}}
{{- fail "mysql-highly-available: backup.restore.fromPrefix is required when backup.restore.enabled is true" -}}
{{- end -}}
{{- if eq $from (include "mysql-ha.backup.prefix" .) -}}
{{- fail "mysql-highly-available: backup.restore.fromPrefix must differ from this release's own backup prefix (the new cluster would write into the backups it restores from)" -}}
{{- end -}}
{{- if and $r.targetTime (not (regexMatch "^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}$" (toString $r.targetTime))) -}}
{{- fail (printf "mysql-highly-available: backup.restore.targetTime must be UTC \"YYYY-MM-DD HH:MM:SS\" or empty (got %v)" $r.targetTime) -}}
{{- end -}}
{{- if not (regexMatch "^(LATEST|[0-9]{8}T[0-9]{6}Z)$" (toString $r.backupName)) -}}
{{- fail (printf "mysql-highly-available: backup.restore.backupName must be LATEST or a backup name like 20261221T030000Z (got %v)" $r.backupName) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/* AWS identity block shared by the members and the cleanup identity. */}}
{{- define "mysql-ha.awsBlock" -}}
aws:
  cloudAccountLink: //cloudaccount/{{ .cloudAccountName }}
  {{- if .roleName }}
  roleName: {{ .roleName | quote }}
  {{- else }}
  policyRefs:
    - {{ .policyName | quote }}
  {{- end }}
{{- end }}
