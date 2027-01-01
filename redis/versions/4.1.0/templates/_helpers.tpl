{{/* Resource Naming */}}

{{/*
Redis Workload Name
*/}}
{{- define "redis.name" -}}
{{- printf "%s-redis" .Release.Name }}
{{- end }}

{{/*
Redis Sentinel Workload Name
*/}}
{{- define "redis.sentinel.name" -}}
{{- printf "%s-sentinel" .Release.Name }}
{{- end }}

{{/*
Redis Secret Config Name
*/}}
{{- define "redis.secretConfig.name" -}}
{{- printf "%s-redis-config" .Release.Name }}
{{- end }}

{{/*
Redis Secret Auth Password Name
*/}}
{{- define "redis.secretPassword.name" -}}
{{- printf "%s-redis-auth-password" .Release.Name }}
{{- end }}

{{/*
Redis Sentinel Secret Config Name
*/}}
{{- define "redis.sentinelSecretConfig.name" -}}
{{- printf "%s-sentinel-config" .Release.Name }}
{{- end }}

{{/*
Redis Sentinel Secret Auth Password Name
*/}}
{{- define "redis.sentinelSecretPassword.name" -}}
{{- printf "%s-sentinel-auth-password" .Release.Name }}
{{- end }}

{{/*
Redis Identity Name
*/}}
{{- define "redis.identity.name" -}}
{{- printf "%s-redis-identity" .Release.Name }}
{{- end }}

{{/*
Redis Sentinel Identity Name
*/}}
{{- define "redis.sentinelIdentity.name" -}}
{{- printf "%s-sentinel-identity" .Release.Name }}
{{- end }}

{{/*
Redis Policy Name
*/}}
{{- define "redis.policy.name" -}}
{{- printf "%s-redis-policy" .Release.Name }}
{{- end }}

{{/*
Redis Sentinel Policy Name
*/}}
{{- define "redis.sentinelPolicy.name" -}}
{{- printf "%s-sentinel-policy" .Release.Name }}
{{- end }}

{{/*
Redis Volume Set Name
*/}}
{{- define "redis.volume.name" -}}
{{- printf "%s-redis-vs" .Release.Name }}
{{- end }}

{{/*
Redis Sentinel Volume Set Name
*/}}
{{- define "redis.sentinelVolume.name" -}}
{{- printf "%s-sentinel-vs" .Release.Name }}
{{- end }}


{{/*
Redis Backup Workload Name
*/}}
{{- define "redis.backup.name" -}}
{{- printf "%s-redis-backup" .Release.Name }}
{{- end }}

{{/*
Restore Workload Name
*/}}
{{- define "redis.restore.name" -}}
{{- printf "%s-redis-restore" .Release.Name }}
{{- end }}

{{/*
Dump volume set the chart creates for backup.provider volume
*/}}
{{- define "redis.dumps.volume.name" -}}
{{- printf "%s-redis-dumps" .Release.Name }}
{{- end }}

{{/*
Dump volume set the backup and restore jobs mount: an existing one, or the chart's
*/}}
{{- define "redis.dumps.mounted.name" -}}
{{- .Values.backup.volume.existingVolumeset | default (include "redis.dumps.volume.name" .) }}
{{- end }}

