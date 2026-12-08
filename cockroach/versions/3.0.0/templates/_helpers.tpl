{{/* Resource Naming */}}

{{/*
Cockroach Workload Name
*/}}
{{- define "cockroach.name" -}}
{{- printf "%s-cockroach" .Release.Name }}
{{- end }}

{{/*
Cockroach Secret Database Config Name
*/}}
{{- define "cockroach.secretDatabase.name" -}}
{{- printf "%s-cockroach-config" .Release.Name }}
{{- end }}

{{/*
Cockroach Secret Startup Name
*/}}
{{- define "cockroach.secretStartup.name" -}}
{{- printf "%s-cockroach-startup" .Release.Name }}
{{- end }}

{{/*
Cockroach Identity Name
*/}}
{{- define "cockroach.identity.name" -}}
{{- printf "%s-cockroach-identity" .Release.Name }}
{{- end }}

{{/*
Cockroach Policy Name
*/}}
{{- define "cockroach.policy.name" -}}
{{- printf "%s-cockroach-policy" .Release.Name }}
{{- end }}

{{/*
Cockroach GVC-read Policy Name
*/}}
{{- define "cockroach.policy.gvc.name" -}}
{{- printf "%s-cockroach-gvc-policy" .Release.Name }}
{{- end }}

{{/*
Cockroach Volume Set Name
*/}}
{{- define "cockroach.volume.name" -}}
{{- printf "%s-cockroach-vs" .Release.Name }}
{{- end }}

{{/*
Cockroach Backup Workload Name
*/}}
{{- define "cockroach.backup.name" -}}
{{- printf "%s-cockroach-backup" .Release.Name }}
{{- end }}

{{/*
Cockroach PgBouncer Workload Name
*/}}
{{- define "cockroach.pgbouncer.name" -}}
{{- printf "%s-cockroach-pgbouncer" .Release.Name }}
{{- end }}

{{/*
Cockroach PgBouncer Startup Secret Name
*/}}
{{- define "cockroach.pgbouncer.secretStartup.name" -}}
{{- printf "%s-cockroach-pgbouncer-startup" .Release.Name }}
{{- end }}


{{/* Topology */}}

{{/*
The topology, rendered ONCE for the whole chart. The CockroachDB startup script
builds its --join list from these, and the PgBouncer startup script builds its
`host=` list from the same values, so the two tiers can never disagree about
which nodes exist. Before 2.0.0 PgBouncer's list was assembled by Helm in its
own template, which is what allowed it to drift.

`CRDB_` and not `COCKROACH_`: the cockroach binary maps COCKROACH_<FLAG> env
vars onto its own flag defaults, so that namespace belongs to the binary even
though unknown names in it are currently ignored (measured: a node started
cleanly with COCKROACH_LOCATIONS set and logged nothing). `CPLN_` is rejected
outright by the API at apply time, invisibly to `helm template`.
PgBouncer needs CRDB_WORKLOAD because its own CPLN_WORKLOAD names PgBouncer.
*/}}
{{- define "cockroach.locationEnv" -}}
{{- /*
  Validated here as well as from the aggregate validator in identity.yaml.
  Helm does not execute templates in alphabetical order -- measured: it renders
  workload-pgbouncer.yaml BEFORE identity.yaml -- so a malformed `locations`
  reaches the range below before the aggregate validator has ever run, and the
  user gets `range can't iterate over []` instead of a sentence telling them
  what to fix. Validation is idempotent, so running it twice costs nothing.
*/ -}}
{{- include "cockroach.validateLocations" . -}}
- name: CRDB_LOCATIONS
  {{- $names := list }}{{ range .Values.locations }}{{ $names = append $names .name }}{{ end }}
  value: {{ join " " $names | quote }}
- name: CRDB_REPLICAS
  {{- $reps := list }}{{ range .Values.locations }}{{ $reps = append $reps .replicas }}{{ end }}
  value: {{ join " " $reps | quote }}
- name: CRDB_WORKLOAD
  value: {{ include "cockroach.name" . | quote }}
{{- end -}}


