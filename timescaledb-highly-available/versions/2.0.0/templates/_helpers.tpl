{{/* Resource Naming */}}

{{/*
TimescaleDB HA Workload Name
*/}}
{{- define "tsdb-ha.name" -}}
{{- printf "%s-timescaledb-ha" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA etcd Workload Name
*/}}
{{- define "tsdb-ha.etcd.name" -}}
{{- printf "%s-etcd" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Proxy Workload Name
*/}}
{{- define "tsdb-ha.proxy.name" -}}
{{- printf "%s-timescaledb-ha-proxy" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Logical Backup Workload Name
*/}}
{{- define "tsdb-ha.backup.name" -}}
{{- printf "%s-timescaledb-ha-backup" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Config Secret Name (dictionary: credentials + backup refs)
*/}}
{{- define "tsdb-ha.secretDatabase.name" -}}
{{- printf "%s-tsdb-ha-config" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Patroni Startup Script Secret Name
*/}}
{{- define "tsdb-ha.secretStartup.name" -}}
{{- printf "%s-timescaledb-ha-patroni-startup" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Proxy Startup Script Secret Name
*/}}
{{- define "tsdb-ha.secretProxyStartup.name" -}}
{{- printf "%s-timescaledb-ha-proxy-startup" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Identity Name
*/}}
{{- define "tsdb-ha.identity.name" -}}
{{- printf "%s-timescaledb-ha-identity" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Policy Name
*/}}
{{- define "tsdb-ha.policy.name" -}}
{{- printf "%s-timescaledb-ha-policy" .Release.Name }}
{{- end }}

{{/*
TimescaleDB HA Volume Set Name
*/}}
{{- define "tsdb-ha.volume.name" -}}
{{- printf "%s-timescaledb-ha-vs" .Release.Name }}
{{- end }}

{{/*
PgBouncer Workload Name
*/}}
{{- define "tsdb-ha.pgbouncer.name" -}}
{{- printf "%s-pgbouncer" .Release.Name }}
{{- end }}


{{/* Internal firewall lists */}}