{{/*
Environment the backup and the restore job share: the destination and the server.
On a volume the dumps are in the folder named after the release's Redis workload.
REDIS_HOST is the service address: any node for a backup, the single node in dev mode.
*/}}
{{- define "redis.backup.env" -}}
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
  value: {{ include "redis.name" . }}
{{- end }}
- name: REDIS_HOST
  value: {{ include "redis.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local
{{- if and (hasKey .Values.redis "auth") (hasKey .Values.redis.auth "fromSecret") .Values.redis.auth.fromSecret.enabled }}
- name: REDIS_PASSWORD
  value: cpln://secret/{{ .Values.redis.auth.fromSecret.name }}.{{ .Values.redis.auth.fromSecret.passwordKey }}
{{- else if and (hasKey .Values.redis "auth") (hasKey .Values.redis.auth "password") .Values.redis.auth.password.enabled }}
- name: REDIS_PASSWORD
  value: cpln://secret/{{ include "redis.secretPassword.name" . }}.password
{{- end }}
{{- end }}

{{/*
What the restore job needs besides redis.backup.env in production mode: it asks
Sentinel for the master, because a restore must go to the master and the service
address reaches any node.
*/}}
{{- define "redis.restore.sentinelEnv" -}}
{{- if ne (include "redis.mode" .) "dev" }}
- name: REDIS_MASTER_NAME
  value: mymaster
- name: REDIS_SENTINEL_HOST
  value: {{ include "redis.sentinel.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local
{{- if and (hasKey .Values.sentinel "auth") (hasKey .Values.sentinel.auth "fromSecret") .Values.sentinel.auth.fromSecret.enabled }}
- name: REDIS_SENTINEL_PASSWORD
  value: cpln://secret/{{ .Values.sentinel.auth.fromSecret.name }}.{{ .Values.sentinel.auth.fromSecret.passwordKey }}
{{- else if and (hasKey .Values.sentinel "auth") (hasKey .Values.sentinel.auth "password") .Values.sentinel.auth.password.enabled }}
- name: REDIS_SENTINEL_PASSWORD
  value: cpln://secret/{{ include "redis.sentinelSecretPassword.name" . }}.password
{{- end }}
- name: REDIS_SENTINEL_PORT
  value: '26379'
{{- end }}
{{- end }}

{{/*
Grafana Dashboard Name
*/}}
{{- define "redis.grafanaDashboard.name" -}}
{{- printf "%s-redis-dashboard" .Release.Name }}
{{- end }}


{{/* Engine selection */}}

{{/*
Server image for the Redis tier. `engine: valkey` swaps BOTH tiers onto
.Values.valkeyImage; redis.image / sentinel.image are then ignored. The Valkey
image ships redis-server / redis-cli / redis-sentinel compatibility symlinks, so
no command, config directive or probe in this chart changes with the engine.
*/}}
{{- define "redis.serverImage" -}}
{{- if eq (.Values.engine | default "redis") "valkey" -}}
{{- .Values.valkeyImage -}}
{{- else -}}
{{- .Values.redis.image -}}
{{- end -}}
{{- end }}

{{/*
Server image for the Sentinel tier. Moves with the Redis tier by design — a
Redis-Sentinel/Valkey-server hybrid is untested and unsupported.
*/}}
{{- define "redis.sentinelImage" -}}
{{- if eq (.Values.engine | default "redis") "valkey" -}}
{{- .Values.valkeyImage -}}
{{- else -}}
{{- .Values.sentinel.image -}}
{{- end -}}
{{- end }}

{{/* Validation */}}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be 'aws', 'gcp' or 'volume'
*/}}
{{- define "redis.validateBackupConfig" -}}
{{- include "redis.validateResourceKnobs" . -}}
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

{{- define "redis.isInteger" -}}
{{- if or (kindIs "int" .) (kindIs "int64" .) (and (kindIs "float64" .) (eq (float64 .) (floor .))) -}}true{{- end -}}
{{- end }}

{{/*
backup.provider volume: the dump volume set and the retention the backup job applies to it.
*/}}
{{- define "redis.validateVolumeBackup" -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "volume") -}}
  {{- $v := .Values.backup.volume -}}
  {{- $r := .Values.backup.retention -}}
  {{- if not $v.existingVolumeset -}}
  {{- if not (and (include "redis.isInteger" $v.capacity) (ge (int $v.capacity) 10)) -}}
    {{- fail "redis: backup.volume.capacity must be a whole number of GiB, at least 10." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $v.keepOnUninstall) -}}
    {{- fail "redis: backup.volume.keepOnUninstall must be true or false (unquoted)." -}}
  {{- end -}}
  {{- end -}}
  {{- if not (and (include "redis.isInteger" $r.keepDaily) (ge (int $r.keepDaily) 1)) -}}
    {{- fail "redis: backup.retention.keepDaily must be a whole number, at least 1." -}}
  {{- end -}}
  {{- if not (and (include "redis.isInteger" $r.keepWeekly) (ge (int $r.keepWeekly) 0)) -}}
    {{- fail "redis: backup.retention.keepWeekly must be a whole number, 0 or more." -}}
  {{- end -}}
  {{- if not (and (include "redis.isInteger" $r.maxAgeHours) (ge (int $r.maxAgeHours) 1)) -}}
    {{- fail "redis: backup.retention.maxAgeHours must be a whole number of hours, at least 1." -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
redis.capacityAI is a switch on the Redis workload.
*/}}
{{- define "redis.validateCapacityAI" -}}
{{- if not (kindIs "bool" .Values.redis.capacityAI) -}}
{{- fail "redis: redis.capacityAI must be true or false (unquoted)." -}}
{{- end -}}
{{- end }}