{{/* Validation */}}

{{/*
The chart stopped creating a GVC in 2.0.0. Refuse to render if the values still
carry the 1.x `gvc` key -- an in-place `helm upgrade` from 1.x would drop
`kind: gvc` from the manifest, and Helm deletes what a chart no longer declares,
taking the GVC and everything inside it.
*/}}
{{- define "cockroach.validateNoLegacyGvc" -}}
{{- if hasKey .Values "gvc" -}}
{{- fail "cockroach 2.0.0: the `gvc` values key was REMOVED. This chart no longer creates a GVC -- it deploys into the GVC you install into, and `gvc.locations` moved to the top-level `locations`. DO NOT `helm upgrade` a 1.x release onto 2.0.0: the upgrade drops `kind: gvc` from the manifest and Helm deletes what a chart no longer declares, which DESTROYS that GVC and every workload, volumeset and identity inside it -- including your CockroachDB data. Install 2.0.0 as a NEW release against an existing GVC, restore your data, then uninstall the old release. See `Migrating from 1.x` in the README." -}}
{{- end -}}
{{- end -}}

{{/*
Validate that locations has at least 1 entry.
*/}}
{{- define "cockroach.validateLocations" -}}
{{- if and .Values.locations (not (kindIs "slice" .Values.locations)) -}}
{{- fail "cockroach: `locations` must be a LIST of {name, replicas} entries, not a scalar. (`--set locations=[]` sets the two-character string \"[]\", not an empty list -- use a values file for list values.)" -}}
{{- end -}}
{{- if lt (len (.Values.locations | default (list))) 1 -}}
{{- fail "cockroach: `locations` must contain at least 1 location. It is a top-level values key from 2.0.0 (it was `gvc.locations` in 1.x) and every location listed must already exist in the GVC you install into." -}}
{{- end -}}
{{- range .Values.locations -}}
{{- if not .name -}}
{{- fail "cockroach: every entry in `locations` needs a `name`." -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
1.5.0 quietly turned `replicas: 0` into a suspended location. That was never
documented, and with defaultOptions pinned to 0/0 the branch is dead code that
would still consume a --join slot and a region in the ADD REGION loop -- so a
0-replica location produced a region CockroachDB was told about and no node ever
joined. Refuse it instead.
*/}}
{{- define "cockroach.validateReplicas" -}}
{{- range .Values.locations -}}
{{- if lt (.replicas | int) 1 -}}
{{- fail (printf "cockroach: location '%s' must have at least 1 replica. To stop running in a location, remove it from `locations` -- a location with 0 replicas would still be added to the database as a region that no node ever joins." .name) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Refuse a one-node deployment: it can NEVER start.

Each node builds its --join list from every replica EXCEPT itself, so with a
single node the list is empty and CockroachDB exits immediately:

  Starting CockroachDB on ... with join []
  ERROR: invalid argument "" for "-j, --join" flag
  exitCode 4, permanent crash loop

Measured 2026-08-27. Nothing in the chart caught it, and `validateReplicas`
("must have at least 1 replica") actively read as endorsing the shape. A single
node would need `--single-node`, which this chart deliberately does not use --
it builds a joined cluster. Three is the smallest useful size, matching
CockroachDB's default replication factor of 3.
*/}}
{{- define "cockroach.validateNotSingleNode" -}}
{{- $total := 0 -}}
{{- range .Values.locations -}}
{{- $total = add $total (.replicas | int) -}}
{{- end -}}
{{- if eq $total 1 -}}
{{- fail "cockroach: a one-node deployment cannot start. Each node joins every OTHER replica, so a single node gets an empty --join list and exits with `invalid argument \"\" for \"-j, --join\"`. Use at least 3 replicas in total (CockroachDB's default replication factor is 3); 3 replicas in one location is the smallest supported shape." -}}
{{- end -}}
{{- end -}}

