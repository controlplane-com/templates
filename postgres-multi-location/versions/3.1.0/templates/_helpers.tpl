{{/* Resource Naming */}}

{{/*
Patroni Postgres Workload Name
*/}}
{{- define "pg-ml.name" -}}
{{- printf "%s-postgres" .Release.Name }}
{{- end }}

{{/*
etcd Workload Name

CROSS-CHART INVARIANT: this must stay `{release}-etcd`, identical to the
`etcd-multi-location` subchart's own `etcd-ml.name` helper. The Patroni config's
`etcd3.host` list is built from it, exactly as `postgres-highly-available` does
with the `etcd` template today. Changing either side silently breaks the DCS
wiring — the cluster renders and installs, then never elects a leader.
*/}}
{{- define "pg-ml.etcd.name" -}}
{{- printf "%s-etcd" .Release.Name }}
{{- end }}

{{/*
HAProxy Leader-Routing Workload Name

CROSS-CHART INVARIANT: `grafana-multi-location` uses this chart as a subchart and
builds its `GF_DATABASE_HOST` from the derived name ({release}-postgres-proxy) in
its own `grafana-ml.postgres.host` helper, because a parent cannot call a
subchart's helper. Rename this and that chart still renders and installs — it
just never reaches a database. Change both sides together.
*/}}
{{- define "pg-ml.proxy.name" -}}
{{- printf "%s-postgres-proxy" .Release.Name }}
{{- end }}

{{/*
PgBouncer Workload Name
*/}}
{{- define "pg-ml.pgbouncer.name" -}}
{{- printf "%s-postgres-pgbouncer" .Release.Name }}
{{- end }}

{{/*
Logical Backup Cron Workload Name
*/}}
{{- define "pg-ml.backup.name" -}}
{{- printf "%s-postgres-backup" .Release.Name }}
{{- end }}

{{/*
Restore job (suspended cron, started on demand) and the dump volume set of backup.provider volume
*/}}
{{- define "pg-ml.restore.name" -}}
{{- printf "%s-pg-restore" .Release.Name }}
{{- end }}

{{- define "pg-ml.dumps.volume.name" -}}
{{- printf "%s-postgres-dumps" .Release.Name }}
{{- end }}

{{- define "pg-ml.dumps.mounted.name" -}}
{{- .Values.backup.volume.existingVolumeset | default (include "pg-ml.dumps.volume.name" .) }}
{{- end }}