{{- define "calculateWorkloadCounts" -}}
{{- $quorumCount := int .Values.sentinel.quorum }}
{{- $workloadCount := 0 }}
{{- if eq $quorumCount 1 }}
  {{- $workloadCount = 1 }}
{{- else }}
  {{- $workloadCount = int (add $quorumCount 1) }}
{{- end }}
{{- $locations := default (list) .Values.locations }}
{{- if and $locations (gt (len $locations) 0) }}
  {{- $locationCount := (len $locations) }}
  {{- $baseCount := int (div $workloadCount $locationCount) }}
  {{- $remainderCount := int (mod $workloadCount $locationCount) }}
  {{- if not .Values.global }}
    {{- $ := set .Values "global" (dict) }}
  {{- end }}
  {{- $ := set .Values.global "baseCount" $baseCount }}
  {{- $ := set .Values.global "remainderCount" $remainderCount }}
  {{- $ := set .Values.global "locationCount" $locationCount }}
  {{- $ := set .Values.global "workloadCount" $workloadCount }}
{{- end }}
{{- end }}


{{/*
Validate auth configuration block
*/}}
{{- define "validateAuth" -}}
{{- $auth := .auth -}}

{{- /* Check if auth block exists */ -}}
{{- if $auth -}}
  {{- /* Count enabled auth methods */ -}}
  {{- $enabledCount := 0 -}}
  
  {{- /* Check fromSecret */ -}}
  {{- if and (hasKey $auth "fromSecret") $auth.fromSecret.enabled -}}
    {{- $enabledCount = add1 $enabledCount -}}
  {{- end -}}
  
  {{- /* Check password */ -}}
  {{- if and (hasKey $auth "password") $auth.password.enabled -}}
    {{- $enabledCount = add1 $enabledCount -}}
  {{- end -}}
  
  {{- /* Validate that at most one method is enabled */ -}}
  {{- if gt $enabledCount 1 -}}
    {{- fail "Only one authentication method can be enabled at a time" -}}
  {{- end -}}
  
  {{- /* If fromSecret is enabled, validate its configuration */ -}}
  {{- if and (hasKey $auth "fromSecret") $auth.fromSecret.enabled -}}
    {{- if not (hasKey $auth.fromSecret "name") -}}
      {{- fail "fromSecret authentication requires a name" -}}
    {{- end -}}
    {{- if not (hasKey $auth.fromSecret "passwordKey") -}}
      {{- fail "fromSecret authentication requires a passwordKey" -}}
    {{- end -}}
  {{- end -}}
  
  {{- /* If password is enabled, validate its configuration */ -}}
  {{- if and (hasKey $auth "password") $auth.password.enabled -}}
    {{- if not (hasKey $auth.password "value") -}}
      {{- fail "password authentication requires a value" -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end -}}


{{/* Labeling */}}

