{{/* Resource Naming */}}

{{/*
Postgres HA Workload Name
*/}}
{{- define "pg-ha.name" -}}
{{- printf "%s-postgres-ha" .Release.Name }}
{{- end }}

{{/*
Postgres HA etcd Workload Name
*/}}
{{- define "pg-ha.etcd.name" -}}
{{- printf "%s-etcd" .Release.Name }}
{{- end }}

{{/*
Postgres HA Proxy Workload Name
*/}}
{{- define "pg-ha.proxy.name" -}}
{{- printf "%s-postgres-ha-proxy" .Release.Name }}
{{- end }}

{{/*
Postgres HA Workload Logical Backup Name
*/}}
{{- define "pg-ha.backup.name" -}}
{{- printf "%s-postgres-ha-backup" .Release.Name }}
{{- end }}

{{/*
Restore job (suspended cron, started on demand) and the dump volume set of backup.provider volume
*/}}
{{- /* Not longer than the backup job's name, so a release name that fits today still fits. */ -}}
{{- define "pg-ha.restore.name" -}}
{{- printf "%s-postgres-restore" .Release.Name }}
{{- end }}

{{- define "pg-ha.dumps.volume.name" -}}
{{- printf "%s-postgres-ha-dumps" .Release.Name }}
{{- end }}

{{- define "pg-ha.dumps.mounted.name" -}}
{{- .Values.backup.volume.existingVolumeset | default (include "pg-ha.dumps.volume.name" .) }}
{{- end }}

