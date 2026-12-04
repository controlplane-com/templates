{{/* Resource naming */}}

{{- define "yugabytedb.name" -}}
{{- printf "%s-yugabytedb" .Release.Name }}
{{- end }}

{{- define "yugabytedb.master.name" -}}
{{- printf "%s-yugabytedb-master" .Release.Name }}
{{- end }}

{{- define "yugabytedb.tserver.name" -}}
{{- printf "%s-yugabytedb-tserver" .Release.Name }}
{{- end }}

{{- define "yugabytedb.backup.name" -}}
{{- printf "%s-yugabytedb-backup" .Release.Name }}
{{- end }}

{{- define "yugabytedb.masterVolume.name" -}}
{{- printf "%s-yugabytedb-master" .Release.Name }}
{{- end }}

{{- define "yugabytedb.tserverVolume.name" -}}
{{- printf "%s-yugabytedb-tserver" .Release.Name }}
{{- end }}

{{- define "yugabytedb.identity.name" -}}
{{- printf "%s-yugabytedb-identity" .Release.Name }}
{{- end }}

{{/*
The provider is part of the name: switching backup.provider replaces the
identity instead of patching it, because an upgrade does not remove an omitted
cloud block (an aws -> gcp switch left the aws grant in place, seen live).
*/}}
{{- define "yugabytedb.backupIdentity.name" -}}
{{- printf "%s-yugabytedb-backup-%s-identity" .Release.Name .Values.backup.provider }}
{{- end }}

{{- define "yugabytedb.policy.name" -}}
{{- printf "%s-yugabytedb-policy" .Release.Name }}
{{- end }}

