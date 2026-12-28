{{/* Resource Naming */}}

{{/*
Keycloak Workload Name
*/}}
{{- define "keycloak.name" -}}
{{- printf "%s-keycloak" .Release.Name }}
{{- end }}

{{/*
Keycloak Startup Script Secret Name
*/}}
{{- define "keycloak.secretStartup.name" -}}
{{- printf "%s-keycloak-startup" .Release.Name }}
{{- end }}

{{/*
Keycloak Identity Name
*/}}
{{- define "keycloak.identity.name" -}}
{{- printf "%s-keycloak-identity" .Release.Name }}
{{- end }}

{{/*
Keycloak Policy Name
*/}}
{{- define "keycloak.policy.name" -}}
{{- printf "%s-keycloak-policy" .Release.Name }}
{{- end }}


{{/* Mode-aware Database Helpers */}}

{{/*
JDBC host: HAProxy leader-routing endpoint (HA mode) or the single postgres workload (dev mode).
Names must match the dependency charts' own helpers (pg-ha.proxy.name / postgres.name).
*/}}
{{- define "keycloak.db.host" -}}
{{- if .Values.postgresHA.enabled -}}
{{- printf "%s-postgres-ha-proxy.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- else -}}
{{- printf "%s-postgres.%s.cpln.local" .Release.Name .Values.global.cpln.gvc }}
{{- end }}
{{- end }}

{{/*
Credentials secret of the ACTIVE backing store — a PREREQUISITE the user creates
(keys: username, password, database). Both database subcharts require it by name,
so Keycloak requires the same secret rather than building one from plaintext
values; the subchart and Keycloak both read it. 1.4.0 and earlier created it from
postgres.credentials.*.
HA path: named by postgresHA.config.credentialsSecretName.
Single-instance path: named by postgres.config.credentialsSecretName.
A subchart value cannot be templated by its parent, so each name is a plain value
that both sides read.
*/}}
{{- define "keycloak.db.secretName" -}}
{{- if .Values.postgresHA.enabled -}}
{{- .Values.postgresHA.config.credentialsSecretName }}
{{- else -}}
{{- .Values.postgres.config.credentialsSecretName }}
{{- end }}
{{- end }}


{{/* Validation */}}

{{- define "keycloak.validate" -}}
{{- include "keycloak.validateResourceKnobs" . -}}
{{- include "keycloak.validateAdmin" . -}}
{{- include "keycloak.validateDatabaseSecret" . -}}
{{- include "keycloak.validateImage" . -}}
{{- include "keycloak.validatePostgresHAImage" . -}}
{{- include "keycloak.validateHostname" . -}}
{{- $replicas := int .Values.replicas -}}
{{- if lt $replicas 1 -}}
{{- fail "keycloak: replicas must be at least 1" -}}
{{- end -}}
{{- if and (gt $replicas 1) (eq .Values.internalAccess.type "none") -}}
{{- fail "keycloak: replicas > 1 requires internalAccess.type other than 'none' — replicas must reach each other over ports 7800/57800 to form the cluster" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled .Values.postgres.enabled -}}
{{- fail "keycloak: enable exactly one backing store — set either postgresHA.enabled or postgres.enabled to true, not both" -}}
{{- end -}}
{{- if and (not .Values.postgresHA.enabled) (not .Values.postgres.enabled) -}}
{{- fail "keycloak: enable exactly one backing store — postgresHA.enabled (production) or postgres.enabled (dev/test)" -}}
{{- end -}}
{{- if and .Values.postgresHA.enabled (not (dig "proxy" "enabled" true .Values.postgresHA)) -}}
{{- fail "keycloak: postgresHA.proxy.enabled must remain true — Keycloak connects through the HAProxy leader endpoint for writes" -}}
{{- end -}}
{{- end }}

{{/*
The bootstrap admin credentials became a user-created prerequisite secret in
1.1.0 — they guard a login form on the public endpoint, so they may not transit
Helm values. The removed keys are named explicitly so an install carrying a
1.0.x values file fails at render with the replacement rather than silently
falling back to a default. There are deliberately NO compatibility shims: the
version bump IS the migration path.
*/}}
{{- define "keycloak.validateAdmin" -}}
{{- if hasKey .Values.admin "username" -}}
{{- fail "keycloak: admin.username was REMOVED in 1.1.0. Put it in a `dictionary` secret (key: `username`) together with `password`, and set admin.secretName to that secret's name. Create the secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if hasKey .Values.admin "password" -}}
{{- fail "keycloak: admin.password was REMOVED in 1.1.0. Put it in a `dictionary` secret (key: `password`) together with `username`, and set admin.secretName to that secret's name. Create the secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.admin.secretName -}}
{{- fail "keycloak: admin.secretName is required — it names the prerequisite `dictionary` secret holding the `username` and `password` keys. Create that secret BEFORE installing; see Prerequisites in the README." -}}
{{- end -}}
{{- end }}


{{/*
The bundled database's credentials became a user-created prerequisite secret in
1.5.0: both database subcharts require a pre-existing secret, so Keycloak requires
the same one instead of rendering it from plaintext values. The removed key is
named explicitly so a 1.4.0 values file fails at render with its replacement and
the upgrade procedure. No compatibility shims — the version bump IS the migration
path.
*/}}
{{- define "keycloak.validateDatabaseSecret" -}}
{{- if hasKey .Values.postgres "credentials" -}}
{{- fail "keycloak: postgres.credentials was REMOVED in 1.5.0. The database credentials are now a prerequisite `dictionary` secret you create (keys: username, password, database), named by postgresHA.config.credentialsSecretName (HA mode) or postgres.config.credentialsSecretName (single-instance mode). Upgrading from 1.4.0: create it under a NEW name holding your EXISTING values, set the credentialsSecretName of the mode you use to that name, and remove postgres.credentials — see \"Upgrading from 1.4.0\" in the README." -}}
{{- end -}}
{{- if not (include "keycloak.db.secretName" .) -}}
{{- fail "keycloak: the database credentials secret name is required — set postgresHA.config.credentialsSecretName (HA mode) or postgres.config.credentialsSecretName (single-instance mode) to your pre-created `dictionary` secret holding username, password and database. See Prerequisites in the README." -}}
{{- end -}}
{{- end }}

{{/*
hostname pins the URL Keycloak builds its issuer, login redirects and emailed links from (3.0.0, ticket
5630): without it Keycloak took the host from each request, so a client-sent X-Forwarded-Host changed the
issuer and the password-reset links. It must be a FULL URL: given a bare host, Keycloak still takes the
scheme and port from the request (X-Forwarded-Proto/-Port), and hostname-backchannel-dynamic requires a
full URL. The character set is also what keeps the value safe to write into the start script.
*/}}
{{- define "keycloak.validateHostname" -}}
{{- $h := .Values.hostname | default "" | toString -}}
{{- if and $h (not (regexMatch "^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$" $h)) -}}
{{- fail (printf "keycloak: hostname %q must be a full URL with its scheme, such as https://sso.example.com (optionally with a port or path). Keycloak puts it in every token's issuer and in emailed links; leave it empty to use the workload's canonical https://…cpln.app endpoint." $h) -}}
{{- end -}}
{{- end }}

{{/* Labeling */}}

{{/*
Common tags
*/}}
{{/*
Keycloak before 26.8.3 is open to account takeover through identity brokering: a user with
an account at any identity provider the realm trusts can log in as any local user, admins
included, without their password or MFA (CVE-2026-127227, critical). Older floors: 26.7.2
for the reset-credentials takeover (CVE-2026-18963). Releases installed through the Console
wizard carry `image` in their stored values, so an upgrade that reuses those values would
move the chart forward while still running the vulnerable image. Refuse an official image
older than the fix. Tags this cannot read as a version (latest, digests, other registries)
are left to the user.
*/}}
{{- define "keycloak.validateImage" -}}
{{- $image := .Values.image | default "" | toString -}}
{{- $prefix := "quay.io/keycloak/keycloak:" -}}
{{- if hasPrefix $prefix $image -}}
{{- $ver := regexFind "^[0-9]+\\.[0-9]+\\.[0-9]+" (trimPrefix $prefix $image) -}}
{{- if and $ver (semverCompare "<26.8.3" $ver) -}}
{{- fail (printf "keycloak: image %s is open to CVE-2026-127227 (account takeover through identity brokering, fixed in Keycloak 26.8.3). Set image to quay.io/keycloak/keycloak:26.8.4, or remove `image` from your values to use the chart default." $image) -}}
{{- end -}}
{{- end -}}
{{- end -}}

{{- define "keycloak.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{/*
Reject the pre-rename bare cpu/memory keys. Left unguarded they are silently
ignored and the chart falls back to its own default limit — wrong resources
with no signal.
*/}}
{{- define "keycloak.validateResourceKnobs" -}}
{{- if (.Values.resources).cpu -}}
{{- fail "keycloak: resources.cpu was RENAMED to resources.maxCpu. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- if (.Values.resources).memory -}}
{{- fail "keycloak: resources.memory was RENAMED to resources.maxMemory. A block exposing both a reservation and a limit names the limit maxCpu/maxMemory, so the bare name is no longer read and would be silently ignored. Rename it in your values." -}}
{{- end -}}
{{- end -}}

{{/*
Refuse controlplanecorporation/patroni-postgres 0.1-0.7 for the HA database: they carry a pgvector
older than 0.8.7 (CVE-2026-103484). Added in 1.5.1, when the vendored postgres-highly-available 2.5.0
had no guard of its own; postgres-highly-available 3.0.0 (2.0.0) refuses them too, and this check is
kept so the error names keycloak's own key. An empty value is refused as well, since it would hand the
subchart an empty image. Same matching as pg-ha.validateImage: other registries, digests and
non-version tags pass.
*/}}
{{- define "keycloak.validatePostgresHAImage" -}}
{{- if .Values.postgresHA.enabled -}}
{{- $raw := .Values.postgresHA.image | default "" | toString -}}
{{- if not $raw -}}
{{- fail "keycloak: postgresHA.image is required — the HA database has no image without it. Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove it from your values to use the chart default." -}}
{{- end -}}
{{- $image := trimPrefix "docker.io/" $raw -}}
{{- $prefix := "controlplanecorporation/patroni-postgres:" -}}
{{- if hasPrefix $prefix $image -}}
{{- if regexMatch "^0\\.[0-7](\\.[0-9]+)?$" (trimPrefix $prefix $image) -}}
{{- fail (printf "keycloak: postgresHA.image %s carries a pgvector older than 0.8.7, which is open to CVE-2026-103484 (a database user who can create an IVFFlat index can run arbitrary code). Set postgresHA.image to controlplanecorporation/patroni-postgres:0.9, or remove it from your values to use the chart default." $raw) -}}
{{- end -}}
{{- end -}}
{{- end -}}
{{- end }}
