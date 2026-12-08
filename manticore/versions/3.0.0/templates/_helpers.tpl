{{/* Resource Naming */}}

{{/*
Manticore Workload Name
*/}}
{{- define "manticore.name" -}}
{{- printf "%s-manticore" .Release.Name }}
{{- end }}

{{/*
Manticore Orchestrator Job Workload Name
*/}}
{{- define "manticore.orchestratorJobName" -}}
{{- printf "%s-orchestrator-job" .Release.Name }}
{{- end }}

{{/*
Manticore Orchestrator API Workload Name
*/}}
{{- define "manticore.orchestratorAPIName" -}}
{{- printf "%s-orchestrator-api" .Release.Name }}
{{- end }}

{{/*
Manticore UI Workload Name
*/}}
{{- define "manticore.UIName" -}}
{{- printf "%s-ui" .Release.Name }}
{{- end }}

{{/*
Manticore Backup Workload Name
*/}}
{{- define "manticore.backupName" -}}
{{- printf "%s-manticore-backup" .Release.Name }}
{{- end }}

{{/*
Manticore Load Test Workload Name
*/}}
{{- define "manticore.loadTestName" -}}
{{- printf "%s-load-test" .Release.Name }}
{{- end }}

{{/*
Manticore Load Test Controller Workload Name
*/}}
{{- define "manticore.loadTestControllerName" -}}
{{- printf "%s-load-test-controller" .Release.Name }}
{{- end }}

{{/*
Manticore Secret Config Name
*/}}
{{- define "manticore.secretConfigName" -}}
{{- printf "%s-manticore-config" .Release.Name }}
{{- end }}

{{/*
Manticore Secret Startup Name
*/}}
{{- define "manticore.secretStartupName" -}}
{{- printf "%s-manticore-startup" .Release.Name }}
{{- end }}

{{/*
Manticore Secret Schema Config Name
*/}}
{{- define "manticore.secretSchemaConfigName" -}}
{{- printf "%s-manticore-schema" .Release.Name }}
{{- end }}

{{/*
Manticore Agent Token Secret Name (USER-SUPPLIED prerequisite secret, not created by this chart)
*/}}
{{- define "manticore.agentTokenSecretName" -}}
{{- required "orchestrator.agent.tokenSecretName is required — it names an opaque secret that must exist BEFORE install" .Values.orchestrator.agent.tokenSecretName }}
{{- end }}

{{/*
Manticore Secret K6 Script Name
*/}}
{{- define "manticore.secretK6ScriptName" -}}
{{- printf "%s-manticore-k6-script" .Release.Name }}
{{- end }}

{{/*
Manticore Identity Name
*/}}
{{- define "manticore.identityName" -}}
{{- printf "%s-manticore-identity" .Release.Name }}
{{- end }}

{{/*
Manticore Orchestrator Identity Name
*/}}
{{- define "manticore.orchestratorIdentityName" -}}
{{- printf "%s-manticore-orchestrator-identity" .Release.Name }}
{{- end }}

{{/*
Manticore Orchestrator Job Identity Name
*/}}
{{- define "manticore.orchestratorJobIdentityName" -}}
{{- printf "%s-manticore-orchestrator-job-identity" .Release.Name }}
{{- end }}

{{/*
Manticore Load Test Identity Name
*/}}
{{- define "manticore.loadTestIdentityName" -}}
{{- printf "%s-manticore-load-test-identity" .Release.Name }}
{{- end }}

{{/*
Manticore Load Test Controller Identity Name
*/}}
{{- define "manticore.loadTestControllerIdentityName" -}}
{{- printf "%s-manticore-load-test-controller-identity" .Release.Name }}
{{- end }}

{{/*
Manticore Backup Identity Name
*/}}
{{- define "manticore.backupIdentityName" -}}
{{- printf "%s-manticore-backup-identity" .Release.Name }}
{{- end }}

{{/*
Manticore Config Policy Name
*/}}
{{- define "manticore.configPolicyName" -}}
{{- printf "%s-manticore-config-policy" .Release.Name }}
{{- end }}

{{/*
Manticore Exec Policy Name
*/}}
{{- define "manticore.execPolicyName" -}}
{{- printf "%s-manticore-exec-policy" .Release.Name }}
{{- end }}

