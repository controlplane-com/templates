{{/*
Release name
*/}}
{{- define "redpanda.name" -}}
{{- printf "%s" .Release.Name -}}
{{- end }}

{{/*
Broker cluster workload name
*/}}
{{- define "redpanda.clusterName" -}}
{{- printf "%s-%s" (include "redpanda.name" .) .Values.redpanda.name -}}
{{- end }}

{{/*
Console workload name
*/}}
{{- define "redpanda.consoleName" -}}
{{- printf "%s-%s" (include "redpanda.name" .) .Values.redpanda_console.name -}}
{{- end }}

{{/*
Default replication factor: min(3, replicas). Redpanda rejects a replication factor greater
than the number of brokers, so we clamp to the cluster size.
*/}}
{{- define "redpanda.defaultReplicationFactor" -}}
{{- $replicas := .Values.redpanda.replicas | int -}}
{{- if lt $replicas 3 -}}{{ $replicas }}{{- else -}}3{{- end -}}
{{- end }}

{{/*
Console startup-script secret name. The console config file carries SASL credentials,
so it is assembled inside the container from injected secrets rather than rendered by
Helm — see secret-console-init.yaml.
*/}}
{{- define "redpanda.secret.consoleInit.name" -}}
{{- printf "%s-console-init" (include "redpanda.name" .) -}}
{{- end }}

{{/*
Top-level validation — included by identity.yaml, which always renders.
*/}}
{{- define "redpanda.validate" -}}
{{- include "redpanda.validateResourceKnobs" . -}}
{{- include "redpanda.validateReplicas" . -}}
{{- include "redpanda.validateAuth" . -}}
{{- include "redpanda.validateAcl" . -}}
{{- include "redpanda.validateBrokerAccess" . -}}
{{- include "redpanda.validateConsoleAccess" . -}}
{{- end }}

{{/*
A firewall CIDR value as a list of trimmed entries. Accepts the comma-separated
string the chart has always taken (and the wizard writes) or a YAML list, so a
quoted, spaced or listed value is read the same way by the render and by the
validation below.
*/}}
{{- define "redpanda.cidrList" -}}
{{- $out := list -}}
{{- $v := . -}}
{{- if kindIs "slice" $v -}}
{{- range $v -}}{{- $t := trim (toString .) -}}{{- if $t -}}{{- $out = append $out $t -}}{{- end -}}{{- end -}}
{{- else if $v -}}
{{- range (splitList "," (toString $v)) -}}{{- $t := trim . -}}{{- if $t -}}{{- $out = append $out $t -}}{{- end -}}{{- end -}}
{{- end -}}
{{- toJson $out -}}
{{- end }}

{{/*
acl.allowEveryoneIfNoAclFound was removed in 2.0.0. It wrote
kafka_api_allow_everyone_if_no_acl_is_set_on_client_request, which is not a
Redpanda property (an Apache Kafka broker setting): Redpanda ignored it, so a
user with no matching ACL was always denied. false is accepted (it changes
nothing); true is refused because it never did what it says. Compared as a
string, so a quoted "true" / "false" behaves like the boolean, as in the wizard.
*/}}
{{- define "redpanda.validateAcl" -}}
{{- if eq (toString (((.Values.redpanda).acl).allowEveryoneIfNoAclFound)) "true" -}}
{{- fail "redpanda: redpanda.acl.allowEveryoneIfNoAclFound was REMOVED in 2.0.0. Redpanda has no such setting and never applied it: a SASL user with no matching ACL is always denied. Remove the key and grant access with `rpk security acl create` (or list the user in redpanda.auth.superusers)." -}}
{{- end -}}
{{- end }}

