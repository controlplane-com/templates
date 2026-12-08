{{/*
Base name → {release}-spark
*/}}
{{- define "spark.name" -}}
{{- printf "%s-spark" .Release.Name -}}
{{- end -}}

{{- define "spark.master.name" -}}
{{- printf "%s-spark-master" .Release.Name -}}
{{- end -}}

{{- define "spark.worker.name" -}}
{{- printf "%s-spark-worker" .Release.Name -}}
{{- end -}}

{{- define "spark.connect.name" -}}
{{- printf "%s-spark-connect" .Release.Name -}}
{{- end -}}

{{- define "spark.history.name" -}}
{{- printf "%s-spark-history" .Release.Name -}}
{{- end -}}

{{- define "spark.secret.conf.name" -}}
{{- printf "%s-spark-conf" .Release.Name -}}
{{- end -}}

{{- define "spark.identity.name" -}}
{{- printf "%s-spark-identity" .Release.Name -}}
{{- end -}}

{{- define "spark.policy.name" -}}
{{- printf "%s-spark-policy" .Release.Name -}}
{{- end -}}

{{/*
Fully-qualified internal DNS of the master (CLAUDE.md: short name is unreliable).
*/}}
{{- define "spark.master.fqdn" -}}
{{- printf "%s.%s.cpln.local" (include "spark.master.name" .) .Values.global.cpln.gvc -}}
{{- end -}}

{{/*
The spark:// URL workers and drivers register with.
*/}}
{{- define "spark.master.url" -}}
{{- printf "spark://%s:7077" (include "spark.master.fqdn" .) -}}
{{- end -}}

{{/*
Tags — delegate to cpln-common.
*/}}
{{- define "spark.tags" -}}
{{- include "cpln-common.tags" . -}}
{{- end -}}

{{/*
Validation of required fields / enum checks.
*/}}
{{- define "spark.validate" -}}
{{- if not .Values.global.cpln.gvc -}}
{{- fail "global.cpln.gvc is required (injected at install time)" -}}
{{- end -}}
{{- $providers := list "aws" "gcp" -}}
{{- if .Values.historyServer.enabled -}}
{{- if not (has .Values.storage.provider $providers) -}}
{{- fail "storage.provider must be one of: aws, gcp" -}}
{{- end -}}
{{- if not .Values.storage.bucket -}}
{{- fail "storage.bucket is required when historyServer.enabled" -}}
{{- end -}}
{{- if not .Values.storage.cloudAccountName -}}
{{- fail "storage.cloudAccountName is required when historyServer.enabled" -}}
{{- end -}}
{{- end -}}
{{- $accessTypes := list "same-gvc" "same-org" "workload-list" -}}
{{- if not (has .Values.internalAccess.type $accessTypes) -}}
{{- fail "internalAccess.type must be one of: same-gvc, same-org, workload-list" -}}
{{- end -}}
{{- include "spark.validatePublicAccess" . -}}
{{- end -}}

{{/*
"true" when the Web UIs are reachable from outside Control Plane (a non-empty
publicAccess.allowedCIDRs), "" otherwise.
*/}}
{{- define "spark.public" -}}
{{- if (.Values.publicAccess).allowedCIDRs -}}true{{- end -}}
{{- end -}}