{{/*
Environment shared by the logical backup job and the restore job: the database
(through HAProxy, so always the leader) and the backup destination.
*/}}
{{- define "pg-ha.backup.env" -}}
- name: PG_HOST
  value: {{ include "pg-ha.proxy.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local
- name: PG_PORT
  value: '5432'
- name: PG_USER
  value: cpln://secret/{{ .Values.config.credentialsSecretName }}.username
- name: PG_PASSWORD
  value: cpln://secret/{{ .Values.config.credentialsSecretName }}.password
{{- if ne .Values.backup.provider "volume" }}
- name: BACKUP_BUCKET
  value: cpln://secret/{{ include "pg-ha.secretDatabase.name" . }}.backup-bucket
{{- end }}
{{- if eq .Values.backup.provider "aws" }}
- name: AWS_REGION
  value: cpln://secret/{{ include "pg-ha.secretDatabase.name" . }}.aws-region
- name: BACKUP_PROVIDER
  value: aws
- name: BACKUP_PREFIX
  value: {{ .Values.backup.aws.prefix }}
{{- end }}
{{- if eq .Values.backup.provider "gcp" }}
- name: BACKUP_PROVIDER
  value: gcp
- name: BACKUP_PREFIX
  value: {{ .Values.backup.gcp.prefix }}
{{- end }}
{{- if eq .Values.backup.provider "minio" }}
- name: BACKUP_PROVIDER
  value: minio
- name: BACKUP_PREFIX
  value: {{ .Values.backup.minio.prefix }}
- name: MINIO_ENDPOINT
  value: cpln://secret/{{ include "pg-ha.secretDatabase.name" . }}.minio-endpoint
- name: MINIO_ACCESS_KEY
  value: cpln://secret/{{ .Values.backup.minio.credentialsSecretName }}.accessKey
- name: MINIO_SECRET_KEY
  value: cpln://secret/{{ .Values.backup.minio.credentialsSecretName }}.secretKey
{{- end }}
{{- if eq .Values.backup.provider "volume" }}
- name: BACKUP_DIR
  value: /backup
- name: BACKUP_PROVIDER
  value: volume
- name: BACKUP_PREFIX
  value: {{ .Release.Name }}-postgres-ha
{{- end }}
{{- end }}

{{/*
Postgres HA Secret Database Config Name
*/}}
{{- define "pg-ha.secretDatabase.name" -}}
{{- printf "%s-postgres-config" .Release.Name }}
{{- end }}

{{/*
Postgres HA Secret Startup Name
*/}}
{{- define "pg-ha.secretStartup.name" -}}
{{- printf "%s-postgres-proxy-startup" .Release.Name }}
{{- end }}

{{/*
Postgres HA Secret Proxy Startup Name
*/}}
{{- define "pg-ha.secretProxyStartup.name" -}}
{{- printf "%s-patroni-startup" .Release.Name }}
{{- end }}

{{/*
Postgres HA Secret WAL-G Backup Startup Name
*/}}
{{- define "pg-ha.secretWALGStartup.name" -}}
{{- printf "%s-wal-g-backup-script" .Release.Name }}
{{- end }}

{{/*
Postgres HA Identity Name
*/}}
{{- define "pg-ha.identity.name" -}}
{{- printf "%s-postgres-ha-identity" .Release.Name }}
{{- end }}

{{/*
Postgres HA Policy Name
*/}}
{{- define "pg-ha.policy.name" -}}
{{- printf "%s-postgres-ha-policy" .Release.Name }}
{{- end }}

{{/*
Postgres HA Volume Set Name
*/}}
{{- define "pg-ha.volume.name" -}}
{{- if (.Values.adopt | default dict).volumeset -}}
{{- .Values.adopt.volumeset -}}
{{- else -}}
{{- printf "%s-postgres-ha-vs" .Release.Name }}
{{- end -}}
{{- end }}

{{/*
PgBouncer Workload Name
*/}}
{{- define "pg-ha.pgbouncer.name" -}}
{{- printf "%s-pgbouncer" .Release.Name }}
{{- end }}


{{/* Internal firewall lists */}}

{{/*
Every workload of this release that may reach the Patroni members, as a JSON list
of GVC-qualified links, sorted (the API stores the list as given and the render
must match it). Patroni's writes on 8008 are as good as superuser (they also need
the REST credentials since 4.0.0) and etcd holds the same configuration. So the
members admit only this release, whatever `internal_access` says (5592 §3). This
closes 5432; 8008 stays readable GVC-wide because it is also the metrics port,
which the platform opens to the GVC on the replica-direct names:
  - Patroni itself: streaming replication on 5432 and member-to-member REST on 8008
    (`POST /failsafe` during an etcd outage, `GET /patroni` from a joining member);
  - HAProxy: health checks on 8008 and leader routing on 5432;
  - PgBouncer and the logical backup cron: they connect through HAProxy today, and
    are listed so a later change of path cannot cut them off silently.
Each entry is gated on the toggle that creates the workload, so the list never
names a workload that does not exist (pml `pg-ml.ownWorkloadLinks` precedent).
*/}}
{{- define "pg-ha.patroniAllowLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{- $links := list (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.name" .)) -}}
{{- if or .Values.proxy.enabled .Values.pgbouncer.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.proxy.name" .)) -}}
{{- end -}}
{{- if .Values.pgbouncer.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.pgbouncer.name" .)) -}}
{{- end -}}
{{- if and .Values.backup.enabled (eq .Values.backup.mode "logical") -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.backup.name" .)) -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.restore.name" .)) -}}
{{- end -}}
{{- $links | uniq | sortAlpha | toJson -}}
{{- end }}

{{/*
OVERRIDE of the etcd subchart's `etcd.validateReplicas` helper. The subchart
(1.5.0, published) calls it on the FIRST line of its workload.yaml, before the
workload's firewall is rendered. Helm keeps one namespace for named templates and
parses the parent's after its subcharts', so this definition replaces the
subchart's for this chart only, whatever order the files render in
(postgres-multi-location 3.0.0 precedent, `etcd-ml.validateNoLegacyGvc`).

Why an override: the etcd firewall must admit exactly etcd's own members (raft on
2380, client URLs between members; 1.5.0 does not add itself) and this release's
PostgreSQL workload. Both links contain the GVC and the release name, which a values
file cannot compute, and 1.5.0 renders `internal_access` verbatim. Whatever the
user puts in `etcd.internal_access` is overridden: nothing but Patroni talks to
etcd, and an etcd write to the cluster's keys is as good as an unauthenticated
PATCH /config. Rendered sorted, the order drift checks expect.

It re-implements the subchart helper first, verbatim from etcd 1.5.0 (replica
count: at least 3 and odd; with global.locations, replicas 1 and an odd count of
at least 3 locations). Re-check this on every etcd bump.

FAILS CLOSED: values.yaml sets etcd.internal_access to workload-list with an empty
list, so if a future etcd renames this helper the override stops applying, etcd
admits nobody, Patroni gets no DCS and every e2e check fails, rather than etcd
silently reopening to the whole GVC.
*/}}
{{- define "etcd.validateReplicas" -}}
{{- if .Values.global.locations -}}
  {{- if ne (int .Values.replicas) 1 -}}
  {{- fail "Error: .Values.replicas must be 1 when global.locations is set (1 replica per location)" -}}
  {{- end -}}
  {{- $locCount := len .Values.global.locations -}}
  {{- if lt $locCount 3 -}}
  {{- fail "Error: global.locations must have at least 3 entries for etcd quorum" -}}
  {{- end -}}
  {{- if eq (mod $locCount 2) 0 -}}
  {{- fail "Error: global.locations must have an odd number of entries for etcd quorum" -}}
  {{- end -}}
{{- else -}}
  {{- if lt (int .Values.replicas) 3 -}}
  {{- fail "Error: .Values.replicas must be at least 3" -}}
  {{- end -}}
  {{- if eq (mod (int .Values.replicas) 2) 0 -}}
  {{- fail "Error: .Values.replicas must be an odd number" -}}
  {{- end -}}
{{- end -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{- $links := list (printf "//gvc/%s/workload/%s-etcd" $gvc .Release.Name) (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.name" .)) | sortAlpha -}}
{{- $_ := set .Values "internal_access" (dict "type" "workload-list" "workloads" $links) -}}
{{- end -}}

{{/*
HAProxy's list under `internal_access.type: workload-list`: the user's clients plus
this release's own callers of HAProxy (PgBouncer pools into it, the logical backup
dumps through it), sorted and de-duplicated. A list naming only clients would
otherwise cut PgBouncer and the backups off while every replica reports ready.
*/}}
{{- define "pg-ha.proxyAllowLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{- $links := .Values.internal_access.workloads | default list -}}
{{- if .Values.pgbouncer.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.pgbouncer.name" .)) -}}
{{- end -}}
{{- if and .Values.backup.enabled (eq .Values.backup.mode "logical") -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.backup.name" .)) -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "pg-ha.restore.name" .)) -}}
{{- end -}}
{{- $links | uniq | sortAlpha | toJson -}}
{{- end }}


{{/* Validation */}}

{{/*
Validate backup mode - must be "logical" or "wal-g"
*/}}
{{- define "pg-ha.validateBackupMode" -}}
{{- $mode := .Values.backup.mode -}}
{{- if and .Values.backup.enabled (not (or (eq $mode "logical") (eq $mode "wal-g"))) -}}
  {{- fail (printf "Invalid backup.mode: '%s'. Must be either 'logical' or 'wal-g'." $mode) -}}
{{- end -}}
{{- end }}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be set to 'aws', 'gcp', or 'minio'
*/}}
{{- define "pg-ha.validateBackupConfig" -}}
{{- include "pg-ha.validateBackupMode" . -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (or (eq $provider "aws") (eq $provider "gcp") (eq $provider "minio") (eq $provider "volume")) -}}
    {{- fail "Invalid backup configuration: backup.provider must be set to 'aws', 'gcp', 'minio', or 'volume'." -}}
  {{- end -}}
  {{- include "pg-ha.validateVolumeBackup" . -}}
  {{- if eq $provider "aws" -}}
    {{- if not .Values.backup.aws.bucket -}}
      {{- fail "Invalid backup configuration: backup.aws.bucket is required when provider is 'aws'." -}}
    {{- end -}}
    {{- if not .Values.backup.aws.region -}}
      {{- fail "Invalid backup configuration: backup.aws.region is required when provider is 'aws'." -}}
    {{- end -}}
    {{- if not .Values.backup.aws.cloudAccountName -}}
      {{- fail "Invalid backup configuration: backup.aws.cloudAccountName is required when provider is 'aws'." -}}
    {{- end -}}
  {{- end -}}
  {{- if eq $provider "gcp" -}}
    {{- if not .Values.backup.gcp.bucket -}}
      {{- fail "Invalid backup configuration: backup.gcp.bucket is required when provider is 'gcp'." -}}
    {{- end -}}
    {{- if not .Values.backup.gcp.cloudAccountName -}}
      {{- fail "Invalid backup configuration: backup.gcp.cloudAccountName is required when provider is 'gcp'." -}}
    {{- end -}}
  {{- end -}}
  {{- if eq $provider "minio" -}}
    {{- if not .Values.backup.minio.endpoint -}}
      {{- fail "Invalid backup configuration: backup.minio.endpoint is required when provider is 'minio'." -}}
    {{- end -}}
    {{- if not .Values.backup.minio.bucket -}}
      {{- fail "Invalid backup configuration: backup.minio.bucket is required when provider is 'minio'." -}}
    {{- end -}}
    {{- /* accessKey/secretKey moved to a prerequisite secret in 2.5.0; the
           replacement is validated in pg-ha.validate. */}}
  {{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "pg-ha.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}
{{/*
Validation. Runs from every resource template, so a bad value fails at render
before anything is applied.
*/}}
{{- define "pg-ha.validate" -}}
{{- include "pg-ha.validateImage" . -}}
{{- if not (kindIs "bool" .Values.capacityAI) -}}
{{- fail "postgres-highly-available: capacityAI must be true or false (unquoted)." -}}
{{- end -}}
{{- if .Values.postgres -}}
{{- fail "postgres-highly-available: the `postgres` block was REMOVED in 2.5.0. `postgres.username`, `postgres.password` and `postgres.database` are now a `dictionary` secret you create, named by `config.credentialsSecretName`, holding the keys `username`, `password` and `database`. Delete the `postgres:` block from your values. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.config.credentialsSecretName -}}
{{- fail "postgres-highly-available: config.credentialsSecretName is required — it names the `dictionary` secret holding `username`, `password` and `database`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if not (has .Values.walLevel (list "replica" "logical")) -}}
{{- fail (printf "postgres-highly-available: walLevel must be 'replica' or 'logical', got '%v'. Use 'logical' only when something reads logical replication (for example Debezium change data capture)." .Values.walLevel) -}}
{{- end -}}
{{- $sync := .Values.synchronous | default dict -}}
{{- if $sync.enabled -}}
{{- $n := int ($sync.nodeCount | default 0) -}}
{{- if or (lt $n 1) (ge $n (int .Values.replicas)) -}}
{{- fail (printf "postgres-highly-available: synchronous.nodeCount must be at least 1 and lower than replicas (%d), got %v. Each commit waits for that many replicas, and the leader is not one of them." (int .Values.replicas) $sync.nodeCount) -}}
{{- end -}}
{{- end -}}
{{- $restore := (.Values.backup.walg | default dict).restore | default dict -}}
{{- if $restore.enabled -}}
{{- if not (and .Values.backup.enabled (eq .Values.backup.mode "wal-g")) -}}
{{- fail "postgres-highly-available: backup.walg.restore.enabled needs backup.enabled: true and backup.mode: wal-g, which give the cluster access to the bucket the backups are in." -}}
{{- end -}}
{{- if not $restore.fromPrefix -}}
{{- fail "postgres-highly-available: backup.walg.restore.fromPrefix is required: the prefix the backed-up release wrote its WAL-G backups to, in the same bucket." -}}
{{- end -}}
{{- if eq (trimSuffix "/" $restore.fromPrefix) (trimSuffix "/" (include "pg-ha.walgPrefix" .)) -}}
{{- fail "postgres-highly-available: backup.walg.restore.fromPrefix must differ from this release's backup prefix. The restored cluster writes new backups to its own prefix; sharing one mixes two clusters' WAL." -}}
{{- end -}}
{{- end -}}
{{- $adopt := .Values.adopt | default dict -}}
{{- if $adopt.volumeset -}}
{{- if $restore.enabled -}}
{{- fail "postgres-highly-available: adopt.volumeset and backup.walg.restore.enabled both say where the new cluster's data comes from. Use one: adopt an existing data volume, or restore a WAL-G backup." -}}
{{- end -}}
{{- $d := toString ($adopt.dataDirectory | default "") -}}
{{- if or (hasPrefix "/" $d) (has ".." (splitList "/" $d)) -}}
{{- fail (printf "postgres-highly-available: adopt.dataDirectory %q must be a path relative to the root of the adopted volume, without '..' (e.g. pgdata, or \"\" for the root itself)." $d) -}}
{{- end -}}
{{- end -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "minio") -}}
{{- if or (hasKey .Values.backup.minio "accessKey") (hasKey .Values.backup.minio "secretKey") -}}
{{- fail "postgres-highly-available: backup.minio.accessKey and backup.minio.secretKey were REMOVED in 2.5.0. Create a `dictionary` secret holding the keys `accessKey` and `secretKey`, and set backup.minio.credentialsSecretName to its name. See Backup setup in the README." -}}
{{- end -}}
{{- if not .Values.backup.minio.credentialsSecretName -}}
{{- fail "postgres-highly-available: backup.minio.credentialsSecretName is required when backup.provider is 'minio' — it names the `dictionary` secret holding `accessKey` and `secretKey`. Create it BEFORE installing; see Backup setup in the README." -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Validate the image - refuse controlplanecorporation/patroni-postgres 0.1-0.7,
which carry pgvector older than 0.8.7 (CVE-2026-103484). The wizard stores image in the
release values, so a helm upgrade -f would otherwise keep the vulnerable image.
Other registries, digests and non-version tags pass.
*/}}
{{- define "pg-ha.validateImage" -}}
{{- $raw := .Values.image | default "" | toString -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "controlplanecorporation/patroni-postgres:" -}}
{{- if hasPrefix $prefix $image -}}
{{- if regexMatch "^0\\.[0-7](\\.[0-9]+)?$" (trimPrefix $prefix $image) -}}
{{- fail (printf "postgres-highly-available: image %s carries a pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set image to controlplanecorporation/patroni-postgres:0.9, or remove `image` from your values to use the chart default." $raw) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Patroni's synchronous replication settings as JSON. The start script writes them to the cluster's
shared configuration on every start, so a running cluster follows the chart value.
*/}}
{{- define "pg-ha.synchronousConfig" -}}
{{- $sync := .Values.synchronous | default dict -}}
{{- $on := $sync.enabled | default false -}}
{{- dict "synchronous_mode" $on "synchronous_mode_strict" (and $on ($sync.strict | default false)) "synchronous_node_count" (int ($sync.nodeCount | default 1)) | toJson -}}
{{- end }}

{{/*
WAL-G: this release's backup prefix, the env var WAL-G reads it from, and the URL of the
prefix a restore reads from (backup.walg.restore.fromPrefix, same bucket).
*/}}
{{- define "pg-ha.walgPrefix" -}}
{{- if eq .Values.backup.provider "gcp" -}}{{ .Values.backup.gcp.prefix }}
{{- else if eq .Values.backup.provider "minio" -}}{{ .Values.backup.minio.prefix }}
{{- else -}}{{ .Values.backup.aws.prefix }}{{- end -}}
{{- end }}
{{- define "pg-ha.walgPrefixEnv" -}}
{{- if eq .Values.backup.provider "gcp" -}}WALG_GS_PREFIX{{- else -}}WALG_S3_PREFIX{{- end -}}
{{- end }}
{{- define "pg-ha.walgRestoreSource" -}}
{{- $from := trimSuffix "/" .Values.backup.walg.restore.fromPrefix -}}
{{- if eq .Values.backup.provider "gcp" -}}gs://{{ .Values.backup.gcp.bucket }}/{{ $from }}
{{- else if eq .Values.backup.provider "minio" -}}s3://{{ .Values.backup.minio.bucket }}/{{ $from }}
{{- else -}}s3://{{ .Values.backup.aws.bucket }}/{{ $from }}{{- end -}}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "pg-ha.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "postgres-highly-available: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg-ha.isInteger" -}}
{{- if or (kindIs "int" .) (kindIs "int64" .) (and (kindIs "float64" .) (eq (float64 .) (floor .))) -}}true{{- end -}}
{{- end }}

{{/*
backup.provider volume: dumps go to a shared volume set. Logical mode only (WAL-G
archives to object storage), and the job must be able to delete old dumps.
*/}}
{{- define "pg-ha.validateVolumeBackup" -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "volume") -}}
  {{- $v := .Values.backup.volume -}}
  {{- $r := .Values.backup.retention -}}
  {{- if ne .Values.backup.mode "logical" -}}
    {{- fail "postgres-highly-available: backup.provider 'volume' works with backup.mode 'logical' only. WAL-G archives to a bucket: use aws, gcp or minio with backup.mode 'wal-g'." -}}
  {{- end -}}
  {{- if not (and (include "pg-ha.isInteger" $v.capacity) (ge (int $v.capacity) 10)) -}}
    {{- fail "postgres-highly-available: backup.volume.capacity must be a whole number of GiB, at least 10." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $v.keepOnUninstall) -}}
    {{- fail "postgres-highly-available: backup.volume.keepOnUninstall must be true or false (unquoted)." -}}
  {{- end -}}
  {{- if not (and (include "pg-ha.isInteger" $r.keepDaily) (ge (int $r.keepDaily) 1)) -}}
    {{- fail "postgres-highly-available: backup.retention.keepDaily must be a whole number, at least 1." -}}
  {{- end -}}
  {{- if not (and (include "pg-ha.isInteger" $r.keepWeekly) (ge (int $r.keepWeekly) 0)) -}}
    {{- fail "postgres-highly-available: backup.retention.keepWeekly must be a whole number, 0 or more." -}}
  {{- end -}}
  {{- if not (and (include "pg-ha.isInteger" $r.maxAgeHours) (ge (int $r.maxAgeHours) 1)) -}}
    {{- fail "postgres-highly-available: backup.retention.maxAgeHours must be a whole number of hours, at least 1." -}}
  {{- end -}}
{{- end -}}
{{- end }}
