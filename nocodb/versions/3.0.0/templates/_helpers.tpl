{{/* Resource Naming */}}

{{- define "nocodb.name" -}}
{{- printf "%s-nocodb" .Release.Name }}
{{- end }}

{{- define "nocodb.redis.name" -}}
{{- printf "%s-nocodb-redis" .Release.Name }}
{{- end }}

{{- define "nocodb.storage.volumeset.name" -}}
{{- printf "%s-nocodb-storage" .Release.Name }}
{{- end }}

{{- define "nocodb.redis.volumeset.name" -}}
{{- printf "%s-nocodb-redis-vs" .Release.Name }}
{{- end }}

{{- define "nocodb.identity.name" -}}
{{- printf "%s-nocodb-identity" .Release.Name }}
{{- end }}

{{- define "nocodb.policy.name" -}}
{{- printf "%s-nocodb-policy" .Release.Name }}
{{- end }}


{{/* Dependency Helpers (names are deterministic on .Release.Name — mirror the subchart helpers) */}}

{{/*
Meta-database hostname: the single postgres workload (default) or the HAProxy
leader-only endpoint (HA mode), both on port 5432. Names must match the
dependency charts' own helpers (postgres.name / pg-ha.proxy.name); those
helpers are deterministic on .Release.Name, so the parent duplicates the
derived name (glitchtip/unleash/twenty pattern).
*/}}
{{- define "nocodb.postgres.host" -}}
{{- if .Values.postgresHA.enabled -}}
{{- printf "%s-postgres-ha-proxy.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- else -}}
{{- printf "%s-postgres.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- end }}
{{- end }}

{{/*
Credentials secret of the ACTIVE database — a PREREQUISITE the user creates
(keys: username, password, database). Both database subcharts require it by
name, so NocoDB requires the same secret rather than building one from
plaintext values; the subchart and NocoDB both read it. 1.3.0 and earlier
created it from postgres.credentials.*.
HA path: named by postgresHA.config.credentialsSecretName.
Single-instance path: named by postgres.config.credentialsSecretName.
A subchart value cannot be templated by its parent, so each name is a plain
value that both sides read.
*/}}
{{- define "nocodb.postgres.secret.name" -}}
{{- if .Values.postgresHA.enabled -}}
{{- .Values.postgresHA.config.credentialsSecretName }}
{{- else -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}
{{- end }}

{{/*
Bundled Redis hostname, on port 6379.
*/}}
{{- define "nocodb.redis.host" -}}
{{- printf "%s.%s.cpln.local" (include "nocodb.redis.name" .) .Values.global.cpln.gvc }}
{{- end }}

{{/*
Whether S3 attachment storage authenticates keyless via the AWS cloud account on
the identity (storage.type=s3 with no static-key secret supplied). NocoDB's S3
plugin only sets explicit credentials when both key and secret are present,
otherwise it falls through to the AWS SDK default credential chain.
*/}}
{{- define "nocodb.s3.keyless" -}}
{{- if and (eq .Values.storage.type "s3") (not .Values.storage.s3.auth.secretName) -}}
true
{{- end -}}
{{- end }}

{{/*
Whether NC_SITE_URL must be derived from the platform canonical endpoint at
runtime (no explicit nocodb.siteUrl, public access on). The canonical hostname
shape is not stable and the org alias is not injected as its own variable — it
exists only inside CPLN_GLOBAL_ENDPOINT — so the URL is never assembled at
render time.
*/}}
{{- define "nocodb.siteUrl.derived" -}}
{{- if and (not .Values.nocodb.siteUrl) .Values.publicAccess.enabled -}}
true
{{- end -}}
{{- end }}


{{/*
The bundled database's credentials became a user-created prerequisite secret in
1.4.0: both database subcharts require a pre-existing secret, so NocoDB requires
the same one instead of rendering it from plaintext values. The removed key is
named explicitly so a 1.3.x values file fails at render with its replacement and
the upgrade procedure. No compatibility shims — the version bump IS the migration
path. The old render-time password charset check went with the plaintext value:
the secret is read only at container start, so the README states the URL-safe
constraint instead.
*/}}
{{- define "nocodb.validateDatabaseSecret" -}}
{{- if hasKey .Values.postgres "credentials" -}}
{{- fail "nocodb: postgres.credentials was REMOVED in 1.4.0. The database credentials are now a prerequisite `dictionary` secret you create (keys: username, password, database), named by postgres.config.credentialsSecretName (single-instance mode) or postgresHA.config.credentialsSecretName (HA mode). Upgrading from 1.3.x: create it under a NEW name holding your EXISTING values, set the credentialsSecretName of the mode you use to that name, and remove postgres.credentials — see \"Upgrading from 1.3.x\" in the README." -}}
{{- end -}}
{{- if not (include "nocodb.postgres.secret.name" .) -}}
{{- fail "nocodb: the database credentials secret name is required — set postgres.config.credentialsSecretName (single-instance mode) or postgresHA.config.credentialsSecretName (HA mode) to your pre-created `dictionary` secret holding username, password and database. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}


{{/*
The Redis password became a user-created prerequisite secret in 1.4.0 (1.3.x
rendered it from redis.auth.password into the chart-created
{release}-nocodb-creds secret, which this version no longer creates). Redis
reads it at every start (requirepass; nothing is kept on disk) and NocoDB
splices it into NC_REDIS_URL by $(VAR) expansion at container start, so the
README states the URL-safe constraint the render can no longer check.
*/}}
{{- define "nocodb.validateRedisSecret" -}}
{{- if hasKey .Values.redis "auth" -}}
{{- fail "nocodb: redis.auth was REMOVED in 1.4.0. The Redis password is now a prerequisite `dictionary` secret you create (key: password), named by redis.credentialsSecretName. Upgrading from 1.3.x: create it under a NEW name holding your CURRENT Redis password (do not reuse RELEASE_NAME-nocodb-creds, which this upgrade deletes), set redis.credentialsSecretName to that name, and remove redis.auth — see \"Upgrading from 1.3.x\" in the README." -}}
{{- end -}}
{{- if not .Values.redis.credentialsSecretName -}}
{{- fail "nocodb: redis.credentialsSecretName is required — the name of your pre-created `dictionary` secret holding the Redis password under the key `password`. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{/*
Super admin (required from 3.0.0). Without NC_ADMIN_EMAIL/NC_ADMIN_PASSWORD the
first browser signup becomes super admin, so whoever reaches a fresh public
endpoint first owns the instance. A 2.x values file that kept the old empty
default fails here with the steps to keep its existing super admin.
*/}}
{{- define "nocodb.validateAdminSecret" -}}
{{- if not .Values.admin.secretName -}}
{{- fail "nocodb: admin.secretName is required from 3.0.0 — the name of your pre-created `dictionary` secret holding NC_ADMIN_EMAIL and NC_ADMIN_PASSWORD (at least 8 characters). NocoDB creates that super admin at boot, so nobody can claim the instance through the signup page. Upgrading a release that had no admin secret: put the email of your CURRENT super admin in NC_ADMIN_EMAIL (a different email renames that account) — see \"Upgrading from 2.x\" in the README." -}}
{{- end -}}
{{- end -}}

{{/*
Container args expand $(VAR) and collapse $$, so an inline shell script has
every $ doubled; the stored arg reduces back to the script byte for byte.
*/}}
{{- define "nocodb.inlineScript" -}}
|-
{{ . | replace "$" "$$" | indent 2 }}
{{- end -}}

{{/*
signup.inviteOnly: NocoDB 2026.07.0 has no environment variable for invite-only
signup; it is the invite_only_signup app setting in the metadata database,
written by POST /api/v1/app-settings (super admin only). This start script runs
the image's own entrypoint and, in the background, waits for the health
endpoint, signs in as the bootstrapped super admin and turns the setting on.
Idempotent, so it runs on every boot and on every replica.
*/}}
{{- define "nocodb.script.start" -}}
(
  U=http://127.0.0.1:8080
  i=0
  while [ "$i" -lt 120 ]; do
    i=$((i + 1))
    sleep 5
    curl -fs -m 5 -o /dev/null "$U/api/v1/health" || continue
    body=$(node -e 'process.stdout.write(JSON.stringify({ email: process.env.NC_ADMIN_EMAIL, password: process.env.NC_ADMIN_PASSWORD }))')
    tok=$(curl -s -m 15 -H 'Content-Type: application/json' -d "$body" "$U/api/v1/auth/user/signin" |
      node -e 'try { process.stdout.write(JSON.parse(require("fs").readFileSync(0, "utf8")).token || "") } catch (e) {}')
    if [ -z "$tok" ]; then
      echo "nocodb-chart: super-admin sign-in failed (attempt $i); retrying" >&2
      continue
    fi
    if curl -fs -m 15 -o /dev/null -H "xc-auth: $tok" -H 'Content-Type: application/json' \
      -d '{"invite_only_signup":true}' "$U/api/v1/app-settings"; then
      echo "nocodb-chart: invite-only signup is on"
      exit 0
    fi
  done
  echo "nocodb-chart: could not turn on invite-only signup after 10 minutes; turn it on in Account settings" >&2
) &
exec /usr/bin/dumb-init -- /usr/src/appEntry/start.sh
{{- end -}}

{{- define "nocodb.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Validation */}}

{{- define "nocodb.validate" -}}
{{- include "nocodb.validatePostgresHAImage" . -}}
{{- include "nocodb.validateDatabaseSecret" . -}}
{{- include "nocodb.validateRedisSecret" . -}}
{{- include "nocodb.validateAdminSecret" . -}}
{{- if not .Values.secrets.name -}}
{{- fail "nocodb: secrets.name is required — the name of the prerequisite dictionary secret holding NC_AUTH_JWT_SECRET and NC_CONNECTION_ENCRYPT_KEY (must exist BEFORE install; both keys are write-once — rotating NC_AUTH_JWT_SECRET logs out every user, and changing NC_CONNECTION_ENCRYPT_KEY makes stored external-database credentials undecryptable)" -}}
{{- end -}}
{{- if lt (int .Values.nocodb.replicas) 1 -}}
{{- fail (printf "nocodb: nocodb.replicas must be at least 1, got '%v'" .Values.nocodb.replicas) -}}
{{- end -}}
{{- if not (has .Values.storage.type (list "local" "s3")) -}}
{{- fail (printf "nocodb: storage.type must be 'local' or 's3', got '%s'" .Values.storage.type) -}}
{{- end -}}
{{- if and (gt (int .Values.nocodb.replicas) 1) (ne .Values.storage.type "s3") -}}
{{- fail "nocodb: nocodb.replicas > 1 requires storage.type: s3 — local attachments live on a per-replica volumeset and would 404 across replicas" -}}
{{- end -}}
{{- if lt (int .Values.storage.fileUploadSizeLimit) 1 -}}
{{- fail (printf "nocodb: storage.fileUploadSizeLimit must be at least 1 (bytes), got '%v' — a value of 0 silently falls back to NocoDB's 20 MiB default" .Values.storage.fileUploadSizeLimit) -}}
{{- end -}}
{{- if eq .Values.storage.type "s3" -}}
{{- if not .Values.storage.s3.bucket -}}
{{- fail "nocodb: storage.s3.bucket is required when storage.type is s3" -}}
{{- end -}}
{{- if and .Values.storage.s3.auth.secretName (not .Values.storage.s3.endpoint) -}}
{{- fail "nocodb: static keys (storage.s3.auth.secretName) are only for S3-compatible servers (storage.s3.endpoint set). For AWS S3 leave auth.secretName empty and use the keyless cloud-account path (cloudAccountName + policyName)" -}}
{{- end -}}
{{- if and (not .Values.storage.s3.auth.secretName) (or (not .Values.storage.s3.cloudAccountName) (not .Values.storage.s3.policyName)) -}}
{{- fail "nocodb: s3 storage needs credentials — AWS S3: set storage.s3.cloudAccountName + storage.s3.policyName (keyless); S3-compatible server: set storage.s3.endpoint + storage.s3.auth.secretName (static-key dictionary secret)" -}}
{{- end -}}
{{- end -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "nocodb: internalAccess.type must be 'none', 'same-gvc', 'same-org', or 'workload-list', got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- if and .Values.postgres.enabled .Values.postgresHA.enabled -}}
{{- fail "nocodb: enable exactly one database — set either postgres.enabled (single instance, default) or postgresHA.enabled (highly available), not both" -}}
{{- end -}}
{{- if and (not .Values.postgres.enabled) (not .Values.postgresHA.enabled) -}}
{{- fail "nocodb: enable exactly one database — postgres.enabled (single instance, default) or postgresHA.enabled (highly available)" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled (not (dig "proxy" "enabled" true .Values.postgresHA)) -}}
{{- fail "nocodb: postgresHA.proxy.enabled must remain true — the HAProxy leader endpoint is NocoDB's stable write endpoint" -}}
{{- end -}}
{{- if .Values.smtp.enabled -}}
{{- if or (not .Values.smtp.host) (not .Values.smtp.port) (not .Values.smtp.from) -}}
{{- fail "nocodb: smtp.enabled requires smtp.host, smtp.port and smtp.from — NocoDB only activates its mail plugin when all three are set" -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
In HA mode, refuse controlplanecorporation/patroni-postgres 0.1-0.7 for the
HA database: they carry a pgvector older than 0.8.7 (CVE-2026-103484). Added in
1.4.1, when the vendored postgres-highly-available 2.5.0 had no guard of its
own; postgres-highly-available 3.0.0 (2.0.0) refuses them too, and this check is
kept so the error names NocoDB's own key. An empty value is refused as well,
since it would hand the subchart an empty image. Same matching as
pg-ha.validateImage: other registries, digests and non-version tags pass.
*/}}
{{- define "nocodb.validatePostgresHAImage" -}}
{{- if .Values.postgresHA.enabled -}}
{{- $raw := (.Values.postgresHA).image | default "" | toString -}}
{{- if not $raw -}}
{{- fail "nocodb: postgresHA.image is required in HA mode — the HA database has no image without it. Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove the override from your values to use this chart's default." -}}
{{- end -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "controlplanecorporation/patroni-postgres:" -}}
{{- if hasPrefix $prefix $image -}}
{{- if regexMatch "^0\\.[0-7](\\.[0-9]+)?$" (trimPrefix $prefix $image) -}}
{{- fail (printf "nocodb: postgresHA.image %s carries a pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove it from your values to use this chart's default." $raw) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/* A volume snapshot schedule runs at most hourly: a 5-field cron with a single fixed minute. */}}
{{- define "nocodb.validateSnapshots" -}}
{{- $s := trim (toString (.Values.storage.local.volumeset.snapshots.schedule | default "")) -}}
{{- if $s -}}
{{- if not (regexMatch "^[0-5]?[0-9] +[^ ]+ +[^ ]+ +[^ ]+ +[^ ]+$" $s) -}}
{{- fail (printf "nocodb: storage.local.volumeset.snapshots.schedule %q must be a 5-field cron with a single fixed minute (snapshots cannot run more often than hourly), e.g. \"0 3 * * *\"; use \"\" to turn snapshots off" $s) -}}
{{- end -}}
{{- end -}}
{{- end -}}
