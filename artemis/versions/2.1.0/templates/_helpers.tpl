{{/* Resource Naming */}}

{{/*
Artemis broker workload name
*/}}
{{- define "artemis.name" -}}
{{- printf "%s-artemis" .Release.Name }}
{{- end }}

{{/*
Artemis volume set name
*/}}
{{- define "artemis.volume.name" -}}
{{- printf "%s-artemis-vs" .Release.Name }}
{{- end }}

{{/*
Artemis identity name
*/}}
{{- define "artemis.identity.name" -}}
{{- printf "%s-artemis-identity" .Release.Name }}
{{- end }}

{{/*
Artemis policy name (reveal on the credentials secret)
*/}}
{{- define "artemis.policy.name" -}}
{{- printf "%s-artemis-policy" .Release.Name }}
{{- end }}

{{/*
Artemis GVC-read policy name (two locations, or externalAccess)
*/}}
{{- define "artemis.policy.gvc.name" -}}
{{- printf "%s-artemis-gvc-policy" .Release.Name }}
{{- end }}


{{/* Labeling */}}

{{/*
Common tags
*/}}
{{- define "artemis.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Topology and sizing */}}

{{/*
The active-passive primary location: mirror.primary, or the first listed
location when it is empty.
*/}}
{{- define "artemis.primary" -}}
{{- .Values.mirror.primary | default (index .Values.locations 0).name -}}
{{- end -}}

{{/*
JVM maximum heap in MiB: half of resources.memory (Mi or Gi only, enforced by
artemis.validateResources). The image's own default is -Xmx2G, which
OOM-kills a smaller container, so the heap must follow the memory knob.
*/}}
{{- define "artemis.heapMb" -}}
{{- $m := toString .Values.resources.memory -}}
{{- $n := int (regexFind "^[0-9]+" $m) -}}
{{- if hasSuffix "Gi" $m -}}{{- $n = mul $n 1024 -}}{{- end -}}
{{- div $n 2 -}}
{{- end -}}

{{/*
Replication: the coordination id of this broker's pair, computed at boot in
bash from the workload, the location and the pair index. Both brokers of a
pair share it, and it becomes their NodeID (Artemis keeps the first 16
characters, hence the cut).
CROSS-VERSION INVARIANT: never change this derivation. ZooKeeper keeps each
pair's activation sequence under this id; a changed id orphans it, and the
pair would no longer know which broker holds the newest journal.
*/}}
{{- define "artemis.replication.cid" -}}
CID=$(printf '%s' "${WL}/${ME}/${PAIR}" | sha256sum | cut -c1-16)
{{- end -}}

{{/*
Replication: the ZooKeeper connect string of this location's ensemble, from
the zookeeper subchart's exported helper (only defined while the subchart is
enabled, i.e. with replication). `${ME}` is resolved by the start script.
*/}}
{{- define "artemis.replication.zkConnect" -}}
{{- include "zookeeper.connectString" (dict "release" .Release.Name "gvc" .Values.global.cpln.gvc "topology" "perLocation" "replicas" (.Values.zookeeper.replicas | default 3) "locations" .Values.zookeeper.locations "location" "${ME}") -}}
{{- end -}}

{{/*
Render a script for a container arg. The platform, like Kubernetes, expands
$(VAR) and turns $$ into $ inside container args (even inside single quotes).
Doubling every $ makes the shell receive the script byte for byte.
A |- block scalar: the first line is "|-", so heredoc terminators keep column 0.
*/}}
{{- define "artemis.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}


{{/* Validation */}}

{{/*
This chart never creates or reads a GVC: it deploys into the GVC you install
into. A `gvc` key (for example a block pasted from a chart that creates its
own GVC) would otherwise be ignored silently.
*/}}
{{- define "artemis.validateNoGvcKey" -}}
{{- if hasKey .Values "gvc" -}}
{{- fail "artemis: the `gvc` values key is not supported. This chart never creates a GVC -- it deploys into the GVC you install into. List that GVC's location(s) under the top-level `locations` and delete `gvc` from your values." -}}
{{- end -}}
{{- end -}}

{{/*
One or two locations, each listed once, each a valid location name.
More than two is refused: mirroring more than two brokers duplicates messages
(brokers pass mirrored events on to their other peers, so copies arrive by two
routes).
*/}}
{{- define "artemis.validateLocations" -}}
{{- if and .Values.locations (not (kindIs "slice" .Values.locations)) -}}
{{- fail (printf "artemis: `locations` must be a list of objects with a `name`, e.g. `locations: [{name: aws-us-east-1}]` (got %v)." .Values.locations) -}}
{{- end -}}
{{- $locs := .Values.locations | default list -}}
{{- if lt (len $locs) 1 -}}
{{- fail "artemis: `locations` must list at least one location of the GVC you install into, e.g. `locations: [{name: aws-us-east-1}]`." -}}
{{- end -}}
{{- if gt (len $locs) 2 -}}
{{- fail (printf "artemis: `locations` lists %d locations; list one or two. Mirroring more than two brokers duplicates messages." (len $locs)) -}}
{{- end -}}
{{- $seen := dict -}}
{{- range $locs -}}
{{- if not (kindIs "map" .) -}}
{{- fail (printf "artemis: every `locations` entry must be an object with a `name`, e.g. `- name: aws-us-east-1` (got %v)." .) -}}
{{- end -}}
{{- $n := toString (.name | default "") -}}
{{- if not (regexMatch "^[a-z0-9]([a-z0-9-]*[a-z0-9])?$" $n) -}}
{{- fail (printf "artemis: location name %q is not a valid location name (lowercase letters, digits and dashes, e.g. aws-us-east-1)." $n) -}}
{{- end -}}
{{- if hasKey $seen $n -}}
{{- fail (printf "artemis: location '%s' is listed more than once in `locations`. List each location exactly once." $n) -}}
{{- end -}}
{{- $_ := set $seen $n true -}}
{{- end -}}
{{- end -}}

{{/*
The credentials secret name is required.
*/}}
{{- define "artemis.validateCredentials" -}}
{{- if not .Values.credentialsSecretName -}}
{{- fail "artemis: credentialsSecretName is required -- it names the `dictionary` secret holding `username` and `password`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- end -}}

{{/*
applicationUsers: each entry names a prerequisite dictionary secret (username, password)
and the address patterns its user may send to and/or consume from.
*/}}
{{- define "artemis.validateApplicationUsers" -}}
{{- $apps := .Values.applicationUsers | default list -}}
{{- if not (kindIs "slice" $apps) -}}
{{- fail (printf "artemis: applicationUsers must be a list, e.g. `applicationUsers: [{secretName: my-orders-app, send: [orders.#], consume: [orders.#]}]` (got %v)." $apps) -}}
{{- end -}}
{{- $seen := dict -}}
{{- range $i, $a := $apps -}}
{{- if not (kindIs "map" $a) -}}
{{- fail (printf "artemis: applicationUsers[%d] must be an object with secretName, send and/or consume (got %v)." $i $a) -}}
{{- end -}}
{{- if not $a.secretName -}}
{{- fail (printf "artemis: applicationUsers[%d].secretName is required: the dictionary secret holding this application's username and password." $i) -}}
{{- end -}}
{{- if eq $a.secretName $.Values.credentialsSecretName -}}
{{- fail (printf "artemis: applicationUsers[%d] uses the admin credentials secret %q; give each application its own secret." $i $a.secretName) -}}
{{- end -}}
{{- if hasKey $seen $a.secretName -}}
{{- fail (printf "artemis: the secret %q is listed in applicationUsers more than once; list each application once, with all its patterns." $a.secretName) -}}
{{- end -}}
{{- $_ := set $seen $a.secretName true -}}
{{- if and (not $a.send) (not $a.consume) -}}
{{- fail (printf "artemis: applicationUsers[%d] (%s) needs at least one address pattern under send or consume, e.g. send: [orders.#]." $i $a.secretName) -}}
{{- end -}}
{{- range $k := list "send" "consume" -}}
{{- $ps := get $a $k | default list -}}
{{- if not (kindIs "slice" $ps) -}}
{{- fail (printf "artemis: applicationUsers[%d].%s must be a list of address patterns, e.g. [orders.#] (got %v)." $i $k $ps) -}}
{{- end -}}
{{- range $ps -}}
{{- if not (regexMatch "^[A-Za-z0-9_*#-]+([.][A-Za-z0-9_*#-]+)*$" (toString .)) -}}
{{- fail (printf "artemis: applicationUsers[%d].%s pattern %q is not a valid address pattern: words of letters, digits, _ and - separated by dots, with * (one word) and # (any words) as wildcards, e.g. orders.#." $i $k (toString .)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
The mirror role's permissions (two locations): everything the mirror needs to
replay sends, acknowledgements and queue creation/removal on the peer, and no
management (no console: hawtio.role=amq).
*/}}
{{- define "artemis.mirrorPerms" -}}
{{- list "send" "consume" "browse" "createAddress" "deleteAddress" "createDurableQueue" "deleteDurableQueue" "createNonDurableQueue" "deleteNonDurableQueue" | join " " -}}
{{- end -}}

{{/*
broker.properties lines for applicationUsers: role app<i> for the i-th entry.
Artemis applies only the MOST SPECIFIC security match to an address (roles are
not merged with the broker.xml "#" match), so every pattern also grants the
admin role amq everything, and with two locations the mirror role its
permissions; otherwise the admin, the console and the mirror would lose access
to those addresses.
send    = send + create the address and its durable queue (auto-create on first send)
consume = consume + browse + create the address and its queue, and the
          subscription queues a topic consumer needs
*/}}
{{- define "artemis.appSecurity" -}}
{{- $all := list "send" "consume" "browse" "createAddress" "deleteAddress" "createDurableQueue" "deleteDurableQueue" "createNonDurableQueue" "deleteNonDurableQueue" "manage" "view" "edit" -}}
{{- $mirror := eq (len .Values.locations) 2 -}}
{{- $grants := dict -}}
{{- range $i, $a := .Values.applicationUsers | default list -}}
{{- range ($a.send | default list) -}}
{{- $g := get $grants (toString .) | default dict -}}
{{- range list "send" "createAddress" "createDurableQueue" -}}{{- $_ := set $g (printf "app%d.%s" $i .) true -}}{{- end -}}
{{- $_ := set $grants (toString .) $g -}}
{{- end -}}
{{- range ($a.consume | default list) -}}
{{- $g := get $grants (toString .) | default dict -}}
{{- range list "consume" "browse" "createAddress" "createDurableQueue" "createNonDurableQueue" "deleteNonDurableQueue" -}}{{- $_ := set $g (printf "app%d.%s" $i .) true -}}{{- end -}}
{{- $_ := set $grants (toString .) $g -}}
{{- end -}}
{{- end -}}
{{- range $pat := keys $grants | sortAlpha -}}
{{- range $all }}
securityRoles."{{ $pat }}".amq.{{ . }}=true
{{- end }}
{{- if $mirror }}
{{- range splitList " " (include "artemis.mirrorPerms" $) }}
securityRoles."{{ $pat }}".mirror.{{ . }}=true
{{- end }}
{{- end }}
{{- range $rp := keys (get $grants $pat) | sortAlpha }}
securityRoles."{{ $pat }}".{{ $rp }}=true
{{- end }}
{{- end -}}
{{- end -}}

{{/*
Every broker.properties line the chart renders (the start script appends them
after its own): application-user security, the mirror role on "#" (two
locations; broker.properties ADDS this role to broker.xml's "#" match, the amq
role keeps its rights), and the pre-created anycast queues.
*/}}
{{- define "artemis.brokerProperties" -}}
{{- with include "artemis.appSecurity" . | trim }}
{{ . }}
{{- end }}
{{- if eq (len .Values.locations) 2 }}
{{- range splitList " " (include "artemis.mirrorPerms" .) }}
securityRoles."#".mirror.{{ . }}=true
{{- end }}
{{- end }}
{{- range .Values.queues | default list }}
addressConfigurations."{{ . }}".routingTypes=ANYCAST
addressConfigurations."{{ . }}".queueConfigs."{{ . }}".routingType=ANYCAST
{{- end }}
{{- end -}}

{{/*
Memory in Mi or Gi, at least 1Gi: the JVM heap is half of it.
*/}}
{{- define "artemis.validateResources" -}}
{{- $m := toString .Values.resources.memory -}}
{{- if not (regexMatch "^[0-9]+(Mi|Gi)$" $m) -}}
{{- fail (printf "artemis: resources.memory must be a whole number of Mi or Gi, e.g. 2Gi or 1536Mi (got %q)." $m) -}}
{{- end -}}
{{- $n := int (regexFind "^[0-9]+" $m) -}}
{{- if hasSuffix "Gi" $m -}}{{- $n = mul $n 1024 -}}{{- end -}}
{{- if lt $n 1024 -}}
{{- fail (printf "artemis: resources.memory must be at least 1Gi (got %s); the JVM heap is half of it." $m) -}}
{{- end -}}
{{- end -}}

{{/*
artemis 2.0.0 removed the shared-volume primary/backup (`ha.enabled`). An `ha`
block left in an old values file is accepted while `enabled` is false.
*/}}
{{- define "artemis.validateLegacyHa" -}}
{{- $ha := .Values.ha | default dict -}}
{{- if and (kindIs "map" $ha) (eq (toString (get $ha "enabled")) "true") -}}
{{- fail "artemis 2.0.0 removed the shared-volume primary/backup (`ha.enabled`). Its replacement, `replication.enabled`, stores messages on a different kind of volume, so an existing release cannot switch. Keep this release on 1.x, or install 2.0.0 as a NEW release with `replication.enabled: true`, move producers to it, let consumers drain the old release, then uninstall the old one. See 'Moving from ha.enabled' in the README." -}}
{{- end -}}
{{- end -}}

{{/*
replication: pairs of brokers in each location, coordinated by the bundled
ZooKeeper ensemble (the zookeeper subchart, rendered only with replication).
With two locations, exactly one pair per location (the mirror between the
locations follows one serving broker in each). Helm gives the subchart only
`.Values.zookeeper`, so its location list repeats the brokers' and must match
it; its topology must stay perLocation (the parent does not see the subchart's
defaults, hence `default`).
*/}}
{{- define "artemis.validateReplication" -}}
{{- $r := .Values.replication | default dict -}}
{{- if not (kindIs "bool" $r.enabled) -}}
{{- fail (printf "artemis: replication.enabled must be true or false (got %v)." $r.enabled) -}}
{{- end -}}
{{- if $r.enabled -}}
{{- $p := toString $r.pairs -}}
{{- if or (not (regexMatch "^[0-9]+$" $p)) (lt (int $p) 1) (gt (int $p) 4) -}}
{{- fail (printf "artemis: replication.pairs must be a whole number from 1 to 4 (got %v)." $r.pairs) -}}
{{- end -}}
{{- if and (eq (len .Values.locations) 2) (ne (int $p) 1) -}}
{{- fail (printf "artemis: with two locations, replication runs exactly ONE pair per location (got replication.pairs: %v): the mirror between the locations follows one serving broker in each. Set replication.pairs: 1. A release already running more pairs removes them first; see \"Removing a pair\" in the README." $r.pairs) -}}
{{- end -}}
{{- if .Values.publicAccess.enabled -}}
{{- fail "artemis: replication does not combine with publicAccess.enabled: the public endpoint would spread console requests over serving and backup brokers. Reach the serving broker's console with cpln port-forward --replica (see the README), or set publicAccess.enabled: false." -}}
{{- end -}}
{{- $zk := .Values.zookeeper | default dict -}}
{{- if not $zk.credentialsSecretName -}}
{{- fail "artemis: zookeeper.credentialsSecretName is required with replication -- it names the `dictionary` secret holding `username`, `password` and `quorumPassword`. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if eq (toString $zk.credentialsSecretName) (toString .Values.credentialsSecretName) -}}
{{- fail "artemis: zookeeper.credentialsSecretName must name its own secret, not the broker admin's credentialsSecretName." -}}
{{- end -}}
{{- $want := list -}}{{- range .Values.locations -}}{{- $want = append $want (toString .name) -}}{{- end -}}
{{- $got := list -}}{{- range ($zk.locations | default list) -}}{{- if kindIs "map" . -}}{{- $got = append $got (toString .name) -}}{{- end -}}{{- end -}}
{{- if ne (join "," (sortAlpha $want)) (join "," (sortAlpha $got)) -}}
{{- fail (printf "artemis: with replication, zookeeper.locations must list exactly the brokers' location(s) (%s), got [%s]. Without it the ZooKeeper servers would run in every location of the GVC." (join ", " $want) (join ", " $got)) -}}
{{- end -}}
{{- if ne (toString ($zk.topology | default "perLocation")) "perLocation" -}}
{{- fail (printf "artemis: zookeeper.topology must stay perLocation with replication (got %v): the brokers lock against the ZooKeeper servers in their own location." $zk.topology) -}}
{{- end -}}
{{- $za := $zk.internalAccess | default dict -}}
{{- if eq (toString $za.type) "workload-list" -}}
{{- $self := printf "//gvc/%s/workload/%s" .Values.global.cpln.gvc (include "artemis.name" .) -}}
{{- if not (has $self ($za.workloads | default list)) -}}
{{- fail (printf "artemis: zookeeper.internalAccess is workload-list, so its workloads must include the brokers (%s); otherwise no broker can reach the lock and none ever serves." $self) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- if not (kindIs "bool" .Values.multiZone) -}}
{{- fail (printf "artemis: multiZone must be true or false (got %v)." .Values.multiZone) -}}
{{- end -}}
{{- end -}}

{{/*
externalAccess: every broker reachable from outside Control Plane over TLS on
61616 through a domain the user controls (the GVC's dedicated load balancer).
*/}}
{{- define "artemis.validateExternalAccess" -}}
{{- $x := .Values.externalAccess | default dict -}}
{{- if $x.enabled -}}
{{- if not (regexMatch "^([a-z0-9]([a-z0-9-]*[a-z0-9])?[.])+[a-z]{2,}$" (toString $x.publicAddress)) -}}
{{- fail (printf "artemis: externalAccess.publicAddress must be a domain name you control, e.g. artemis.example.com (got %q)." (toString $x.publicAddress)) -}}
{{- end -}}
{{- $cidrs := $x.inboundAllowCIDR | default list -}}
{{- if or (not (kindIs "slice" $cidrs)) (eq (len $cidrs) 0) -}}
{{- fail "artemis: externalAccess.inboundAllowCIDR must list at least one address range, e.g. [203.0.113.0/24] or [0.0.0.0/0]." -}}
{{- end -}}
{{- range $cidrs -}}
{{- if not (regexMatch "^(([0-9]{1,3}[.]){3}[0-9]{1,3}|[0-9a-fA-F:]*:[0-9a-fA-F:]*)/[0-9]{1,3}$" (toString .)) -}}
{{- fail (printf "artemis: externalAccess.inboundAllowCIDR entry %q is not an address range in CIDR form, e.g. 203.0.113.0/24." (toString .)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
queues: anycast queue names, written into broker.properties keys.
*/}}
{{- define "artemis.validateQueues" -}}
{{- $q := .Values.queues | default list -}}
{{- if not (kindIs "slice" $q) -}}
{{- fail (printf "artemis: queues must be a list of queue names, e.g. [orders] (got %v)." $q) -}}
{{- end -}}
{{- $seen := dict -}}
{{- range $q -}}
{{- if not (regexMatch "^[A-Za-z0-9_.-]+$" (toString .)) -}}
{{- fail (printf "artemis: queue name %q may only contain letters, digits, '.', '_' and '-'." (toString .)) -}}
{{- end -}}
{{- if hasKey $seen (toString .) -}}
{{- fail (printf "artemis: queue %q is listed more than once in queues." (toString .)) -}}
{{- end -}}
{{- $_ := set $seen (toString .) true -}}
{{- end -}}
{{- end -}}

{{/*
Mirror settings: the catch-up timeout, the mode, the active-passive primary
(one of the listed locations) and the takeover delay.
*/}}
{{- define "artemis.validateMirror" -}}
{{- if eq (len .Values.locations) 2 -}}
{{- if not .Values.mirror.credentialsSecretName -}}
{{- fail "artemis: mirror.credentialsSecretName is required with two locations -- it names the `dictionary` secret (username, password) the mirror between the two brokers logs in with. Create that secret BEFORE installing or upgrading; see Prerequisites in the README." -}}
{{- end -}}
{{- if eq (toString .Values.mirror.credentialsSecretName) (toString .Values.credentialsSecretName) -}}
{{- fail "artemis: mirror.credentialsSecretName must name its own secret, not the admin's credentialsSecretName: the mirror login is never handed to clients and has no console or management rights." -}}
{{- end -}}
{{- range $i, $a := .Values.applicationUsers | default list -}}
{{- if and (kindIs "map" $a) (eq (toString $a.secretName) (toString $.Values.mirror.credentialsSecretName)) -}}
{{- fail (printf "artemis: applicationUsers[%d] uses the mirror's secret %q; give each application its own secret." $i (toString $a.secretName)) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- $t := toString .Values.mirror.catchUpTimeoutSeconds -}}
{{- if or (not (regexMatch "^[0-9]+$" $t)) (lt (int $t) 30) (gt (int $t) 1800) -}}
{{- fail (printf "artemis: mirror.catchUpTimeoutSeconds must be a whole number of seconds from 30 to 1800 (got %v)." .Values.mirror.catchUpTimeoutSeconds) -}}
{{- end -}}
{{- if not (has (toString .Values.mirror.mode) (list "active-passive" "active-active")) -}}
{{- fail (printf "artemis: mirror.mode must be active-passive or active-active (got %v)." .Values.mirror.mode) -}}
{{- end -}}
{{- $k := toString .Values.mirror.takeoverSeconds -}}
{{- if or (not (regexMatch "^[0-9]+$" $k)) (lt (int $k) 30) (gt (int $k) 1800) -}}
{{- fail (printf "artemis: mirror.takeoverSeconds must be a whole number of seconds from 30 to 1800 (got %v)." .Values.mirror.takeoverSeconds) -}}
{{- end -}}
{{- if not (kindIs "bool" .Values.mirror.sync) -}}
{{- fail (printf "artemis: mirror.sync must be true or false (got %v)." .Values.mirror.sync) -}}
{{- end -}}
{{- if and .Values.replication.enabled (eq (len .Values.locations) 2) (not .Values.mirror.proxyImage) -}}
{{- fail "artemis: mirror.proxyImage is required with replication and two locations: it is the image of the mirror-proxy sidecar (default haproxy:3.2.28)." -}}
{{- end -}}
{{- if .Values.mirror.primary -}}
{{- $names := list }}{{ range .Values.locations }}{{ $names = append $names (toString .name) }}{{ end -}}
{{- if not (has (toString .Values.mirror.primary) $names) -}}
{{- fail (printf "artemis: mirror.primary %q is not one of the listed locations (%s). Name one of them, or leave it empty for the first." .Values.mirror.primary (join ", " $names)) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
internalAccess.type: `none` is not offered -- it would break the mirror and
leave a broker no client can reach.
*/}}
{{- define "artemis.validateAccess" -}}
{{- if not (has .Values.internalAccess.type (list "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "artemis: internalAccess.type must be one of same-gvc, same-org, workload-list (got %v)." .Values.internalAccess.type) -}}
{{- end -}}
{{- end -}}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "artemis.validateSnapshots" -}}
{{- $s := toString .Values.volumeset.snapshots.schedule -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" (trim $s)) -}}
{{- fail (printf "artemis: volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Single aggregate validator. Invoked once, from identity.yaml, which is
unconditionally rendered -- so `is validation still wired up?` is one grep.
*/}}
{{- define "artemis.validate" -}}
{{- include "artemis.validateNoGvcKey" . -}}
{{- include "artemis.validateLocations" . -}}
{{- include "artemis.validateCredentials" . -}}
{{- include "artemis.validateApplicationUsers" . -}}
{{- include "artemis.validateResources" . -}}
{{- include "artemis.validateLegacyHa" . -}}
{{- include "artemis.validateReplication" . -}}
{{- include "artemis.validateMirror" . -}}
{{- include "artemis.validateExternalAccess" . -}}
{{- include "artemis.validateQueues" . -}}
{{- include "artemis.validateAccess" . -}}
{{- include "artemis.validateSnapshots" . -}}
{{- end -}}