{{/*
Broker public inbound. The brokers' public firewall exists for external Kafka
(listeners.kafka.external), where every client needs a SASL login over TLS, so
any range is allowed there. Without external Kafka the list has no purpose and
would open the broker workload, which also serves the Admin API and Schema
Registry, so a whole-internet range is refused.
*/}}
{{- define "redpanda.validateBrokerAccess" -}}
{{- $fw := (.Values.redpanda).firewall | default dict -}}
{{- if not .Values.redpanda.listeners.kafka.external -}}
{{- range (include "redpanda.cidrList" $fw.external_inboundAllowCIDR | fromJsonArray) -}}
{{- if hasSuffix "/0" . -}}
{{- fail (printf "redpanda: redpanda.firewall.external_inboundAllowCIDR entry %q opens the brokers to the whole internet, and external Kafka access (redpanda.listeners.kafka.external) is off, so nothing outside Control Plane needs it. Remove the entry, or turn on external Kafka access and list your clients' ranges." .) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Console public inbound. The console has no login of its own (an Enterprise
feature), so redpanda_console.firewall.external_inboundAllowCIDR is its only
protection: every entry must be a specific IPv4 or IPv6 range with a prefix,
never a whole-internet range. Same checks as temporal's validateUiAccess. A
disabled console has no firewall, so the list is not checked then.
*/}}
{{- define "redpanda.validateConsoleAccess" -}}
{{- if (.Values.redpanda_console).enabled -}}
{{- $fw := (.Values.redpanda_console).firewall | default dict -}}
{{- range (include "redpanda.cidrList" $fw.external_inboundAllowCIDR | fromJsonArray) -}}
{{- $c := toString . -}}
{{- $parts := splitList "/" $c -}}
{{- $family := "" -}}
{{- $prefix := -1 -}}
{{- if and (eq (len $parts) 2) (regexMatch "^[0-9]{1,3}$" (last $parts)) -}}
{{- $prefix = atoi (last $parts) -}}
{{- if and (regexMatch "^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])[.]){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])$" (first $parts)) (le $prefix 32) -}}
{{- $family = "v4" -}}
{{- else if and (regexMatch "^(([0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,7}:|([0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|([0-9a-fA-F]{1,4}:){1,5}(:[0-9a-fA-F]{1,4}){1,2}|([0-9a-fA-F]{1,4}:){1,4}(:[0-9a-fA-F]{1,4}){1,3}|([0-9a-fA-F]{1,4}:){1,3}(:[0-9a-fA-F]{1,4}){1,4}|([0-9a-fA-F]{1,4}:){1,2}(:[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:(:[0-9a-fA-F]{1,4}){1,6}|:((:[0-9a-fA-F]{1,4}){1,7}|:))$" (first $parts)) (le $prefix 128) -}}
{{- $family = "v6" -}}
{{- end -}}
{{- end -}}
{{- if not $family -}}
{{- fail (printf "redpanda: redpanda_console.firewall.external_inboundAllowCIDR entry %q is not an IP range. Use an IPv4 or IPv6 address with a prefix length, such as 203.0.113.10/32 or 2001:db8::/48." $c) -}}
{{- end -}}
{{- if eq $prefix 0 -}}
{{- fail (printf "redpanda: redpanda_console.firewall.external_inboundAllowCIDR entry %q opens the console to the whole internet. The console has no login, and whoever opens it acts as the cluster superuser, so this list is its only protection: list specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- if or (and (eq $family "v4") (lt $prefix 8)) (and (eq $family "v6") (lt $prefix 32)) -}}
{{- fail (printf "redpanda: redpanda_console.firewall.external_inboundAllowCIDR entry %q is too broad for a console with no login (IPv4 ranges must be /8 or narrower, IPv6 /32 or narrower). List specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Quote a string for a POSIX shell: single quotes, with each embedded ' written
as '\''. Used for chart values written into the broker scripts.
*/}}
{{- define "redpanda.shQuote" -}}
{{- printf "'%s'" (replace "'" "'\\''" (toString .)) -}}
{{- end }}

{{/*
Validate replica count — Raft consensus requires an odd number for quorum.
*/}}
{{- define "redpanda.validateReplicas" -}}
{{- $replicas := .Values.redpanda.replicas | int -}}
{{- if or (eq $replicas 2) (eq $replicas 4) (gt $replicas 5) -}}
  {{- fail "redpanda.replicas must be 1, 3, or 5 — Raft consensus requires an odd number for quorum." -}}
{{- end -}}
{{- end }}

{{/*
Validate the SASL user list. As of 1.1.0 every user's credentials are a user-created
prerequisite secret, never values — a Kafka SASL password is what applications put in
their client config and what a human pastes into rpk, so it is the product, not
internal plumbing.
*/}}
{{- define "redpanda.validateAuth" -}}
{{- if not .Values.redpanda.auth.users -}}
  {{- fail "At least one entry is required in redpanda.auth.users — the first entry is the cluster superuser the console and internal clients authenticate as." -}}
{{- end -}}
{{- range $i, $u := .Values.redpanda.auth.users -}}
  {{- if hasKey $u "password" -}}
    {{- fail (printf "redpanda.auth.users[%d].password was REMOVED in redpanda 1.1.0. SASL credentials are no longer values: create a `dictionary` secret holding the keys `username` and `password`, and set redpanda.auth.users[%d].credentialsSecretName to its name. See Prerequisites in the README." $i $i) -}}
  {{- end -}}
  {{- if hasKey $u "username" -}}
    {{- fail (printf "redpanda.auth.users[%d].username was REMOVED in redpanda 1.1.0. The username now comes from the `username` key of the `dictionary` secret named by redpanda.auth.users[%d].credentialsSecretName, so that it travels with the password it belongs to. See Prerequisites in the README." $i $i) -}}
  {{- end -}}
  {{- if not $u.credentialsSecretName -}}
    {{- fail (printf "redpanda.auth.users[%d].credentialsSecretName is required — it names the `dictionary` secret holding that SASL user's `username` and `password` keys. Create that secret BEFORE installing; see Prerequisites in the README." $i) -}}
  {{- end -}}
{{- end -}}
{{- end }}

{{/*
Common labels
*/}}
{{- define "redpanda.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
Reject the pre-rename bare cpu/memory keys. Left unguarded they are silently
ignored and the chart falls back to its own default limit — wrong resources
with no signal.
*/}}
{{- define "redpanda.validateResourceKnobs" -}}
{{- if (.Values.redpanda).cpu -}}
{{- fail "redpanda: redpanda.cpu was RENAMED to redpanda.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.redpanda).memory -}}
{{- fail "redpanda: redpanda.memory was RENAMED to redpanda.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.redpanda_console).cpu -}}
{{- fail "redpanda: redpanda_console.cpu was RENAMED to redpanda_console.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.redpanda_console).memory -}}
{{- fail "redpanda: redpanda_console.memory was RENAMED to redpanda_console.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- end -}}
