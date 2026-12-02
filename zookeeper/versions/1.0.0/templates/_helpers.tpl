{{/* Resource Naming */}}

{{/*
ZooKeeper workload name.
CROSS-CHART INVARIANT: consumer charts (installed with this chart as a
subchart, sharing the release name) address the servers as
replica-N.{release}-zookeeper.{location}.{gvc}.cpln.local. Renaming it breaks
every consumer; zookeeper.connectString below builds those addresses.
*/}}
{{- define "zookeeper.name" -}}
{{- printf "%s-zookeeper" .Release.Name }}
{{- end }}

{{/*
ZooKeeper volume set name
*/}}
{{- define "zookeeper.volume.name" -}}
{{- printf "%s-zookeeper-vs" .Release.Name }}
{{- end }}

{{/*
ZooKeeper identity name
*/}}
{{- define "zookeeper.identity.name" -}}
{{- printf "%s-zookeeper-identity" .Release.Name }}
{{- end }}

{{/*
ZooKeeper policy name (reveal on the credentials secret)
*/}}
{{- define "zookeeper.policy.name" -}}
{{- printf "%s-zookeeper-policy" .Release.Name }}
{{- end }}

{{/*
ZooKeeper GVC-read policy name (topology global only)
*/}}
{{- define "zookeeper.policy.gvc.name" -}}
{{- printf "%s-zookeeper-gvc-policy" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{/*
Common tags
*/}}
{{- define "zookeeper.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Consumer contract */}}

{{/*
The client connect string (host:port list) of this release's ensemble.
EXPORTED for consumer charts: named templates are global across a parent chart
and its subcharts, so a parent that bundles this chart calls it with explicit
arguments (its own .Values.zookeeper carries no `global`):

  {{ include "zookeeper.connectString" (dict
       "release" .Release.Name "gvc" .Values.global.cpln.gvc
       "topology" .Values.zookeeper.topology "replicas" .Values.zookeeper.replicas
       "locations" .Values.zookeeper.locations "location" "${ZK_LOC}") }}

- perLocation: the servers of ONE location, the caller's own. The location is
  not known at render time, so `location` is inserted literally: pass a shell
  variable the consumer's start script sets to its own location name
  (CPLN_LOCATION with the link prefix stripped).
- global: every listed location's server, fully rendered (`location` unused).
Append a chroot (e.g. /myapp) to share an ensemble between applications.
Never use the workload's service hostname instead: in perLocation the mesh can
route it to ANOTHER location's separate ensemble.
*/}}
{{- define "zookeeper.connectString" -}}
{{- $wl := printf "%s-zookeeper" .release -}}
{{- $hosts := list -}}
{{- if eq (toString .topology) "global" -}}
{{- range .locations -}}
{{- $hosts = append $hosts (printf "replica-0.%s.%s.%s.cpln.local:2181" $wl (toString .name) $.gvc) -}}
{{- end -}}
{{- else -}}
{{- range $i := until (int .replicas) -}}
{{- $hosts = append $hosts (printf "replica-%d.%s.%s.%s.cpln.local:2181" $i $wl $.location $.gvc) -}}
{{- end -}}
{{- end -}}
{{- join "," $hosts -}}
{{- end -}}


{{/* Topology and sizing */}}

{{/*
The listed location names, space-separated (empty when none are listed).
*/}}
{{- define "zookeeper.locationNames" -}}
{{- $names := list }}{{ range .Values.locations | default list }}{{ $names = append $names (toString .name) }}{{ end -}}
{{- join " " $names -}}
{{- end -}}

{{/*
Servers per running location: one in global, `replicas` in perLocation.
*/}}
{{- define "zookeeper.serversPerLocation" -}}
{{- if eq .Values.topology "global" }}1{{ else }}{{ .Values.replicas | int }}{{ end -}}
{{- end -}}

{{/*
JVM maximum heap in MiB: half of resources.memory (Mi or Gi only, enforced by
zookeeper.validateMemory). The image's zkEnv.sh reads it from ZK_SERVER_HEAP;
its own default (1000 MiB) would OOM-kill a smaller container.
*/}}
{{- define "zookeeper.heapMb" -}}
{{- $m := toString .Values.resources.memory -}}
{{- $n := int (regexFind "^[0-9]+" $m) -}}
{{- if hasSuffix "Gi" $m -}}{{- $n = mul $n 1024 -}}{{- end -}}
{{- div $n 2 -}}
{{- end -}}

{{/*
Render a script for a container arg. The platform, like Kubernetes, expands
$(VAR) and turns $$ into $ inside container args (even inside single quotes).
Doubling every $ makes the shell receive the script byte for byte.
A |- block scalar: the first line is "|-", so heredoc terminators keep column 0.
*/}}
{{- define "zookeeper.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}


{{/* Validation */}}

{{/*
This chart never creates or reads a GVC by name: it deploys into the GVC you
install into. A `gvc` key would otherwise be ignored silently.
*/}}
{{- define "zookeeper.validateNoGvcKey" -}}
{{- if hasKey .Values "gvc" -}}
{{- fail "zookeeper: the `gvc` values key is not supported. This chart never creates a GVC -- it deploys into the GVC you install into. Delete `gvc` from your values (list locations under the top-level `locations`)." -}}
{{- end -}}
{{- end -}}

{{/*
topology: perLocation or global.
*/}}
{{- define "zookeeper.validateTopology" -}}
{{- if not (has (toString .Values.topology) (list "perLocation" "global")) -}}
{{- fail (printf "zookeeper: topology must be perLocation or global (got %v)." .Values.topology) -}}
{{- end -}}
{{- end -}}

{{/*
replicas: 3 or 5 servers per location (perLocation). An even count adds a
server without adding fault tolerance; 1 is no ensemble at all.
*/}}
{{- define "zookeeper.validateReplicas" -}}
{{- if not (has (toString .Values.replicas) (list "3" "5")) -}}
{{- fail (printf "zookeeper: replicas must be 3 (survives 1 server down) or 5 (survives 2) (got %v)." .Values.replicas) -}}
{{- end -}}
{{- end -}}

{{/*
locations: a list of {name}, each a valid location name, each listed once.
*/}}
{{- define "zookeeper.validateLocations" -}}
{{- $locs := .Values.locations | default list -}}
{{- if not (kindIs "slice" $locs) -}}
{{- fail (printf "zookeeper: `locations` must be a list of objects with a `name`, e.g. `locations: [{name: aws-us-east-1}]` (got %v)." .Values.locations) -}}
{{- end -}}
{{- $seen := dict -}}
{{- range $locs -}}
{{- if not (kindIs "map" .) -}}
{{- fail (printf "zookeeper: every `locations` entry must be an object with a `name`, e.g. `- name: aws-us-east-1` (got %v)." .) -}}
{{- end -}}
{{- $n := toString (.name | default "") -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $n) -}}
{{- fail (printf "zookeeper: location name %q is not a valid location name (lowercase letters, digits and dashes, e.g. aws-us-east-1)." $n) -}}
{{- end -}}
{{- if hasKey $seen $n -}}
{{- fail (printf "zookeeper: location '%s' is listed more than once in `locations`. List each location exactly once." $n) -}}
{{- end -}}
{{- $_ := set $seen $n true -}}
{{- end -}}
{{- end -}}

{{/*
global: one server per listed location, so the list IS the ensemble. It needs
an odd number from 3 to 7: fewer cannot survive losing a location, an even
count adds a server without adding fault tolerance, and more voters slow every
write.
*/}}
{{- define "zookeeper.validateGlobal" -}}
{{- if eq (toString .Values.topology) "global" -}}
{{- $n := len (.Values.locations | default list) -}}
{{- if or (lt $n 3) (gt $n 7) (eq (mod $n 2) 0) -}}
{{- fail (printf "zookeeper: topology global runs one server per listed location and needs 3, 5 or 7 locations in `locations` (got %d). List an odd number of your GVC's locations, from 3 to 7." $n) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The credentials secret name is required.
*/}}
{{- define "zookeeper.validateCredentials" -}}
{{- if not .Values.credentialsSecretName -}}
{{- fail "zookeeper: credentialsSecretName is required -- it names the `dictionary` secret holding `username`, `password` and `quorumPassword`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- end -}}

{{/*
Memory in Mi or Gi, at least 512Mi: the JVM heap is half of it.
*/}}
{{- define "zookeeper.validateMemory" -}}
{{- $m := toString .Values.resources.memory -}}
{{- if not (regexMatch "^[0-9]+(Mi|Gi)$" $m) -}}
{{- fail (printf "zookeeper: resources.memory must be a whole number of Mi or Gi, e.g. 1Gi or 768Mi (got %q)." $m) -}}
{{- end -}}
{{- $n := int (regexFind "^[0-9]+" $m) -}}
{{- if hasSuffix "Gi" $m -}}{{- $n = mul $n 1024 -}}{{- end -}}
{{- if lt $n 512 -}}
{{- fail (printf "zookeeper: resources.memory must be at least 512Mi (got %s); the JVM heap is half of it." $m) -}}
{{- end -}}
{{- end -}}

{{/*
internalAccess.type: `none` is not offered -- the servers reach each other
through the same internal firewall, so it would break the ensemble.
*/}}
{{- define "zookeeper.validateAccess" -}}
{{- if not (has (toString .Values.internalAccess.type) (list "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "zookeeper: internalAccess.type must be one of same-gvc, same-org, workload-list (got %v)." .Values.internalAccess.type) -}}
{{- end -}}
{{- end -}}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "zookeeper.validateSnapshots" -}}
{{- $s := toString .Values.volumeset.snapshots.schedule -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" (trim $s)) -}}
{{- fail (printf "zookeeper: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
volumeset.capacity: a whole number of GiB, at least 10 (the platform minimum).
*/}}
{{- define "zookeeper.validateCapacity" -}}
{{- $c := toString .Values.volumeset.capacity -}}
{{- if or (not (regexMatch "^[0-9]+$" $c)) (lt (int $c) 10) -}}
{{- fail (printf "zookeeper: volumeset.capacity must be a whole number of GiB, at least 10 (got %v)." .Values.volumeset.capacity) -}}
{{- end -}}
{{- end -}}

{{/*
Single aggregate validator, invoked from workload.yaml and identity.yaml.
*/}}
{{- define "zookeeper.validate" -}}
{{- include "zookeeper.validateNoGvcKey" . -}}
{{- include "zookeeper.validateTopology" . -}}
{{- include "zookeeper.validateReplicas" . -}}
{{- include "zookeeper.validateLocations" . -}}
{{- include "zookeeper.validateGlobal" . -}}
{{- include "zookeeper.validateCredentials" . -}}
{{- include "zookeeper.validateMemory" . -}}
{{- include "zookeeper.validateAccess" . -}}
{{- include "zookeeper.validateSnapshots" . -}}
{{- include "zookeeper.validateCapacity" . -}}
{{- end -}}