{{/*
Validate that no location is listed twice. A duplicate produces duplicate
--join entries, duplicate PgBouncer backends, a duplicated localOptions entry
(which the platform accepts without validating), and an `ADD REGION` that fails
on its second attempt -- all of which read as unrelated symptoms.
*/}}
{{- define "cockroach.validateUniqueLocations" -}}
{{- $seen := dict -}}
{{- range .Values.locations -}}
{{- if hasKey $seen .name -}}
{{- fail (printf "cockroach: location '%s' is listed more than once in `locations`. Duplicate entries produce duplicate --join hosts, duplicate PgBouncer backends and a failing `ALTER DATABASE ... ADD REGION`. List each location exactly once." .name) -}}
{{- end -}}
{{- $_ := set $seen .name true -}}
{{- end -}}
{{- end -}}

{{/*
The backup cron is suspended everywhere by defaultOptions and unsuspended by a
single localOptions entry. The platform does NOT validate that a localOptions
location exists -- it stores the entry verbatim and it is simply inert. So a
backup.location that is not one of `locations` means the job NEVER RUNS, in any
location, with no run, no log and no alert. Nothing at render time can see a
live GVC, but it can see this, and this is the case that actually bites.
*/}}
{{- define "cockroach.validateBackupLocation" -}}
{{- if .Values.backup.enabled -}}
{{- if not .Values.backup.location -}}
{{- fail "cockroach: backup.location is required when backup.enabled is true. It names the ONE location the backup cron is unsuspended in, and it must be one of `locations`." -}}
{{- end -}}
{{- $target := .Values.backup.location -}}
{{- $found := false -}}
{{- $names := list -}}
{{- range .Values.locations -}}
{{- $names = append $names .name -}}
{{- if eq .name $target -}}
{{- $found = true -}}
{{- end -}}
{{- end -}}
{{- if not $found -}}
{{- fail (printf "cockroach: backup.location '%s' is not one of `locations` (%s). The backup cron is suspended everywhere except backup.location, and the platform accepts a localOptions entry for a location that does not exist without any error -- so this backup would NEVER RUN, anywhere, with no failed run to observe. Set backup.location to one of the locations above." $target (join ", " $names)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Validate backup configuration - when backup is enabled, backup.provider must be
set to 'aws' or 'gcp'. An unrecognised provider otherwise renders a backup
workload with NO provider env vars at all, which fails only at run time.
*/}}
{{- define "cockroach.validateBackupConfig" -}}
{{- if .Values.backup.enabled -}}
  {{- $provider := .Values.backup.provider -}}
  {{- if not (or (eq $provider "aws") (eq $provider "gcp")) -}}
    {{- fail "cockroach: backup.provider must be set to 'aws' or 'gcp'." -}}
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
{{- end -}}

{{/*
Reject the pre-rename bare cpu/memory keys. Left unguarded they are silently
ignored and the chart falls back to its own default limit — wrong resources
with no signal.
*/}}
{{- define "cockroach.validateResourceKnobs" -}}
{{- if (.Values.pgbouncer.resources).cpu -}}
{{- fail "cockroach: pgbouncer.resources.cpu was RENAMED to pgbouncer.resources.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.pgbouncer.resources).memory -}}
{{- fail "cockroach: pgbouncer.resources.memory was RENAMED to pgbouncer.resources.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- end -}}

{{/*
Single aggregate validator. Invoked once, from identity.yaml, which is
unconditionally rendered -- so `is validation still wired up?` is one grep.
The legacy-GVC check runs FIRST: a 1.x values file has no top-level `locations`,
so any other check would fire first and report a confusing missing-locations
error instead of the destructive-upgrade refusal.
*/}}
{{/*
Every workload in THIS release, as firewall links.

The internal firewall list governs intra-release traffic: node-to-node gossip and
range replication between the CockroachDB replicas, PgBouncer's connections to the
nodes, and the backup cron, which reaches BOTH the nodes on 26257 and PgBouncer.
So an `internal_access` list naming only clients cuts the release off from itself.

Defined once and used by every workload that renders a list. The first fix for
this hand-listed the members at one call site and missed the backup cron -- the
same omission that broke pgedge's backups (measured 2026-08-28: ten consecutive
`pg_dumpall: error ... server closed the connection unexpectedly`).
*/}}
{{- define "cockroach.ownWorkloadLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
- //gvc/{{ $gvc }}/workload/{{ include "cockroach.name" . }}
{{- if .Values.pgbouncer.enabled }}
- //gvc/{{ $gvc }}/workload/{{ include "cockroach.pgbouncer.name" . }}
{{- end }}
{{- if .Values.backup.enabled }}
- //gvc/{{ $gvc }}/workload/{{ include "cockroach.backup.name" . }}
{{- end }}
{{- end -}}

{{/*
3.0.0 (ticket 5632). The nodes run in insecure mode: any SQL user, root included,
logs in without a password. Two things therefore keep that port closed to anyone
who is not this release:

- With PgBouncer ON, clients authenticate to PgBouncer with a password from the
  prerequisite users secret, and the nodes' firewall admits this release's own
  workloads only. The secret name is required.
- With PgBouncer OFF, clients reach the nodes directly, so only an explicit,
  NON-EMPTY workload-list is accepted: same-gvc / same-org would hand root to
  every workload in the GVC / org, and an empty list (what a 2.x values file
  that relied on the old same-gvc default becomes) would silently cut every
  client off.
- database.user may not be root/node/admin while PgBouncer is on: PgBouncer
  refuses those names, so the chart's own user could never log in.
*/}}
{{- define "cockroach.validateAuth" -}}
{{- if .Values.pgbouncer.enabled -}}
{{- if has (lower (toString .Values.database.user)) (list "root" "node" "admin") -}}
{{- fail (printf "cockroach 3.0.0: database.user '%s' is a reserved CockroachDB user, and PgBouncer never accepts root, node or admin (in any case). Set database.user to an ordinary SQL user; administer the cluster with `cpln workload exec` into a node." (toString .Values.database.user)) -}}
{{- end -}}
{{- if not (trim (toString (.Values.pgbouncer.usersSecretName | default ""))) -}}
{{- fail "cockroach 3.0.0: pgbouncer.usersSecretName is required while PgBouncer is on. Create a dictionary secret whose keys are SQL user names and whose values are their passwords, with at least a key named after database.user, e.g. `cpln secret create-dictionary --name my-cockroach-users --entry myuser=\"$(openssl rand -hex 24)\"`, and set pgbouncer.usersSecretName to its name. See `Upgrading from 2.x` in the README." -}}
{{- end -}}
{{- else -}}
{{- if ne (toString .Values.internal_access.type) "workload-list" -}}
{{- fail (printf "cockroach 3.0.0: internal_access.type '%s' is refused while PgBouncer is off. The nodes run in insecure mode and accept any SQL user, root included, without a password, so direct access must be limited to the workloads you list: set internal_access.type to workload-list and list your clients in internal_access.workloads (each of them can connect as root), or keep pgbouncer.enabled true so clients authenticate with a password." (toString .Values.internal_access.type)) -}}
{{- end -}}
{{- if not .Values.internal_access.workloads -}}
{{- fail "cockroach 3.0.0: internal_access.workloads is empty while PgBouncer is off, so no client could reach the CockroachDB nodes (only this release's own workloads are admitted). List every client workload in internal_access.workloads (each can connect as root), or keep pgbouncer.enabled true. A 2.x values file that never set internal_access lands here: 3.0.0 no longer admits the whole GVC." -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "cockroach.validate" -}}
{{- include "cockroach.validateNoLegacyGvc" . -}}
{{- include "cockroach.validateLocations" . -}}
{{- include "cockroach.validateReplicas" . -}}
{{- include "cockroach.validateNotSingleNode" . -}}
{{- include "cockroach.validateUniqueLocations" . -}}
{{- include "cockroach.validateBackupLocation" . -}}
{{- include "cockroach.validateBackupConfig" . -}}
{{- include "cockroach.validateResourceKnobs" . -}}
{{- include "cockroach.validateAuth" . -}}
{{- end -}}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "cockroach.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "cockroach.validateSnapshots" -}}
{{- $s := trim (toString (.Values.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "cockroach: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