{{/*
Common labels
*/}}
{{- define "redis.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
Reject the pre-rename bare cpu/memory keys. Left unguarded they are silently
ignored and the chart falls back to its own default limit — wrong resources
with no signal.
*/}}
{{- define "redis.validateResourceKnobs" -}}
{{- if (.Values.redis.resources).cpu -}}
{{- fail "redis: redis.resources.cpu was RENAMED to redis.resources.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.redis.resources).memory -}}
{{- fail "redis: redis.resources.memory was RENAMED to redis.resources.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.redis.exporter.resources).cpu -}}
{{- fail "redis: redis.exporter.resources.cpu was RENAMED to redis.exporter.resources.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.redis.exporter.resources).memory -}}
{{- fail "redis: redis.exporter.resources.memory was RENAMED to redis.exporter.resources.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.sentinel.resources).cpu -}}
{{- fail "redis: sentinel.resources.cpu was RENAMED to sentinel.resources.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.sentinel.resources).memory -}}
{{- fail "redis: sentinel.resources.memory was RENAMED to sentinel.resources.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- end -}}

{{/*
Validate the engine choice. An unrecognised value would otherwise fall through
to the redis branch and silently install the wrong server.
*/}}
{{- define "redis.validateEngine" -}}
{{- $e := .Values.engine | default "redis" -}}
{{- if not (or (eq $e "redis") (eq $e "valkey")) -}}
{{- fail (printf "redis: engine must be \"redis\" or \"valkey\" (got %q). It selects which server image both tiers run; see values.yaml." $e) -}}
{{- end -}}
{{- if and (eq $e "valkey") (not .Values.valkeyImage) -}}
{{- fail "redis: valkeyImage must be set when engine is \"valkey\"" -}}
{{- end -}}
{{- end -}}

{{/*
Refuse public access without a password on that tier. A public Redis or Sentinel
port with no AUTH lets anyone on the internet read and write data, run CONFIG SET
or drive a failover. The shipped example passwords (change-me-… from 3.5.0, your-password
in 3.0.0-3.4.3) count as no password: they are published in this chart. Each tier is judged on its own auth block.
*/}}
{{- define "redis.tierHasAuth" -}}
{{- $a := .auth | default dict -}}
{{- $placeholders := list "change-me-redis-password" "change-me-sentinel-password" "your-password" -}}
{{- if and ($a.fromSecret).enabled ($a.fromSecret).name ($a.fromSecret).passwordKey -}}
true
{{- else if and ($a.password).enabled ($a.password).value (not (has (toString ($a.password).value) $placeholders)) -}}
true
{{- end -}}
{{- end -}}

{{- define "redis.validatePublicAccess" -}}
{{- if and ((.Values.redis).publicAccess).enabled (not (include "redis.tierHasAuth" (dict "auth" (.Values.redis).auth))) -}}
{{- fail "redis: redis.publicAccess.enabled needs a Redis password. Without one, anyone who can reach the public ports can read and write every key. Set redis.auth.fromSecret (recommended: enabled: true, name: <dictionary secret>, passwordKey: password) or redis.auth.password with a value of your own; the shipped example passwords (change-me-…, your-password) are refused." -}}
{{- end -}}
{{- if and ((.Values.sentinel).publicAccess).enabled (not (include "redis.tierHasAuth" (dict "auth" (.Values.sentinel).auth))) -}}
{{- fail "redis: sentinel.publicAccess.enabled needs a Sentinel password. Without one, anyone who can reach the public ports can reconfigure Sentinel and force failovers. Set sentinel.auth.fromSecret (recommended: enabled: true, name: <dictionary secret>, passwordKey: password) or sentinel.auth.password with a value of your own; the shipped example passwords (change-me-…, your-password) are refused." -}}
{{- end -}}
{{- end -}}

{{/* Mode */}}

{{/*
Deployment mode. production (default) = redis.replicas Redis nodes plus a
Sentinel quorum; dev = one Redis node booting as a plain master, no Sentinel.
Defaults to production so a parent chart that passes no `mode` is unaffected.
*/}}
{{- define "redis.mode" -}}
{{- .Values.mode | default "production" -}}
{{- end -}}

{{/*
Effective Redis replica count: 1 in dev mode, otherwise redis.replicas emitted
verbatim (so the production render is unchanged).
*/}}
{{- define "redis.replicaCount" -}}
{{- if eq (include "redis.mode" .) "dev" -}}
1
{{- else -}}
{{- .Values.redis.replicas -}}
{{- end -}}
{{- end -}}

{{/*
Validate the mode choice, and refuse the Sentinel features a user must opt into
when mode is dev (silently dropping them would delete a domain, volume set or
credential on an upgrade). Sentinel sizing knobs are ignored in dev, not refused.
*/}}
{{- define "redis.validateMode" -}}
{{- $m := include "redis.mode" . -}}
{{- if not (or (eq $m "production") (eq $m "dev")) -}}
{{- fail (printf "redis: mode must be \"production\" or \"dev\" (got %q). production runs Redis replicas with Sentinel failover; dev runs one Redis node with no Sentinel." $m) -}}
{{- end -}}
{{- if eq $m "dev" -}}
{{- if ((.Values.sentinel).publicAccess).enabled -}}
{{- fail "redis: sentinel.publicAccess.enabled cannot be true in dev mode. Dev mode runs no Sentinel, so there is nothing to expose. Set it to false, or use mode: production." -}}
{{- end -}}
{{- if ((.Values.sentinel).persistence).enabled -}}
{{- fail "redis: sentinel.persistence.enabled cannot be true in dev mode. Dev mode runs no Sentinel, and switching a release to dev would delete the Sentinel volume set. Set it to false, or use mode: production." -}}
{{- end -}}
{{- if or (((.Values.sentinel).auth).password).enabled (((.Values.sentinel).auth).fromSecret).enabled -}}
{{- fail "redis: sentinel.auth cannot be enabled in dev mode. Dev mode runs no Sentinel. Set sentinel.auth.password.enabled and sentinel.auth.fromSecret.enabled to false (the Redis password is redis.auth), or use mode: production." -}}
{{- end -}}
{{- end -}}
{{- end -}}
