{{/* Resource Naming */}}

{{/*
Thanos Query Workload Name
*/}}
{{- define "thanos.name" -}}
{{- printf "%s-thanos" .Release.Name }}
{{- end }}

{{/*
Thanos Store Gateway Workload Name
*/}}
{{- define "thanos.store.name" -}}
{{- printf "%s-thanos-store" .Release.Name }}
{{- end }}

{{/*
Thanos Compactor Workload Name
*/}}
{{- define "thanos.compact.name" -}}
{{- printf "%s-thanos-compact" .Release.Name }}
{{- end }}

{{/*
Thanos Identity Name
*/}}
{{- define "thanos.identity.name" -}}
{{- printf "%s-thanos-identity" .Release.Name }}
{{- end }}

{{/*
Thanos Policy Name
*/}}
{{- define "thanos.policy.name" -}}
{{- printf "%s-thanos-policy" .Release.Name }}
{{- end }}

{{/*
Objstore Config Secret Name
*/}}
{{- define "thanos.secret.objstore.name" -}}
{{- printf "%s-thanos-objstore" .Release.Name }}
{{- end }}

{{/*
Store Gateway Cache Volumeset Name
*/}}
{{- define "thanos.store.volume.name" -}}
{{- printf "%s-thanos-store-vs" .Release.Name }}
{{- end }}

{{/*
Compactor Workspace Volumeset Name
*/}}
{{- define "thanos.compact.volume.name" -}}
{{- printf "%s-thanos-compact-vs" .Release.Name }}
{{- end }}


{{/* Storage tier gate */}}

{{/*
Non-empty when the optional object-storage tier (Store Gateway and/or
Compactor) is enabled — gates the objstore secret, policy, and cloud grants.
*/}}
{{- define "thanos.storageEnabled" -}}
{{- if or .Values.storeGateway.enabled .Values.compactor.enabled -}}true{{- end -}}
{{- end }}


{{/* Rendered objstore.yml */}}

{{/*
Thanos-native object storage configuration (storage.md @v0.42.2).
Keyless posture for aws/gcp is deliberate: `aws_sdk_auth: true` hands auth to
the AWS SDK default chain and GCS falls back to Application Default
Credentials — both satisfied by the workload identity's cloud access on
Control Plane. This rendering is the canonical objstore format shared with the
prometheus template's sidecar: both must address the same bucket identically.
*/}}
{{- define "thanos.objstoreConfig" -}}
{{- if eq .Values.storage.type "aws" -}}
type: S3
config:
  bucket: {{ .Values.storage.aws.bucket | quote }}
  endpoint: {{ printf "s3.%s.amazonaws.com" .Values.storage.aws.region | quote }}
  region: {{ .Values.storage.aws.region | quote }}
  aws_sdk_auth: true
{{- else if eq .Values.storage.type "gcp" -}}
type: GCS
config:
  bucket: {{ .Values.storage.gcp.bucket | quote }}
{{- else -}}
type: S3
config:
  bucket: {{ .Values.storage.minio.bucket | quote }}
  endpoint: {{ .Values.storage.minio.endpoint | quote }}
  region: {{ .Values.storage.minio.region | quote }}
  insecure: {{ .Values.storage.minio.insecure }}
  bucket_lookup_type: path
{{- end -}}
{{- end }}


{{/* Validation */}}

