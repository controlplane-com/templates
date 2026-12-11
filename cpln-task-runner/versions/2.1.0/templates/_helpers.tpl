{{/* Resource Naming */}}

{{/*
Task Runner Worker Workload Name
*/}}
{{- define "task-runner-worker.name" -}}
{{- printf "%s-task-runner-worker" .Release.Name }}
{{- end }}

{{/*
Task Runner API Workload Name
*/}}
{{- define "task-runner-api.name" -}}
{{- printf "%s-task-runner-api" .Release.Name }}
{{- end }}

{{/*
Task Runner public gateway (rendered only with api.public.enabled): workload, and its
own identity and policy, which reveal the enqueue key secret and nothing else.
*/}}
{{- define "task-runner-gateway.name" -}}
{{- printf "%s-task-runner-gateway" .Release.Name }}
{{- end }}

{{- define "task-runner-gateway.identity.name" -}}
{{- printf "%s-task-runner-gateway-identity" .Release.Name }}
{{- end }}

{{- define "task-runner-gateway.policy.name" -}}
{{- printf "%s-task-runner-gateway-policy" .Release.Name }}
{{- end }}

{{/*
Task Runner Sentinel Workload Name
*/}}
{{- define "task-runner-sentinel.name" -}}
{{- printf "%s-sentinel" .Release.Name }}
{{- end }}

{{/*
Task Runner Identity Name
*/}}
{{- define "task-runner.identity.name" -}}
{{- printf "%s-task-runner-identity" .Release.Name }}
{{- end }}

{{/*
Task Runner Policy Name
*/}}
{{- define "task-runner.policy.name" -}}
{{- printf "%s-task-runner-policy" .Release.Name }}
{{- end }}


{{/*
Redis / Sentinel credentials: user-created prerequisite dictionary secrets, one
for Redis and one for Sentinel by default (both names may point at one secret
with two keys). The redis subchart reads the same names through
redis.*.auth.fromSecret.
*/}}
{{- define "task-runner.redis.secret.name" -}}
{{- .Values.redis.redis.auth.fromSecret.name -}}
{{- end }}

{{- define "task-runner.redis.secret.key" -}}
{{- .Values.redis.redis.auth.fromSecret.passwordKey -}}
{{- end }}

{{- define "task-runner.sentinel.secret.name" -}}
{{- .Values.redis.sentinel.auth.fromSecret.name -}}
{{- end }}

{{- define "task-runner.sentinel.secret.key" -}}
{{- .Values.redis.sentinel.auth.fromSecret.passwordKey -}}
{{- end }}


{{/* Validation */}}

{{/*
Top-level validation — included by templates/validate/redis/auth.yaml, which
always renders and renders before the redis subchart.
*/}}
{{- define "cpln-task-runner.validate" -}}
{{- include "cpln-task-runner.validateAdmin" . -}}
{{- include "cpln-task-runner.validatePublic" . -}}
{{- include "cpln-task-runner.validateRedisCredentials" . -}}
{{- end }}

{{/*
Validate the Redis / Sentinel credentials. Until 1.3.0 the chart created a
secret (createSecret / secretName, default `task-runner-secrets`) from the plain
values redis.redisPassword and redis.sentinelPassword. As of 1.4.0 no credential
is a Helm value: the passwords live in user-created prerequisite dictionary
secrets named by redis.redis.auth.fromSecret.name and
redis.sentinel.auth.fromSecret.name (two secrets by default; one shared secret
with two keys also works).

The old chart-created name is refused: an upgrade from 1.3.0 deletes the secret
the release created, so a new secret under that same name would be deleted by
the very upgrade that starts reading it.
*/}}
{{- define "cpln-task-runner.validateRedisCredentials" -}}
{{- $removed := list -}}
{{- if hasKey .Values "createSecret" -}}{{- $removed = append $removed "createSecret" -}}{{- end -}}
{{- if hasKey .Values "secretName" -}}{{- $removed = append $removed "secretName" -}}{{- end -}}
{{- if hasKey .Values.redis "redisPassword" -}}{{- $removed = append $removed "redis.redisPassword" -}}{{- end -}}
{{- if hasKey .Values.redis "sentinelPassword" -}}{{- $removed = append $removed "redis.sentinelPassword" -}}{{- end -}}
{{- if $removed -}}
  {{- fail (printf "Removed in cpln-task-runner 1.4.0: %s. The Redis and Sentinel passwords are no longer values, and the chart no longer creates a secret for them. Create two dictionary secrets, each with the key `password`, holding the Redis and the Sentinel password your release runs with TODAY, set redis.redis.auth.fromSecret.name and redis.sentinel.auth.fromSecret.name to their names, and remove %s from the values. See \"Upgrading from 1.3.0\" in the README." (join ", " $removed) (join ", " $removed)) -}}
{{- end -}}
{{- if not (and .Values.redis.redis.auth.fromSecret.enabled .Values.redis.sentinel.auth.fromSecret.enabled) -}}
  {{- fail "redis.redis.auth.fromSecret.enabled and redis.sentinel.auth.fromSecret.enabled must both stay true: the API and Worker always authenticate to Redis and Sentinel with the passwords from the prerequisite credentials secrets." -}}
{{- end -}}
{{- range $name := list (include "task-runner.redis.secret.name" .) (include "task-runner.sentinel.secret.name" .) -}}
  {{- if not $name -}}
    {{- fail "redis.redis.auth.fromSecret.name and redis.sentinel.auth.fromSecret.name are required: the names of the prerequisite dictionary secrets holding the Redis password and the Sentinel password (key `password` in each by default). Create them BEFORE you install; see Prerequisites in the README." -}}
  {{- end -}}
  {{- if eq $name "task-runner-secrets" -}}
    {{- fail "The Redis and Sentinel credentials secrets cannot be named `task-runner-secrets`: that is the secret cpln-task-runner 1.3.0 and earlier created itself, and upgrading deletes it. Create the prerequisite dictionary secrets under NEW names (e.g. my-cpln-task-runner-redis-credentials and my-cpln-task-runner-sentinel-credentials) holding the same passwords, and set redis.redis.auth.fromSecret.name and redis.sentinel.auth.fromSecret.name to them." -}}
  {{- end -}}
{{- end -}}
{{- if not (and (include "task-runner.redis.secret.key" .) (include "task-runner.sentinel.secret.key" .)) -}}
  {{- fail "redis.redis.auth.fromSecret.passwordKey and redis.sentinel.auth.fromSecret.passwordKey must not be empty." -}}
{{- end -}}
{{- end }}