{{/*
Manticore Orchestrator Policy Name
*/}}
{{- define "manticore.orchestratorPolicyName" -}}
{{- printf "%s-manticore-orchestrator-policy" .Release.Name }}
{{- end }}

{{/*
Manticore Load Test Policy Name
*/}}
{{- define "manticore.loadTestPolicyName" -}}
{{- printf "%s-manticore-load-test-policy" .Release.Name }}
{{- end }}

{{/*
Manticore Load Test Controller Policy Name
*/}}
{{- define "manticore.loadTestControllerPolicyName" -}}
{{- printf "%s-manticore-load-test-controller-policy" .Release.Name }}
{{- end }}

{{/*
Manticore Volume Set Name
*/}}
{{- define "manticore.volumeName" -}}
{{- printf "%s-manticore-vs" .Release.Name }}
{{- end }}

{{/*
Manticore Shared Volume Set Name
*/}}
{{- define "manticore.sharedVolumeName" -}}
{{- printf "%s-manticore-vs-shared" .Release.Name }}
{{- end }}


{{/* Functions */}}

{{/*
Generate JSON mapping of table names to CSV paths for orchestrator.
csvPath accepts a single string or a list for multi-segment tables.
Output (single):  {"addresses":"imports/addresses/data.csv"}
Output (multi):   {"addresses":["imports/addresses/data_1.csv","imports/addresses/data_2.csv"]}
*/}}
{{- define "manticore.tablesConfigJSON" -}}
{{- $config := dict -}}
{{- range . -}}
{{- $_ := set $config .name .csvPath -}}
{{- end -}}
{{- $config | toJson -}}
{{- end }}

{{/*
Chart-level validation: removed-key guards plus table validation.
The guards exist because 2.1.0 is a clean break — a user carrying 2.0.x values
forward would otherwise silently ship a public admin UI or an ignored token.
*/}}
{{- define "manticore.validate" -}}
{{- include "manticore.validateResourceKnobs" . -}}
{{- if hasKey .Values.orchestrator.agent "token" -}}
{{- fail "orchestrator.agent.token was REMOVED in manticore 2.1.0. The bearer token is now a prerequisite opaque secret you create before install; set orchestrator.agent.tokenSecretName to its name instead. See the README Prerequisites section." -}}
{{- end -}}
{{- if hasKey .Values.orchestrator.ui "allowExternalAccess" -}}
{{- fail "orchestrator.ui.allowExternalAccess was REMOVED in manticore 2.1.0. Use orchestrator.ui.publicAccess.allowedCIDRs instead (a list of the IP ranges that may open the UI); the UI has no authentication of its own and publishing it exposes full cluster admin." -}}
{{- end -}}
{{- include "manticore.validateUiAccess" . -}}
{{- include "manticore.validateTables" . -}}
{{- end }}

