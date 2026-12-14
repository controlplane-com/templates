{{/* Resource Naming */}}

{{- define "infisical.name" -}}
{{- printf "%s-infisical" .Release.Name }}
{{- end }}

{{/*
Name of the bundled database's credential secret — a PREREQUISITE the user
creates (keys: username, password, database). The postgres subchart requires it
by name, so Infisical requires the same secret rather than building one from
plaintext values; the database initializes from it and the app connects with it.
1.1.0 and earlier created it (plus a duplicate {release}-infisical-db secret)
from postgres.credentials.*.
*/}}
{{- define "infisical.pgCredentials.secret.name" -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}

{{- define "infisical.identity.name" -}}
{{- printf "%s-infisical-identity" .Release.Name }}
{{- end }}

{{- define "infisical.policy.name" -}}
{{- printf "%s-infisical-policy" .Release.Name }}
{{- end }}


{{/* Dependency Helpers (names are deterministic on .Release.Name — mirror the subchart helpers) */}}

{{/*
Postgres hostname of the bundled single-instance database (postgres subchart's
postgres.name helper → {release}-postgres), on port 5432.
*/}}
{{- define "infisical.postgres.host" -}}
{{- printf "%s-postgres.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- end }}

{{/*
Sentinel address host:port. Must match the redis chart's redis.sentinel.name
helper ({release}-sentinel); its sentinels monitor master name `mymaster`.
*/}}
{{- define "infisical.redis.sentinelHosts" -}}
{{- printf "%s-sentinel.%s.cpln.local:26379" .Release.Name .Values.global.cpln.gvc }}
{{- end }}

{{/*
Redis password secret — an OPTIONAL user-created prerequisite `dictionary`
secret since 1.2.0 (key: password), named by redis.redis.auth.fromSecret.name
and used only when redis.redis.auth.fromSecret.enabled is true. The redis
subchart's own fromSecret method points Redis (requirepass/masterauth) and
Sentinel (auth-pass) at it and grants their identities reveal; Infisical reads
the same key as REDIS_PASSWORD. 1.1.0 had the subchart create
{release}-redis-auth-password from a plaintext value.
*/}}
{{- define "infisical.redis.secret.name" -}}
{{- dig "auth" "fromSecret" "name" "" .Values.redis.redis }}
{{- end }}

{{- define "infisical.redis.secret.key" -}}
{{- dig "auth" "fromSecret" "passwordKey" "password" .Values.redis.redis }}
{{- end }}

{{/*
Whether Redis auth (master/data-node password) is enabled.
*/}}
{{- define "infisical.redisAuthEnabled" -}}
{{- if dig "auth" "fromSecret" "enabled" false .Values.redis.redis -}}
true
{{- end -}}
{{- end }}


{{/* Labeling */}}

{{- define "infisical.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}


{{/* Validation */}}

{{- define "infisical.validate" -}}
{{- include "infisical.validateRemovedKeys" . -}}
{{- if not .Values.secrets.name -}}
{{- fail "infisical: secrets.name is required — the name of the prerequisite dictionary secret holding ENCRYPTION_KEY, AUTH_SECRET and INSTANCE_SETUP_TOKEN (must exist BEFORE install; ENCRYPTION_KEY and AUTH_SECRET are write-once, never rotate)" -}}
{{- end -}}
{{- if lt (int .Values.infisical.replicas) 1 -}}
{{- fail (printf "infisical: infisical.replicas must be at least 1, got '%v'" .Values.infisical.replicas) -}}
{{- end -}}
{{- if not (has .Values.internalAccess.type (list "none" "same-gvc" "same-org" "workload-list")) -}}
{{- fail (printf "infisical: internalAccess.type must be 'none', 'same-gvc', 'same-org', or 'workload-list', got '%s'" .Values.internalAccess.type) -}}
{{- end -}}
{{- if .Values.smtp.enabled -}}
{{- if not .Values.smtp.host -}}
{{- fail "infisical: smtp.host is required when smtp.enabled is true" -}}
{{- end -}}
{{- if not .Values.smtp.fromAddress -}}
{{- fail "infisical: smtp.fromAddress is required when smtp.enabled is true" -}}
{{- end -}}
{{- end -}}
{{- if eq (include "infisical.redisAuthEnabled" .) "true" -}}
{{- if not (include "infisical.redis.secret.name" .) -}}
{{- fail "infisical: redis.redis.auth.fromSecret.name is required when redis.redis.auth.fromSecret.enabled is true — the name of your pre-created `dictionary` secret holding the key `password` (wired into Infisical as REDIS_PASSWORD). Create the secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- end -}}
{{- include "infisical.validateSentinelAuth" . -}}
{{- end }}

{{/*
Sentinel auth is refused whether or not Redis auth is on. Infisical sends no
Sentinel password, so a Sentinel password would only lock it out — and the
plaintext form (redis.sentinel.auth.password.enabled + .value) would make the
redis subchart write the value into {release}-sentinel-auth-password straight
from the Helm release (through 1.2.0 this check ran only with Redis auth on).
The subchart's own default for password.value is "change-me-sentinel-password" since redis 3.9.x (merged into
these values), so only another value counts as "set". Also included from templates/validate/redis/auth.yaml, which Helm renders
before the subchart.
*/}}
{{- define "infisical.validateSentinelAuth" -}}
{{- $s := dig "auth" dict (.Values.redis.sentinel | default dict) -}}
{{- if or (dig "password" "enabled" false $s) (not (has (toString (dig "password" "value" "change-me-sentinel-password" $s)) (list "" "change-me-sentinel-password"))) (dig "fromSecret" "enabled" false $s) -}}
{{- fail "infisical: redis.sentinel.auth must stay disabled — Infisical authenticates only the Redis nodes (REDIS_PASSWORD), not the Sentinels, and a plaintext redis.sentinel.auth.password would land in the Helm release. Remove redis.sentinel.auth from your values; the same-gvc firewall is the Sentinels' boundary. To require a Redis password, use redis.redis.auth.fromSecret (see Prerequisites in the README)." -}}
{{- end -}}
{{- end }}

{{/*
Keys removed in 1.2.0. An upgrader carrying an older values file forward is told
exactly what to do instead of silently getting a default. There are deliberately
NO compatibility fallbacks — the version bump IS the migration path.
*/}}
{{- define "infisical.validateRemovedKeys" -}}
{{- include "infisical.validateRedisSecret" . -}}
{{- if hasKey .Values.postgres "credentials" -}}
  {{- fail "postgres.credentials was removed in 1.2.0. The database credentials are now a prerequisite dictionary secret (keys: username, password, database) named by postgres.config.credentialsSecretName. Upgrading from 1.1.0: create it under a NEW name holding your EXISTING values, set postgres.config.credentialsSecretName to that name, and remove postgres.credentials — see \"Upgrading from 1.1.0\" in the README." -}}
{{- end -}}
{{- end }}

{{/*
The Redis password became an optional user-created prerequisite secret in 1.2.0
(the redis subchart's fromSecret method). A plaintext password carried forward
from a 1.1.0 values file fails at render, naming the replacement. The subchart's
own default for password.value is "change-me-redis-password" since redis 3.9.x (it is merged into these
values), so only a value other than that default counts as "set". Also included
from templates/validate/redis/auth.yaml, which Helm renders before the subchart.
*/}}
{{- define "infisical.validateRedisSecret" -}}
{{- $pw := dig "auth" "password" dict (.Values.redis.redis | default dict) -}}
{{- if or (dig "enabled" false $pw) (not (has (dig "value" "change-me-redis-password" $pw) (list "" "change-me-redis-password"))) -}}
{{- fail "infisical: redis.redis.auth.password was REMOVED in 1.2.0. To require a Redis password, create a `dictionary` secret holding the key `password`, set redis.redis.auth.fromSecret.enabled: true and redis.redis.auth.fromSecret.name to its name, and remove redis.redis.auth.password. If 1.1.0 ran with auth on, create it under a NEW name holding your CURRENT Redis password — see \"Upgrading from 1.1.0\" in the README." -}}
{{- end -}}
{{- end }}