{{- define "yugabytedb.policy.gvc.name" -}}
{{- printf "%s-yugabytedb-gvc-policy" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{- define "yugabytedb.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/*
A start script rendered INLINE into a container's args (pgedge precedent).
The platform expands $(VAR) and collapses $$ to $ in args, even inside single
quotes, so every $ is doubled here and the stored arg reduces back to the
script byte for byte.
*/}}
{{- define "yugabytedb.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}


{{/* Topology */}}

{{/*
Number of yb-master servers in location index $i: replicationFactor spread over
`locations`, remainder to the first locations (tidb PD split).
  RF3: 3 | 2+1 | 1+1+1     RF5: 5 | 3+2 | 2+2+1
yugabytedb.masterAddresses reproduces exactly this split.
*/}}
{{- define "yugabytedb.mastersIn" -}}
{{- $n := len .root.Values.locations -}}
{{- $rf := int .root.Values.replicationFactor -}}
{{- $base := div $rf $n -}}
{{- $rem := mod $rf $n -}}
{{- if lt (int .i) $rem }}{{ add $base 1 }}{{ else }}{{ $base }}{{ end -}}
{{- end -}}

{{/*
Every yb-master's address, comma-separated, rendered ONCE: the masters'
--master_addresses and the tservers' --tserver_master_addrs come from the same
list, so the two tiers can never disagree about which masters exist.
*/}}
{{- define "yugabytedb.masterAddresses" -}}
{{- include "yugabytedb.validateLocations" . -}}
{{- $root := . -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{- $name := include "yugabytedb.master.name" . -}}
{{- $out := list -}}
{{- range $i, $loc := .Values.locations -}}
{{- $n := int (include "yugabytedb.mastersIn" (dict "root" $root "i" $i)) -}}
{{- range $r := until $n -}}
{{- $out = append $out (printf "replica-%d.%s.%s.%s.cpln.local:7100" $r $name $loc.name $gvc) -}}
{{- end -}}
{{- end -}}
{{- join "," $out -}}
{{- end -}}

{{/* Location names, space-separated, in the order listed. */}}
{{- define "yugabytedb.locationNames" -}}
{{- $names := list -}}
{{- range .Values.locations }}{{ $names = append $names .name }}{{ end -}}
{{- join " " $names -}}
{{- end -}}

{{/*
85% of a container memory limit, in bytes: YugabyteDB's --memory_limit_hard_bytes.
Without it the server sizes itself from the NODE's RAM and is OOM-killed.
*/}}
{{- define "yugabytedb.hardLimitBytes" -}}
{{- $num := int64 (regexReplaceAll "^([0-9]+)(Mi|Gi)$" (toString .) "${1}") -}}
{{- $unit := regexReplaceAll "^([0-9]+)(Mi|Gi)$" (toString .) "${2}" -}}
{{- $bytes := mul $num 1048576 -}}
{{- if eq $unit "Gi" }}{{ $bytes = mul $num 1073741824 }}{{ end -}}
{{- div (mul $bytes 85) 100 -}}
{{- end -}}

{{/* Memory in MiB (format already validated). */}}
{{- define "yugabytedb.memoryMi" -}}
{{- $num := int64 (regexReplaceAll "^([0-9]+)(Mi|Gi)$" (toString .) "${1}") -}}
{{- if hasSuffix "Gi" (toString .) }}{{ mul $num 1024 }}{{ else }}{{ $num }}{{ end -}}
{{- end -}}

{{/*
Every workload in THIS release, as firewall links. Masters and tservers talk to
each other, and the backup cron reaches the tservers, so a workload-list that
named only clients would cut the release off from itself.
*/}}
{{/* The masters and tservers: the only callers a master accepts. */}}
{{- define "yugabytedb.serverWorkloadLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
- //gvc/{{ $gvc }}/workload/{{ include "yugabytedb.master.name" . }}
- //gvc/{{ $gvc }}/workload/{{ include "yugabytedb.tserver.name" . }}
{{- end -}}

{{/* Every workload of this release, for the tserver allow-list (the backup reads YSQL). */}}
{{- define "yugabytedb.ownWorkloadLinks" -}}
{{- $gvc := .Values.global.cpln.gvc -}}
{{ include "yugabytedb.serverWorkloadLinks" . }}
{{- if .Values.backup.enabled }}
- //gvc/{{ $gvc }}/workload/{{ include "yugabytedb.backup.name" . }}
{{- end }}
{{- end -}}

{{/*
The common env every server reads: the topology rendered once.
`YBTPL_` and not `YB_`: the postgres backends the tserver spawns read YB_*
variables of their own.
*/}}
{{- define "yugabytedb.commonEnv" -}}
- name: YBTPL_LOCATIONS
  value: {{ include "yugabytedb.locationNames" . | quote }}
- name: YBTPL_MASTER_ADDRESSES
  value: {{ include "yugabytedb.masterAddresses" . | quote }}
- name: YBTPL_REPLICATION_FACTOR
  value: {{ .Values.replicationFactor | int | quote }}
{{- end -}}


{{/* Validation */}}

{{/*
A brand-new template has no legacy `gvc` key, but the guard is cheap: a values
file carrying one would otherwise be silently ignored, and every chart in this
family refuses it the same way.
*/}}
{{- define "yugabytedb.validateNoLegacyGvc" -}}
{{- if hasKey .Values "gvc" -}}
{{- fail "yugabytedb: there is no `gvc` values key. This chart does not create a GVC -- it deploys into the GVC you install into, and the locations it uses are the top-level `locations` list. Remove `gvc` from your values." -}}
{{- end -}}
{{- end -}}

{{- define "yugabytedb.validateLocations" -}}
{{- if and .Values.locations (not (kindIs "slice" .Values.locations)) -}}
{{- fail "yugabytedb: `locations` must be a LIST of {name, tserverReplicas} entries, not a scalar. (`--set locations=[]` sets the two-character string \"[]\" -- use a values file for list values.)" -}}
{{- end -}}
{{- if lt (len (.Values.locations | default (list))) 1 -}}
{{- fail "yugabytedb: `locations` must contain at least 1 location, and every location listed must already exist in the GVC you install into." -}}
{{- end -}}
{{- $seen := dict -}}
{{- range .Values.locations -}}
{{- if not .name -}}
{{- fail "yugabytedb: every entry in `locations` needs a `name`." -}}
{{- end -}}
{{- if hasKey $seen .name -}}
{{- fail (printf "yugabytedb: location '%s' is listed more than once in `locations`. List each location exactly once." .name) -}}
{{- end -}}
{{- $_ := set $seen .name true -}}
{{- end -}}
{{- end -}}

{{- define "yugabytedb.validateTopology" -}}
{{- $rf := int .Values.replicationFactor -}}
{{- if not (has $rf (list 1 3 5 7)) -}}
{{- fail (printf "yugabytedb: replicationFactor must be 1, 3, 5 or 7 (got %v). It is the number of copies of every tablet and the number of yb-master servers; an odd number keeps a majority after a failure." .Values.replicationFactor) -}}
{{- end -}}
{{- $total := 0 -}}
{{- range .Values.locations -}}
{{- $r := .tserverReplicas -}}
{{- if or (not (or (kindIs "int" $r) (kindIs "int64" $r) (kindIs "float64" $r))) (lt (int $r) 1) (ne (float64 $r) (float64 (int $r))) -}}
{{- fail (printf "yugabytedb: location '%s' needs a whole-number tserverReplicas of at least 1 (got %v). To stop running in a location, remove it -- but the set of locations cannot change after install." .name $r) -}}
{{- end -}}
{{- $total = add $total (int $r) -}}
{{- end -}}
{{- if lt (int $total) $rf -}}
{{- fail (printf "yugabytedb: the tservers across all locations (%d) must be at least replicationFactor (%d). Every tablet keeps replicationFactor copies, each on a different tserver." (int $total) $rf) -}}
{{- end -}}
{{- if gt (len .Values.locations) $rf -}}
{{- fail (printf "yugabytedb: %d locations need a replicationFactor of at least %d. Each location holds at least one copy of every tablet, so there cannot be more locations than copies." (len .Values.locations) (len .Values.locations)) -}}
{{- end -}}
{{- end -}}

{{- define "yugabytedb.validateCredentials" -}}
{{- if not .Values.credentialsSecretName -}}
{{- fail "yugabytedb: credentialsSecretName is required. Create a dictionary secret with the keys superuserPassword, username, password and database BEFORE installing, and name it here." -}}
{{- end -}}
{{- end -}}

{{- define "yugabytedb.validateResources" -}}
{{- range $tier := list "master" "tserver" -}}
{{- $m := toString (index $.Values.resources $tier).memory -}}
{{- if not (regexMatch "^[0-9]+(Mi|Gi)$" $m) -}}
{{- fail (printf "yugabytedb: resources.%s.memory must be a whole number of Mi or Gi, e.g. 4Gi (got %q). 85%% of it becomes YugabyteDB's hard memory limit." $tier $m) -}}
{{- end -}}
{{- end -}}
{{- if lt (int64 (include "yugabytedb.memoryMi" .Values.resources.tserver.memory)) 2048 -}}
{{- fail (printf "yugabytedb: resources.tserver.memory must be at least 2Gi (got %s), YugabyteDB's documented minimum for a data node." (toString .Values.resources.tserver.memory)) -}}
{{- end -}}
{{- end -}}

{{- define "yugabytedb.validateVolumes" -}}
{{- range $tier := list "master" "tserver" -}}
{{- $v := index $.Values.volumeset $tier -}}
{{- if lt (int $v.capacity) 10 -}}
{{- fail (printf "yugabytedb: volumeset.%s.capacity must be at least 10 (GiB)." $tier) -}}
{{- end -}}
{{- $s := trim (toString ($v.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "yugabytedb: volumeset.%s.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $tier $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The backup cron is suspended everywhere by defaultOptions and unsuspended by one
localOptions entry. The platform stores a localOptions entry for a location the
GVC lacks without any error, so a backup.location outside `locations` would mean
the job never runs, anywhere, with nothing to observe.
*/}}
{{- define "yugabytedb.validateBackup" -}}
{{- if .Values.backup.enabled -}}
{{- $names := list -}}
{{- range .Values.locations }}{{ $names = append $names .name }}{{ end -}}
{{- if not (has .Values.backup.location $names) -}}
{{- fail (printf "yugabytedb: backup.location '%v' is not one of `locations` (%s). The backup cron runs only in backup.location, and a location outside `locations` means it would NEVER RUN, with no failed run to observe." .Values.backup.location (join ", " $names)) -}}
{{- end -}}
{{- $p := .Values.backup.provider -}}
{{- if not (has $p (list "aws" "gcp")) -}}
{{- fail "yugabytedb: backup.provider must be 'aws' or 'gcp'." -}}
{{- end -}}
{{- if eq $p "aws" -}}
{{- range $k := list "bucket" "region" "cloudAccountName" "policyName" -}}
{{- if not (index $.Values.backup.aws $k) -}}
{{- fail (printf "yugabytedb: backup.aws.%s is required when backup.provider is aws." $k) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if eq $p "gcp" -}}
{{- range $k := list "bucket" "cloudAccountName" -}}
{{- if not (index $.Values.backup.gcp $k) -}}
{{- fail (printf "yugabytedb: backup.gcp.%s is required when backup.provider is gcp." $k) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Single aggregate validator, invoked from identity.yaml (always rendered). The
legacy-GVC check runs first. validateLocations also runs from masterAddresses,
because Helm does not render the files in a fixed order.
*/}}
{{- define "yugabytedb.validate" -}}
{{- include "yugabytedb.validateNoLegacyGvc" . -}}
{{- include "yugabytedb.validateLocations" . -}}
{{- include "yugabytedb.validateTopology" . -}}
{{- include "yugabytedb.validateCredentials" . -}}
{{- include "yugabytedb.validateResources" . -}}
{{- include "yugabytedb.validateVolumes" . -}}
{{- include "yugabytedb.validateBackup" . -}}
{{- end -}}