{{- define "thanos.validate" -}}
{{- include "thanos.validateObjstoreCreds" . -}}
{{- include "thanos.validateSnapshots" . -}}
{{- if lt (int .Values.replicas) 1 -}}
{{- fail "thanos: replicas must be at least 1" -}}
{{- end -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "thanos: internalAccess.type must be none, same-gvc, same-org, or workload-list — got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- range .Values.stores -}}
{{- if contains "://" . -}}
{{- fail (printf "thanos: stores entries must be host:port with NO scheme — got '%s'" .) -}}
{{- end -}}
{{- if not (contains ":" .) -}}
{{- fail (printf "thanos: stores entries must be host:port (gRPC Store API, typically :10901) — got '%s'" .) -}}
{{- end -}}
{{- end -}}
{{- range $res, $val := (pick .Values.compactor.retention "raw" "fiveMinutes" "oneHour") -}}
{{- if not (regexMatch "^[0-9]+(ms|s|m|h|d|w|y)$" (printf "%v" $val)) -}}
{{- fail (printf "thanos: compactor.retention.%s must be a duration like 0d, 2w, 1y — got '%v'" $res $val) -}}
{{- end -}}
{{- end -}}
{{- if or .Values.storeGateway.enabled .Values.compactor.enabled -}}
{{- if not (has .Values.storage.type (list "aws" "gcp" "minio")) -}}
{{- fail (printf "thanos: storage.type must be aws, gcp, or minio — got '%s'" .Values.storage.type) -}}
{{- end -}}
{{- if eq .Values.storage.type "aws" -}}
{{- $a := .Values.storage.aws -}}
{{- if not $a.bucket -}}{{- fail "thanos: storage.aws.bucket is required (the bucket must already exist)" -}}{{- end -}}
{{- if not $a.region -}}{{- fail "thanos: storage.aws.region is required" -}}{{- end -}}
{{- if not $a.cloudAccountName -}}{{- fail "thanos: storage.aws.cloudAccountName is required — AWS access is keyless via a Control Plane cloud account" -}}{{- end -}}
{{- if not $a.policyName -}}{{- fail "thanos: storage.aws.policyName is required (a custom IAM policy granting bucket access)" -}}{{- end -}}
{{- else if eq .Values.storage.type "gcp" -}}
{{- $g := .Values.storage.gcp -}}
{{- if not $g.bucket -}}{{- fail "thanos: storage.gcp.bucket is required (the bucket must already exist)" -}}{{- end -}}
{{- if not $g.cloudAccountName -}}{{- fail "thanos: storage.gcp.cloudAccountName is required — GCS access is keyless via a Control Plane cloud account" -}}{{- end -}}
{{- else -}}
{{- $m := .Values.storage.minio -}}
{{- if not $m.endpoint -}}{{- fail "thanos: storage.minio.endpoint is required (host:port, no scheme)" -}}{{- end -}}
{{- if contains "://" $m.endpoint -}}{{- fail (printf "thanos: storage.minio.endpoint must be host:port with NO scheme — got '%s'" $m.endpoint) -}}{{- end -}}
{{- if not $m.bucket -}}{{- fail "thanos: storage.minio.bucket is required" -}}{{- end -}}
{{- if not $m.credentialsSecretName -}}{{- fail "thanos: minio.credentialsSecretName is required — it names the `dictionary` secret holding `accessKey` and `secretKey`. Create it BEFORE installing." -}}{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}


{{/*
Query external access (2.0.0). Query's UI and PromQL API have no login of their
own, so publicAccess.allowedCIDRs is their only protection: every entry must be
a specific IPv4 or IPv6 range with a prefix, never a whole-internet range. The
1.x on/off switch (publicAccess.enabled: true opened 0.0.0.0/0) is refused with
its replacement named.
*/}}
{{- define "thanos.validatePublicAccess" -}}
{{- if and (hasKey (.Values.publicAccess | default dict) "enabled") (eq (toString .Values.publicAccess.enabled) "true") -}}
{{- fail "thanos: publicAccess.enabled was removed in 2.0.0. It opened Query, which has no login, to the whole internet. Delete publicAccess.enabled from your values file and list the IP ranges that may reach Query there instead, such as publicAccess: {allowedCIDRs: [203.0.113.10/32]}. Leave the list empty to keep Query internal-only. See \"Upgrading to 2.0.0\" in the README." -}}
{{- end -}}
{{- $cidrs := (.Values.publicAccess).allowedCIDRs | default list -}}
{{- if not (kindIs "slice" $cidrs) -}}
{{- fail (printf "thanos: publicAccess.allowedCIDRs must be a list of IP ranges such as [\"203.0.113.10/32\"], got %v" $cidrs) -}}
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
{{- fail (printf "thanos: publicAccess.allowedCIDRs entry %q is not an IP range. Use an IPv4 or IPv6 address with a prefix length, such as 203.0.113.10/32 or 2001:db8::/48." $c) -}}
{{- end -}}
{{- if eq $prefix 0 -}}
{{- fail (printf "thanos: publicAccess.allowedCIDRs entry %q opens Query to the whole internet. Query has no login of its own, so this list is its only protection: list specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- if or (and (eq $family "v4") (lt $prefix 8)) (and (eq $family "v6") (lt $prefix 32)) -}}
{{- fail (printf "thanos: publicAccess.allowedCIDRs entry %q is too broad for an endpoint with no login (IPv4 ranges must be /8 or narrower, IPv6 /32 or narrower). List specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- end -}}
{{- end }}


{{/* A volume snapshot schedule runs at most hourly: a 5-field cron with a single fixed minute. */}}
{{- define "thanos.validateSnapshots" -}}
{{- range $c := list "storeGateway" "compactor" -}}
{{- $s := trim (toString ((index $.Values $c).volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "thanos: %s.volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $c $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end -}}


{{/* Labeling */}}

{{/*
Common tags
*/}}
{{- define "thanos.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
MinIO object-storage credentials moved to a prerequisite secret. They are passed as
AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY rather than written into the config file,
because a cpln:// reference inside a mounted file is never resolved by the platform.
*/}}
{{- define "thanos.validateObjstoreCreds" -}}
{{- if eq .Values.storage.type "minio" -}}
{{- if or (.Values.storage.minio).accessKey (.Values.storage.minio).accessSecret -}}
{{- fail "thanos: minio.accessKey and minio.accessSecret were REMOVED — they are now a `dictionary` secret you create, named by minio.credentialsSecretName, holding the keys `accessKey` and `secretKey`. Delete them from your values." -}}
{{- end -}}
{{- if not (.Values.storage.minio).credentialsSecretName -}}
{{- fail "thanos: minio.credentialsSecretName is required when the object-storage type is 'minio' — it names the `dictionary` secret holding `accessKey` and `secretKey`. Create it BEFORE installing." -}}
{{- end -}}
{{- end -}}
{{- end -}}