{{/*
Web UI external access. Spark's Web UIs have no login of their own, so
publicAccess.allowedCIDRs is their only protection: every entry must be a
specific IPv4 or IPv6 range with a prefix, never a whole-internet range.
publicAccess.enabled (1.x) opened the UIs to 0.0.0.0/0 and is refused with its
replacement. While the UIs are public the template turns off the UI actions
(kill, worker decommission) and refuses sparkDefaults that turn them back on or
enable the unauthenticated REST submission server.
*/}}
{{- define "spark.validatePublicAccess" -}}
{{- if eq (toString (.Values.publicAccess).enabled) "true" -}}
{{- fail "spark: publicAccess.enabled was removed in 2.0.0. It opened the Master and History Web UIs, which have no login, to the whole internet. Remove it from your values file and list the IP ranges that may open the UIs under publicAccess.allowedCIDRs instead (for example 203.0.113.10/32, your office or VPN egress address), or leave that list empty and use cpln port-forward. See \"Upgrading to 2.0.0\" in the README." -}}
{{- end -}}
{{- $cidrs := (.Values.publicAccess).allowedCIDRs | default list -}}
{{- if not (kindIs "slice" $cidrs) -}}
{{- fail (printf "spark: publicAccess.allowedCIDRs must be a list of IP ranges such as [\"203.0.113.10/32\"], got %v" $cidrs) -}}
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
{{- fail (printf "spark: publicAccess.allowedCIDRs entry %q is not an IP range. Use an IPv4 or IPv6 address with a prefix length, such as 203.0.113.10/32 or 2001:db8::/48." $c) -}}
{{- end -}}
{{- if eq $prefix 0 -}}
{{- fail (printf "spark: publicAccess.allowedCIDRs entry %q opens the Web UIs to the whole internet. Spark's Web UIs have no login, so this list is their only protection: list specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- if or (and (eq $family "v4") (lt $prefix 8)) (and (eq $family "v6") (lt $prefix 32)) -}}
{{- fail (printf "spark: publicAccess.allowedCIDRs entry %q is too broad for Web UIs with no login (IPv4 ranges must be /8 or narrower, IPv6 /32 or narrower). List specific ranges, such as your office or VPN egress address (/32)." $c) -}}
{{- end -}}
{{- end -}}
{{- if $cidrs -}}
{{- $sd := .Values.sparkDefaults | default dict -}}
{{- if and (hasKey $sd "spark.ui.killEnabled") (ne (lower (toString (index $sd "spark.ui.killEnabled"))) "false") -}}
{{- fail "spark: sparkDefaults sets spark.ui.killEnabled while publicAccess.allowedCIDRs makes the Web UIs public. The template turns it off so a visitor cannot kill applications; remove it from sparkDefaults." -}}
{{- end -}}
{{- if and (hasKey $sd "spark.master.ui.decommission.allow.mode") (ne (upper (toString (index $sd "spark.master.ui.decommission.allow.mode"))) "DENY") -}}
{{- fail "spark: sparkDefaults sets spark.master.ui.decommission.allow.mode while publicAccess.allowedCIDRs makes the Web UIs public. The template sets it to DENY so a visitor cannot decommission workers; remove it from sparkDefaults." -}}
{{- end -}}
{{- if and (hasKey $sd "spark.master.rest.enabled") (ne (lower (toString (index $sd "spark.master.rest.enabled"))) "false") -}}
{{- fail "spark: sparkDefaults sets spark.master.rest.enabled while publicAccess.allowedCIDRs makes the Web UIs public. The REST submission server runs any submitted job with no login; remove it from sparkDefaults." -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{/*
Explicit classpath of the boot-prelude connector jars (matches the filenames the
prelude downloads). Used for spark.{driver,executor}.extraClassPath so a
spark-submit run in a fresh exec shell can load the S3A/GCS classes. Explicit
paths (not a dir/* glob) avoid extraClassPath glob-expansion ambiguity.
*/}}
{{- define "spark.extraJarsCp" -}}
{{- $d := "/opt/spark/work-dir/extra-jars" -}}
{{- if eq .Values.storage.provider "aws" -}}
{{- printf "%s/hadoop-aws-3.4.1.jar:%s/aws-sdk-bundle-2.24.6.jar" $d $d -}}
{{- else if eq .Values.storage.provider "gcp" -}}
{{- printf "%s/gcs-connector-hadoop3-2.2.29-shaded.jar" $d -}}
{{- end -}}
{{- end -}}

{{/*
Boot prelude: emitted into every workload's launch script. Downloads the S3A/GCS
connector jars into a uid-185-writable dir and appends them to SPARK_DIST_CLASSPATH
(honored by spark-class for all daemons AND drivers). Only rendered when the History
Server is enabled — the default install needs no object-storage connectors.
Fails fast on a 404 / truncated download so a bad pin surfaces at boot.
*/}}
{{- define "spark.jarPrelude" -}}
{{- if .Values.historyServer.enabled }}
EXTRA=/opt/spark/work-dir/extra-jars
mkdir -p "$EXTRA"
dl() {
  url="$1"; out="$EXTRA/$2"; min="$3"
  if [ ! -s "$out" ]; then
    echo "[spark-prelude] downloading $2"
    curl -fSL --retry 3 --retry-delay 5 -o "$out" "$url" || { echo "[spark-prelude] FATAL: download failed $url"; exit 1; }
  fi
  sz=$(wc -c < "$out")
  if [ "$sz" -lt "$min" ]; then echo "[spark-prelude] FATAL: $2 too small ($sz bytes) — check the pin"; exit 1; fi
  echo "[spark-prelude] ok $2 ($sz bytes)"
}
{{- if eq .Values.storage.provider "aws" }}
dl https://repo1.maven.org/maven2/org/apache/hadoop/hadoop-aws/3.4.1/hadoop-aws-3.4.1.jar hadoop-aws-3.4.1.jar 500000
dl https://repo1.maven.org/maven2/software/amazon/awssdk/bundle/2.24.6/bundle-2.24.6.jar aws-sdk-bundle-2.24.6.jar 400000000
{{- end }}
{{- if eq .Values.storage.provider "gcp" }}
dl https://repo1.maven.org/maven2/com/google/cloud/bigdataoss/gcs-connector/hadoop3-2.2.29/gcs-connector-hadoop3-2.2.29-shaded.jar gcs-connector-hadoop3-2.2.29-shaded.jar 20000000
{{- end }}
export SPARK_DIST_CLASSPATH="$(ls $EXTRA/*.jar | tr '\n' ':')${SPARK_DIST_CLASSPATH:-}"
{{- end }}
{{- end -}}