{{/*
Environment shared by the logical backup job and the restore job: the database
(through the proxy, so always the current primary) and the backup destination.
*/}}
{{- define "pg-ml.backup.env" -}}
- name: PG_HOST
  value: {{ include "pg-ml.proxy.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local
- name: PG_PORT
  value: "5432"
- name: PG_USER
  value: cpln://secret/{{ .Values.postgres.credentialsSecretName }}.username
- name: PG_PASSWORD
  value: cpln://secret/{{ .Values.postgres.credentialsSecretName }}.password
- name: BACKUP_PROVIDER
  value: {{ .Values.backup.provider }}
{{- if eq .Values.backup.provider "aws" }}
- name: BACKUP_BUCKET
  value: {{ .Values.backup.aws.bucket | quote }}
- name: BACKUP_PREFIX
  value: {{ .Values.backup.aws.prefix | quote }}
- name: AWS_REGION
  value: {{ .Values.backup.aws.region | quote }}
{{- end }}
{{- if eq .Values.backup.provider "gcp" }}
- name: BACKUP_BUCKET
  value: {{ .Values.backup.gcp.bucket | quote }}
- name: BACKUP_PREFIX
  value: {{ .Values.backup.gcp.prefix | quote }}
{{- end }}
{{- if eq .Values.backup.provider "minio" }}
- name: BACKUP_BUCKET
  value: {{ .Values.backup.minio.bucket | quote }}
- name: BACKUP_PREFIX
  value: {{ .Values.backup.minio.prefix | quote }}
- name: MINIO_ENDPOINT
  value: {{ .Values.backup.minio.endpoint | quote }}
- name: MINIO_ACCESS_KEY
  value: cpln://secret/{{ .Values.backup.minio.credentialsSecretName }}.accessKey
- name: MINIO_SECRET_KEY
  value: cpln://secret/{{ .Values.backup.minio.credentialsSecretName }}.secretKey
{{- end }}
{{- if eq .Values.backup.provider "volume" }}
- name: BACKUP_DIR
  value: /backup
- name: BACKUP_PREFIX
  value: {{ .Release.Name }}-postgres
{{- end }}
{{- end }}

{{/*
WAL-G Sidecar Script Secret Name
*/}}
{{- define "pg-ml.secretWALG.name" -}}
{{- printf "%s-postgres-wal-g" .Release.Name }}
{{- end }}

{{/*
Patroni Startup Script Secret Name
*/}}
{{- define "pg-ml.secretStartup.name" -}}
{{- printf "%s-postgres-startup" .Release.Name }}
{{- end }}

{{/*
HAProxy Startup Script Secret Name
*/}}
{{- define "pg-ml.secretProxyStartup.name" -}}
{{- printf "%s-postgres-proxy-startup" .Release.Name }}
{{- end }}

{{/*
Identity Name
*/}}
{{- define "pg-ml.identity.name" -}}
{{- printf "%s-postgres-identity" .Release.Name }}
{{- end }}

{{/*
Policy Name
*/}}
{{- define "pg-ml.policy.name" -}}
{{- printf "%s-postgres-policy" .Release.Name }}
{{- end }}

{{/*
Volume Set Name
*/}}
{{- define "pg-ml.volume.name" -}}
{{- printf "%s-postgres-vs" .Release.Name }}
{{- end }}

{{/*
GVC-read Policy Name
*/}}
{{- define "pg-ml.policy.gvc.name" -}}
{{- printf "%s-postgres-gvc-policy" .Release.Name }}
{{- end }}

{{/*
Every workload THIS release creates, as GVC-qualified workload links.

Defined once and used at every `internalAccess.type: workload-list` call site.
The internal firewall list governs ALL inbound internal traffic, including the
traffic this release makes to itself: Patroni-to-Patroni streaming replication
and REST calls on 8008, HAProxy health-checking every member on 8008 and
proxying 5432, PgBouncer pooling into HAProxy, and the nightly dump connecting
through HAProxy. A workload-list naming only clients therefore cuts the cluster
off from itself while every replica still reports `ready: true` — the same
defect found in cockroach, etcd-multi-location, clickhouse and pgedge in the
2026-08 batch. No legitimate configuration denies these workloads to each other,
so the chart appends them rather than requiring the user to know.

Each member is gated on the toggle that creates it, so the list can never name a
workload that does not exist. Hand-listing the members at one call site is how
the backup cron was missed in the first cockroach fix; this helper is the fix.

Emitted in alphabetical order (postgres, postgres-backup, postgres-pgbouncer,
postgres-proxy), so the rendered list compares cleanly with the stored one
(drift check).
*/}}
{{- define "pg-ml.ownWorkloadLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
- //gvc/{{ $gvc }}/workload/{{ include "pg-ml.name" . }}
{{- if and .Values.backup.enabled (eq .Values.backup.mode "logical") }}
- //gvc/{{ $gvc }}/workload/{{ include "pg-ml.backup.name" . }}
- //gvc/{{ $gvc }}/workload/{{ include "pg-ml.restore.name" . }}
{{- end }}
{{- if .Values.pgbouncer.enabled }}
- //gvc/{{ $gvc }}/workload/{{ include "pg-ml.pgbouncer.name" . }}
{{- end }}
{{- if or .Values.proxy.enabled .Values.pgbouncer.enabled }}
- //gvc/{{ $gvc }}/workload/{{ include "pg-ml.proxy.name" . }}
{{- end }}
{{- end -}}

{{/*
True ("true") when clients reach the cluster through a release workload (the
HAProxy tier, and PgBouncer on top of it). Then the Patroni members are NOT a
client entry point: their firewall admits only this release's own workloads,
which closes the Patroni REST API (8008) and the members' Postgres port to
everything else in the GVC. With the proxy off, clients connect to the members
directly, so the members keep `internalAccess` as their firewall.
*/}}
{{- define "pg-ml.hasEntryTier" -}}
{{- if or .Values.proxy.enabled .Values.pgbouncer.enabled -}}true{{- end -}}
{{- end -}}

{{/*
OVERRIDE of the etcd-multi-location subchart's `etcd-ml.validateNoLegacyGvc`
helper — the subchart (2.1.0, published) calls it from `etcd-ml.validate` on the
first line of its workload.yaml, before the workload's firewall is rendered.

Why an override: the etcd firewall must admit exactly this release's Patroni
workload, whose link contains the GVC and the release name. A values file cannot
compute either, and the subchart renders `internalAccess` verbatim. Helm keeps
one namespace for named templates and parses the parent's AFTER its subcharts',
so this definition replaces the subchart's for this chart only.

The subchart's helper refused the legacy `global.gvc` key. That key is a
global, so this chart's own pg-ml.validateNoLegacyGvc sees the same value and
refuses the same render; the check is not repeated here. What this
definition does instead is set the firewall: `workload-list` with this release's
Patroni workload. etcd-multi-location appends its own workload in front (raft
peers on 2380), giving [{release}-etcd, {release}-postgres] — alphabetical, the
order drift checks expect. Whatever the user puts in `etcd.internalAccess` is
overridden: nothing but Patroni talks to etcd, and an etcd write to
/service/{scope}/config is as good as an unauthenticated PATCH /config.

FAILS CLOSED: values.yaml also sets etcd.internalAccess.type to workload-list,
so if a future etcd-multi-location renames this helper the override stops
applying, etcd admits only itself, Patroni loses its DCS and every e2e check
fails — rather than etcd silently reopening to the whole GVC. Re-check this
helper on every etcd-multi-location bump.
*/}}
{{- define "etcd-ml.validateNoLegacyGvc" -}}
{{- $patroni := printf "//gvc/%s/workload/%s" .Values.global.cpln.gvc (include "pg-ml.name" .) -}}
{{- $_ := set .Values "internalAccess" (dict "type" "workload-list" "workloads" (list $patroni)) -}}
{{- end -}}


{{/* Validation */}}

{{/*
The chart stopped creating a GVC in 2.0.0. Refuse to render if the values still
carry the 1.x `global.gvc` key — an in-place `helm upgrade` from 1.x would drop
`kind: gvc` from the manifest, and Helm deletes what a chart no longer declares,
taking the GVC and every workload, volumeset and identity inside it. Measured on
a sibling template: 6 seconds, while printing `upgraded successfully`.
*/}}
{{- define "pg-ml.validateNoLegacyGvc" -}}
{{- if hasKey (.Values.global | default dict) "gvc" -}}
{{- fail "postgres-multi-location 2.0.0: the `global.gvc` values key was REMOVED. This chart no longer creates a GVC — it deploys into the GVC you install into, and `global.gvc.locations` moved to `global.locations`. DO NOT `helm upgrade` a 1.x release onto 2.0.0: the upgrade drops `kind: gvc` from the manifest and Helm deletes what a chart no longer declares, which DESTROYS that GVC and every workload, volumeset and identity inside it. Install 2.0.0 as a NEW release against an existing GVC, move your data, then uninstall the old release. See `Migrating from 1.x` in the README." -}}
{{- end -}}
{{- end -}}

{{/*
Refuse controlplanecorporation/patroni-postgres 0.1-0.7: they carry a pgvector
older than 0.8.7 (0.7 ships 0.8.0), open to CVE-2026-103484; image 0.8 ships 0.8.7.
The Console wizard stores `image` in the release values, so without this an
upgrade with those values would silently keep the vulnerable image. Only a
plain version tag is refused; other registries, digests and non-version tags
pass.
*/}}
{{- define "pg-ml.validateImage" -}}
{{- $raw := .Values.image | default "" | toString -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "controlplanecorporation/patroni-postgres:" -}}
{{- if and (hasPrefix $prefix $image) (regexMatch "^0\\.[0-7](\\.[0-9]+)*$" (trimPrefix $prefix $image)) -}}
{{- fail (printf "postgres-multi-location: image %s carries a pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set image to controlplanecorporation/patroni-postgres:0.8.1, or remove `image` from your values to use the chart default." $raw) -}}
{{- end -}}
{{- end }}

{{/*
Validate the location list, per-location replicas, primaryLocation and the
access/credential knobs.
*/}}
{{- define "pg-ml.validate" -}}
{{- include "pg-ml.validateNoLegacyGvc" . -}}
{{- if not (kindIs "bool" .Values.capacityAI) -}}
{{- fail "postgres-multi-location: capacityAI must be true or false (unquoted)." -}}
{{- end -}}
{{- include "pg-ml.validateImage" . -}}
{{- if not .Values.global.locations -}}
{{- fail "postgres-multi-location: global.locations is required — it is the cluster roster, and every entry must already exist in the GVC you install into." -}}
{{- end -}}
{{- if lt (len (.Values.global.locations | default list)) 2 -}}
{{- fail "postgres-multi-location requires at least 2 locations in global.locations. The bundled etcd DCS is itself a stretched cluster with one member per location and cannot run in one. For a single-location cluster, use the postgres-highly-available template instead." -}}
{{- end -}}
{{- $seen := dict -}}
{{- range .Values.global.locations -}}
{{- if not .name -}}
{{- fail "every entry in global.locations needs a `name` (e.g. aws-us-east-1)" -}}
{{- end -}}
{{/*
A duplicate no longer produces a duplicated GVC locationLinks entry (the GVC is
gone) — it produces duplicated localOptions entries, which the platform accepts
without validating, and a duplicated etcd member name, which etcd rejects at
boot but only after the whole stack has been provisioned.
*/}}
{{- if hasKey $seen .name -}}
{{- fail (printf "postgres-multi-location: location '%s' is listed more than once in global.locations. List each location exactly once." .name) -}}
{{- end -}}
{{- $_ := set $seen .name true -}}
{{- if lt (int .replicas) 1 -}}
{{- fail (printf "global.locations entry '%s' sets replicas below 1. There is no per-location suspend in this template — suspending a location permanently breaks its inbound reachability. Remove the location from global.locations instead." .name) -}}
{{- end -}}
{{- end -}}
{{- if .Values.primaryLocation -}}
{{- $found := false -}}
{{- range .Values.global.locations -}}
{{- if eq .name $.Values.primaryLocation -}}
{{- $found = true -}}
{{- end -}}
{{- end -}}
{{- if not $found -}}
{{- fail (printf "primaryLocation '%s' is not one of the configured global.locations. Leave it empty for no preference." .Values.primaryLocation) -}}
{{- end -}}
{{- end -}}
{{- if not (or (eq .Values.internalAccess.type "same-gvc") (eq .Values.internalAccess.type "same-org") (eq .Values.internalAccess.type "workload-list")) -}}
{{- fail (printf "internalAccess.type '%s' is invalid. Use same-gvc, same-org or workload-list." .Values.internalAccess.type) -}}
{{- end -}}
{{- if not .Values.postgres.credentialsSecretName -}}
{{- fail "postgres.credentialsSecretName is required — it names the dictionary secret holding the `username`, `password` and `database` keys. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if not (or (eq .Values.pgbouncer.poolMode "session") (eq .Values.pgbouncer.poolMode "transaction") (eq .Values.pgbouncer.poolMode "statement")) -}}
{{- fail (printf "pgbouncer.poolMode '%s' is invalid. Use session, transaction or statement." .Values.pgbouncer.poolMode) -}}
{{- end -}}
{{- include "pg-ml.validateBackup" . -}}
{{- end }}

{{/*
Validate the backup block: mode, the logical-mode location selector, and the
per-provider required fields.
*/}}
{{- define "pg-ml.validateBackup" -}}
{{- if .Values.backup.enabled -}}
{{- $mode := .Values.backup.mode -}}
{{- if not (or (eq $mode "logical") (eq $mode "wal-g")) -}}
{{- fail (printf "backup.mode '%s' is invalid. Use logical or wal-g." $mode) -}}
{{- end -}}
{{/*
A cron workload runs in EVERY location of its GVC. Without a location selector
the nightly dump fires once per location into a single bucket, so the selector is
required — and a name that is not one of the GVC's locations selects nothing,
which would silently leave the job suspended everywhere.
*/}}
{{- if eq $mode "logical" -}}
{{- if not (or .Values.proxy.enabled .Values.pgbouncer.enabled) -}}
{{- fail "backup.mode 'logical' requires the leader-routing proxy: the dump must run against the current primary, and with the proxy disabled there is no stable address for it. Set proxy.enabled: true (enabling pgbouncer also enables it) or use backup.mode 'wal-g', which runs as a sidecar on the members themselves." -}}
{{- end -}}
{{- if not .Values.backup.location -}}
{{- fail "backup.location is required when backup.mode is 'logical'. A cron workload runs in EVERY location of its GVC, so without it the nightly dump would run once per location and write duplicate backups into one bucket." -}}
{{- end -}}
{{- $names := list -}}
{{- range .Values.global.locations -}}
{{- $names = append $names .name -}}
{{- end -}}
{{- if not (has .Values.backup.location $names) -}}
{{- fail (printf "backup.location '%s' is not one of the configured global.locations (%s). The backup job would be suspended in every location and never run." .Values.backup.location (join ", " $names)) -}}
{{- end -}}
{{- end -}}
{{- $provider := .Values.backup.provider -}}
{{- if not (or (eq $provider "aws") (eq $provider "gcp") (eq $provider "minio") (eq $provider "volume")) -}}
{{- fail (printf "backup.provider '%s' is invalid. Use aws, gcp, minio or volume." $provider) -}}
{{- end -}}
{{- include "pg-ml.validateVolumeBackup" . -}}
{{- if eq $provider "aws" -}}
{{- if not .Values.backup.aws.bucket -}}
{{- fail "backup.aws.bucket is required when backup.provider is 'aws'." -}}
{{- end -}}
{{- if not .Values.backup.aws.region -}}
{{- fail "backup.aws.region is required when backup.provider is 'aws'." -}}
{{- end -}}
{{- if not .Values.backup.aws.cloudAccountName -}}
{{- fail "backup.aws.cloudAccountName is required when backup.provider is 'aws'." -}}
{{- end -}}
{{- if not .Values.backup.aws.policyName -}}
{{- fail "backup.aws.policyName is required when backup.provider is 'aws' — it names the bucket-scoped IAM policy the workload identity assumes. See Storage setup in the README." -}}
{{- end -}}
{{- end -}}
{{- if eq $provider "gcp" -}}
{{- if not .Values.backup.gcp.bucket -}}
{{- fail "backup.gcp.bucket is required when backup.provider is 'gcp'." -}}
{{- end -}}
{{- if not .Values.backup.gcp.cloudAccountName -}}
{{- fail "backup.gcp.cloudAccountName is required when backup.provider is 'gcp'." -}}
{{- end -}}
{{- end -}}
{{- if eq $provider "minio" -}}
{{- if not .Values.backup.minio.endpoint -}}
{{- fail "backup.minio.endpoint is required when backup.provider is 'minio'." -}}
{{- end -}}
{{- if not .Values.backup.minio.bucket -}}
{{- fail "backup.minio.bucket is required when backup.provider is 'minio'." -}}
{{- end -}}
{{- if not .Values.backup.minio.credentialsSecretName -}}
{{- fail "backup.minio.credentialsSecretName is required when backup.provider is 'minio' — it names the dictionary secret holding the `accessKey` and `secretKey` keys. Create that secret BEFORE installing; see Storage setup in the README." -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels — delegated to cpln-common
*/}}
{{- define "pg-ml.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "pg-ml.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "postgres-multi-location: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "pg-ml.isInteger" -}}
{{- if or (kindIs "int" .) (kindIs "int64" .) (and (kindIs "float64" .) (eq (float64 .) (floor .))) -}}true{{- end -}}
{{- end }}

{{/*
backup.provider volume: dumps go to a shared volume set. Logical mode only (WAL-G
archives to object storage), and the job must be able to delete old dumps.
*/}}
{{- define "pg-ml.validateVolumeBackup" -}}
{{- if and .Values.backup.enabled (eq .Values.backup.provider "volume") -}}
  {{- $v := .Values.backup.volume -}}
  {{- $r := .Values.backup.retention -}}
  {{- if ne .Values.backup.mode "logical" -}}
    {{- fail "postgres-multi-location: backup.provider 'volume' works with backup.mode 'logical' only. WAL-G archives to a bucket: use aws, gcp or minio with backup.mode 'wal-g'." -}}
  {{- end -}}
  {{- if not (and (include "pg-ml.isInteger" $v.capacity) (ge (int $v.capacity) 10)) -}}
    {{- fail "postgres-multi-location: backup.volume.capacity must be a whole number of GiB, at least 10." -}}
  {{- end -}}
  {{- if not (kindIs "bool" $v.keepOnUninstall) -}}
    {{- fail "postgres-multi-location: backup.volume.keepOnUninstall must be true or false (unquoted)." -}}
  {{- end -}}
  {{- if not (and (include "pg-ml.isInteger" $r.keepDaily) (ge (int $r.keepDaily) 1)) -}}
    {{- fail "postgres-multi-location: backup.retention.keepDaily must be a whole number, at least 1." -}}
  {{- end -}}
  {{- if not (and (include "pg-ml.isInteger" $r.keepWeekly) (ge (int $r.keepWeekly) 0)) -}}
    {{- fail "postgres-multi-location: backup.retention.keepWeekly must be a whole number, 0 or more." -}}
  {{- end -}}
  {{- if not (and (include "pg-ml.isInteger" $r.maxAgeHours) (ge (int $r.maxAgeHours) 1)) -}}
    {{- fail "postgres-multi-location: backup.retention.maxAgeHours must be a whole number of hours, at least 1." -}}
  {{- end -}}
{{- end -}}
{{- end }}