{{/*
Validate the admin API key. The key guards /admin/* — creating, editing and deleting
clients and rate-limit tiers — on an API that is public by default, so as of 1.3.0 it
is a user-created prerequisite secret rather than a value sitting in the Helm release.

An EMPTY apiKeySecretName leaves the admin endpoints unauthenticated (the app logs
"Admin API key not configured - admin endpoints are unprotected"). That is allowed
only for an internal-only deployment: combined with public access it publishes an
unauthenticated control plane for the queue, so it is rejected here rather than
silently changing what public.enabled means.
*/}}
{{- define "cpln-task-runner.validateAdmin" -}}
{{- if hasKey .Values.api.env "adminApiKey" -}}
  {{- fail "api.env.adminApiKey was REMOVED in cpln-task-runner 1.3.0. The admin API key is no longer a value: create an `opaque` secret (encoding: plain) whose payload is the key, and set api.admin.apiKeySecretName to its name. See Prerequisites in the README." -}}
{{- end -}}
{{- if hasKey .Values.redis "admin" -}}
  {{- fail "redis.admin.fromSecret was REMOVED in cpln-task-runner 1.3.0. The admin API key now comes from its own `opaque` secret named by api.admin.apiKeySecretName, whichever value createSecret has. See Prerequisites in the README." -}}
{{- end -}}
{{- if not .Values.api.admin.apiKeySecretName -}}
  {{- if .Values.api.public.enabled -}}
    {{- fail "api.admin.apiKeySecretName is empty while api.public.enabled is true. An empty key disables admin authentication entirely, which would publish /admin/* — create, edit and delete clients and rate-limit tiers — to the internet. Set api.admin.apiKeySecretName to the name of an `opaque` secret holding the key (see Prerequisites in the README), or set api.public.enabled to false." -}}
  {{- end -}}
{{- end -}}
{{- end }}


{{/*
Validate public access. The application authenticates nothing on /v1/enqueue and
auto-registers unknown client IDs, so as of 2.0.0 a public install is served by the
gateway workload, which requires the enqueue key from a user-created opaque secret.
*/}}
{{- define "cpln-task-runner.validatePublic" -}}
{{- if .Values.api.public.enabled -}}
  {{- if not .Values.api.enabled -}}
    {{- fail "api.public.enabled is true while api.enabled is false: the public gateway proxies to the API workload. Turn the API on, or set api.public.enabled to false." -}}
  {{- end -}}
  {{- if not .Values.api.public.enqueueKeySecretName -}}
    {{- fail "api.public.enabled is true but api.public.enqueueKeySecretName is empty. As of cpln-task-runner 2.0.0 the public endpoint requires an enqueue key: create an `opaque` secret (encoding: plain) whose payload is the key, set api.public.enqueueKeySecretName to its name, and send `Authorization: Bearer <key>` on every request. See \"Upgrading to 2.0.0\" in the README." -}}
  {{- end -}}
  {{- if not .Values.api.public.gateway.image -}}
    {{- fail "api.public.gateway.image is required while api.public.enabled is true: the nginx image of the public gateway." -}}
  {{- end -}}
{{- end -}}
{{- end }}