{{/*
Web UI external access. The UI has no login of its own and attaches the admin
token to every request, so orchestrator.ui.publicAccess.allowedCIDRs is its only
protection: every entry must be a specific IPv4 or IPv6 range with a prefix,
never a whole-internet range. The 2.x boolean publicAccess.enabled opened the UI
to 0.0.0.0/0; a release still carrying it as true is refused rather than
silently closed or opened. The optional domain only routes to the UI and the
orchestrator API, so it needs the list too.
*/}}
{{- define "manticore.validateUiAccess" -}}
{{- $pa := .Values.orchestrator.ui.publicAccess | default dict -}}
{{- if not (kindIs "map" $pa) -}}
{{- fail "manticore: orchestrator.ui.publicAccess must be a map with an allowedCIDRs list, such as {allowedCIDRs: [\"203.0.113.10/32\"]}." -}}
{{- end -}}
{{- if eq (toString (index $pa "enabled")) "true" -}}
{{- fail "manticore: orchestrator.ui.publicAccess.enabled was REMOVED in manticore 3.0.0. It opened the Web UI, which has no login and acts with the admin token, to the whole internet (0.0.0.0/0). Remove publicAccess.enabled from your values file and list the IP ranges that may open the UI under orchestrator.ui.publicAccess.allowedCIDRs instead (for example 203.0.113.10/32, your office or VPN egress address). Leave the list empty to make the UI internal-only and reach it with cpln port-forward. See \"Upgrading\" in the README." -}}
{{- end -}}
{{- $cidrs := $pa.allowedCIDRs | default list -}}
{{- if not (kindIs "slice" $cidrs) -}}
{{- fail (printf "manticore: orchestrator.ui.publicAccess.allowedCIDRs must be a list of IP ranges such as [\"203.0.113.10/32\"], got %v" $cidrs) -}}
{{- end -}}
{{- if and .Values.domain.enabled (not $cidrs) -}}
{{- fail "manticore: domain.enabled routes the custom domain to the Web UI, but orchestrator.ui.publicAccess.allowedCIDRs is empty, so no address may reach it. List the IP ranges that may open the UI, or turn the domain off." -}}
{{- end -}}
{{- range $cidrs -}}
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
{{- fail (printf "manticore: orchestrator.ui.publicAccess.allowedCIDRs entry %q is not an IP range. Use an IPv4 or IPv6 address with a prefix length, such as 203.0.113.10/32 or 2001:db8::/48." $c) -}}
{{- end -}}
{{- if eq $prefix 0 -}}
{{- fail (printf "manticore: orchestrator.ui.publicAccess.allowedCIDRs entry %q opens the Web UI to the whole internet. The UI has no login and acts with the admin token, so this list is its only protection: list specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- if or (and (eq $family "v4") (lt $prefix 8)) (and (eq $family "v6") (lt $prefix 32)) -}}
{{- fail (printf "manticore: orchestrator.ui.publicAccess.allowedCIDRs entry %q is too broad for a UI with no login (IPv4 ranges must be /8 or narrower, IPv6 /32 or narrower). List specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Validate that each table's csvPath length matches its config.segmentCount.
csvPath may be a single string (segmentCount must be 1) or a list (length must equal segmentCount).
*/}}
{{- define "manticore.validateTables" -}}
{{- range .Values.tables -}}
{{- $tableName := .name -}}
{{- $segmentCount := .config.segmentCount | int -}}
{{- if kindIs "slice" .csvPath -}}
  {{- $csvCount := len .csvPath -}}
  {{- if ne $csvCount $segmentCount -}}
    {{- fail (printf "Table %q: csvPath has %d entries but segmentCount is %d — they must match." $tableName $csvCount $segmentCount) -}}
  {{- end -}}
{{- else -}}
  {{- if ne $segmentCount 1 -}}
    {{- fail (printf "Table %q: csvPath is a single string but segmentCount is %d — it must be 1 when csvPath is a single value." $tableName $segmentCount) -}}
  {{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
Calculate total load test duration in seconds (duration + buffer)
Parses duration strings like "5m", "1h", "30s"
*/}}
{{- define "loadTest.totalDurationSeconds" -}}
{{- $duration := .Values.loadTest.duration -}}
{{- $buffer := .Values.loadTest.controller.testDurationBuffer | int -}}
{{- $seconds := 0 -}}
{{- if hasSuffix "s" $duration -}}
  {{- $seconds = trimSuffix "s" $duration | int -}}
{{- else if hasSuffix "m" $duration -}}
  {{- $seconds = mul (trimSuffix "m" $duration | int) 60 -}}
{{- else if hasSuffix "h" $duration -}}
  {{- $seconds = mul (trimSuffix "h" $duration | int) 3600 -}}
{{- end -}}
{{- add $seconds $buffer -}}
{{- end }}


{{/* Labeling */}}

{{/*
Common labels - delegated to cpln-common
*/}}
{{- define "manticore.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
Reject the pre-rename bare cpu/memory keys. Left unguarded they are silently
ignored and the chart falls back to its own default limit — wrong resources
with no signal.
*/}}
{{- define "manticore.validateResourceKnobs" -}}
{{- if (.Values.orchestrator.agent.resources).cpu -}}
{{- fail "manticore: orchestrator.agent.resources.cpu was RENAMED to orchestrator.agent.resources.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.orchestrator.agent.resources).memory -}}
{{- fail "manticore: orchestrator.agent.resources.memory was RENAMED to orchestrator.agent.resources.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- end -}}

{{/*
The platform rejects volume snapshot schedules more frequent than hourly, at
apply time only -- the release would be left half-installed. A schedule runs at
most hourly when its minute field is a single fixed minute.
*/}}
{{- define "manticore.validateSnapshots" -}}
{{- $s := trim (toString (.Values.manticore.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "manticore: manticore.volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