{{/*
Every workload of this release that may reach the Patroni members, as a JSON list
of GVC-qualified links, sorted (the API stores the list as given and the render
must match it). Patroni's port 8008 serves `GET /config` to anyone who reaches it
and its writes are as good as superuser; etcd holds the same configuration. So the
members admit only this release, whatever `internal_access` says (5592 §3):
  - Patroni itself: streaming replication on 5432 and member-to-member REST on 8008
    (`POST /failsafe` during an etcd outage);
  - HAProxy: health checks on 8008 and leader routing on 5432;
  - PgBouncer and the logical backup cron: they connect through HAProxy today, and
    are listed so a later change of path cannot cut them off silently.
Each entry is gated on the toggle that creates the workload, so the list never
names a workload that does not exist.
*/}}
{{- define "tsdb-ha.patroniAllowLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{- $links := list (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.name" .)) -}}
{{- if or .Values.proxy.enabled .Values.pgbouncer.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.proxy.name" .)) -}}
{{- end -}}
{{- if .Values.pgbouncer.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.pgbouncer.name" .)) -}}
{{- end -}}
{{- if .Values.backup.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.backup.name" .)) -}}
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
TimescaleDB workload. Both links contain the GVC and the release name, which a values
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
{{- $links := list (printf "//gvc/%s/workload/%s-etcd" $gvc .Release.Name) (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.name" .)) | sortAlpha -}}
{{- $_ := set .Values "internal_access" (dict "type" "workload-list" "workloads" $links) -}}
{{- end -}}

{{/*
HAProxy's list under `internal_access.type: workload-list`: the user's clients plus
this release's own callers of HAProxy (PgBouncer pools into it, the logical backup
dumps through it), sorted and de-duplicated.
*/}}
{{- define "tsdb-ha.proxyAllowLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{- $links := .Values.internal_access.workloads | default list -}}
{{- if .Values.pgbouncer.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.pgbouncer.name" .)) -}}
{{- end -}}
{{- if .Values.backup.enabled -}}
{{- $links = append $links (printf "//gvc/%s/workload/%s" $gvc (include "tsdb-ha.backup.name" .)) -}}
{{- end -}}
{{- $links | uniq | sortAlpha | toJson -}}
{{- end }}


{{/* Validation */}}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be set to 'aws', 'gcp', or 'minio'
*/}}
{{- define "tsdb-ha.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (or (eq $provider "aws") (eq $provider "gcp") (eq $provider "minio")) -}}
    {{- fail "Invalid backup configuration: backup.provider must be set to 'aws', 'gcp', or 'minio'." -}}
  {{- end -}}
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
    {{- if not .Values.backup.minio.credentialsSecretName -}}
      {{- fail "Invalid backup configuration: backup.minio.credentialsSecretName is required when provider is 'minio' — it names the `dictionary` secret holding `accessKey` and `secretKey`." -}}
    {{- end -}}
  {{- end -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "tsdb-ha.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/*
Credentials moved out of values in 1.1.0. Reject the old keys explicitly rather
than ignoring them, so an upgrade that still carries them fails at render
instead of silently restarting against a different password.
*/}}
{{- define "tsdb-ha.validateCredentials" -}}
{{- if or (hasKey .Values.postgres "username") (hasKey .Values.postgres "password") (hasKey .Values.postgres "database") -}}
{{- fail "timescaledb-highly-available: postgres.username, postgres.password and postgres.database were REMOVED — they are now a `dictionary` secret you create, named by postgres.credentialsSecretName, holding the keys `username`, `password` and `database`. Delete them from your values. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.postgres.credentialsSecretName -}}
{{- fail "timescaledb-highly-available: postgres.credentialsSecretName is required — it names the `dictionary` secret holding `username`, `password` and `database`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if or (hasKey .Values.backup.minio "accessKey") (hasKey .Values.backup.minio "secretKey") -}}
{{- fail "timescaledb-highly-available: backup.minio.accessKey and backup.minio.secretKey were REMOVED — they are now a `dictionary` secret you create, named by backup.minio.credentialsSecretName, holding the keys `accessKey` and `secretKey`. Delete them from your values. See Storage setup in the README." -}}
{{- end -}}
{{- end -}}

{{/*
Validate the image - refuse the timescale/timescaledb-ha pg18 tags that carry
pgvector older than 0.8.7 (CVE-2026-103484). The wizard stores image in the
release values, so a helm upgrade -f with those values would otherwise keep the
vulnerable extension. Refused: every pinned tag up to ts2.30.1 (all pushed
before pgvector 0.8.7 existed, 2026-10-01) and the frozen minor tags
pg18-ts2.0 .. pg18-ts2.29. pg18.6-ts2.30.2 and later, pg18-ts2.30+, pg18,
digests without a tag and other registries pass.
*/}}
{{- define "tsdb-ha.validateImage" -}}
{{- $raw := .Values.image | default "" | toString -}}
{{- $parts := splitList ":" $raw -}}
{{- if and (ge (len $parts) 2) (has (index $parts 0) (list "timescale/timescaledb-ha" "docker.io/timescale/timescaledb-ha")) -}}
{{- $tag := index $parts 1 -}}
{{- if regexMatch "^pg18(\\.[0-9]+)?-ts2\\.([0-9]|[12][0-9]|30\\.[01])([^0-9]|$)" $tag -}}
{{- $suffix := regexFind "-(all-oss|all|oss)$" (regexReplaceAll "@.*$" $tag "") -}}
{{- fail (printf "timescaledb-highly-available: image %s carries pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set image to timescale/timescaledb-ha:pg18.6-ts2.31.0%s, or remove `image` from your values to use the chart default." $raw $suffix) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "tsdb-ha.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "timescaledb-highly-available: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