{{/*
Public gateway start script (nginx with its JavaScript module, both in the stock image).
Credential-free, so it is inline in args; the key arrives as the ENQUEUE_KEY env var
from the enqueue key secret and is read by the auth check at request time, never
written to a file or a log. Every path needs "Authorization: Bearer <key>" (scheme in
any case) except /admin/*, which passes through with its X-Admin-Key header for the
API to check (only plain /admin/segment paths: dots, empty segments or encoded
characters are a 400), and /gateway-health.
The key is compared as SHA-256 digests in a loop over every character, so the time
taken does not depend on where a wrong key differs. The Authorization header is not
passed on. The API's address is resolved per request through the container's own
nameserver, so nginx starts before the API is ready; Host stays the API's own name
(the mesh routes http ports by Host). Bodies are capped at 10 MiB (1 MiB on /admin/*,
streamed unbuffered, since the API checks X-Admin-Key only after the gateway accepts them).
*/}}
{{- define "cpln-task-runner.gatewayScript" -}}
set -eu
if [ -z "${ENQUEUE_KEY:-}" ]; then
  echo "task-runner gateway: the enqueue key secret is empty; refusing to start" >&2
  exit 1
fi
NS="$(awk '/^nameserver/ { print $2; exit }' /etc/resolv.conf)"
case "${NS}" in *:*) NS="[${NS}]" ;; esac
mkdir -p /tmp/gateway
cat > /tmp/gateway/auth.js <<'JS'
var crypto = require('crypto');
function sha256(s) { return crypto.createHash('sha256').update(s).digest('hex'); }
function ok(r) {
  var key = process.env.ENQUEUE_KEY || '';
  var h = r.headersIn.Authorization || '';
  if (key.length === 0 || h.length <= 7 || h.substring(0, 7).toLowerCase() !== 'bearer ') { return '0'; }
  var want = sha256(key);
  var got = sha256(h.substring(7));
  var diff = 0;
  for (var i = 0; i < want.length; i++) { diff |= want.charCodeAt(i) ^ got.charCodeAt(i); }
  return diff === 0 ? '1' : '0';
}
export default { ok };
JS
cat > /tmp/gateway/nginx.conf <<'NGINX'
load_module modules/ngx_http_js_module.so;
env ENQUEUE_KEY;
worker_processes 1;
error_log /dev/stderr warn;
pid /tmp/gateway/nginx.pid;
events { worker_connections 1024; }
http {
  server_tokens off;
  access_log /dev/stdout;
  client_max_body_size 10m;
  js_import auth from /tmp/gateway/auth.js;
  js_set $enqueue_key_ok auth.ok;
  resolver __RESOLVER__ valid=10s ipv6=off;
  resolver_timeout 5s;
  proxy_http_version 1.1;
  proxy_read_timeout 60s;
  server {
    listen 8080;
    set $task_runner_api http://{{ include "task-runner-api.name" . }}.{{ .Values.global.cpln.gvc }}.cpln.local:{{ .Values.api.port }};
    location = /gateway-health {
      access_log off;
      default_type text/plain;
      return 200 "ok\n";
    }
    location /admin/ {
      if ($request_uri !~ "^/admin(/[A-Za-z0-9_-]+)+/?(\?|$)") { return 400; }
      client_max_body_size 1m;
      proxy_request_buffering off;
      proxy_set_header Connection "";
      proxy_pass $task_runner_api;
    }
    location / {
      default_type application/json;
      if ($enqueue_key_ok != 1) {
        add_header WWW-Authenticate 'Bearer realm="task-runner"' always;
        return 401 '{"error":"Unauthorized"}\n';
      }
      proxy_set_header Connection "";
      proxy_set_header Authorization "";
      proxy_pass $task_runner_api;
    }
  }
}
NGINX
sed -i "s|__RESOLVER__|${NS}|" /tmp/gateway/nginx.conf
nginx -t -q -c /tmp/gateway/nginx.conf
exec nginx -c /tmp/gateway/nginx.conf -g 'daemon off;'
{{- end }}

{{/*
Render a script for a container arg. The platform, like Kubernetes, expands $(VAR)
and turns $$ into $ inside container args, so every $ is doubled.
*/}}
{{- define "cpln-task-runner.inlineScript" -}}
{{ . | replace "$" "$$" }}
{{- end -}}

{{/* Labeling */}}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "cpln-task-runner.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "cpln-task-runner.tags" -}}
{{- include "cpln-common.tags" . }}
{{- end }}

{{- define "cpln-task-runner.selectorLabels" -}}
app.cpln.io/name: {{ .Release.Name }}
app.cpln.io/instance: {{ .Release.Name }}
{{- end }}
