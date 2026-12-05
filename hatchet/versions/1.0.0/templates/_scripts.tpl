{{/*
Start scripts. Each is inlined into its container's args through hatchet.inlineScript, which
doubles every $ (container args expand $(VAR) and collapse $$). None holds a credential: those
come from cpln://secret env references.
*/}}

{{/*
POSIX sh (the dashboard image has busybox sh only). Derives the canonical endpoints by rewriting
this workload's own name prefix in CPLN_GLOBAL_ENDPOINT (never assembled from parts), and composes
DATABASE_URL with every credential byte percent-encoded, so any password works.
*/}}
{{- define "hatchet.script.derive" -}}
own=${CPLN_WORKLOAD##*/}
ep=${CPLN_GLOBAL_ENDPOINT%/}
case "$ep" in
  "https://$own-"*) ep_suffix=${ep#"https://$own-"} ;;
  *) echo "FATAL: cannot derive the canonical endpoints: CPLN_GLOBAL_ENDPOINT ($ep) does not start with https://$own-"; sleep 60; exit 1 ;;
esac
dash_host="$HATCHET_DASHBOARD_WORKLOAD-$ep_suffix"
export SERVER_URL="https://$dash_host"
export SERVER_AUTH_COOKIE_DOMAIN="$dash_host"
if [ "$HATCHET_GRPC_PUBLIC" = "true" ]; then
  export SERVER_GRPC_BROADCAST_ADDRESS="$HATCHET_ENGINE_WORKLOAD-$ep_suffix:443"
else
  export SERVER_GRPC_BROADCAST_ADDRESS="$HATCHET_GRPC_INTERNAL_ADDRESS"
fi
pct() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n' | sed 's/../%&/g'; }
export DATABASE_URL="postgresql://$(pct "$DB_USER"):$(pct "$DB_PASSWORD")@$DB_HOST:5432/$(pct "$DB_NAME")?sslmode=disable"
{{- end }}

{{/*
Bootstrap sidecar of the engine workload (hatchet-lite image, bash). Checks the prerequisite
secrets, waits for PostgreSQL, applies migrations and the first-boot seed while holding a
PostgreSQL advisory lock (hatchet-migrate releases its own lock before migrating, so replicas
would otherwise migrate concurrently), opens the gate the engine waits on, then idles as the
in-cluster hatchet-admin CLI.
*/}}
{{- define "hatchet.script.bootstrap" -}}
#!/bin/bash
set -u
fatal() { echo "FATAL: $*"; sleep 60; exit 1; }
{{ include "hatchet.script.derive" . }}

# 1. Prerequisite secrets, checked before anything is written.
case "$ADMIN_EMAIL" in *@*) ;; *) fatal "the admin secret's email key ('$ADMIN_EMAIL') is not an email address";; esac
pw=$ADMIN_PASSWORD
if [ ${#pw} -lt 8 ] || [ ${#pw} -gt 64 ] || ! [[ $pw =~ [A-Z] ]] || ! [[ $pw =~ [a-z] ]] || ! [[ $pw =~ [0-9] ]]; then
  fatal "admin password must be 8-64 characters with an upper-case letter, a lower-case letter and a digit (README, Prerequisites)"
fi
set -- $SERVER_AUTH_COOKIE_SECRETS
if [ $# -eq 0 ] || [ $(( $# % 2 )) -ne 0 ]; then
  fatal "the keys secret's cookieSecrets must hold an even number of space-separated values (README, Prerequisites); it holds $#"
fi
for s in "$@"; do
  case ${#s} in 16|24|32) ;; *) fatal "every cookieSecrets value must be 16, 24 or 32 characters long; one is ${#s} (README, Prerequisites)";; esac
done
set --

# 2. Wait for PostgreSQL with a real query: the mesh accepts TCP before the database is up.
waited=0
until err=$(psql "$DATABASE_URL" -XAtqc 'SELECT 1' 2>&1 >/dev/null); do
  [ $waited -ge 540 ] && fatal "PostgreSQL at $DB_HOST did not accept the credentials from the database secret within 540 s: $err"
  [ $(( waited % 60 )) -eq 0 ] && echo "waiting for PostgreSQL at $DB_HOST ($err)"
  sleep 5; waited=$(( waited + 5 ))
done

# 3. Migrations and the first-boot seed, one replica at a time. The lock is held by a psql session
#    fed from a FIFO; a keepalive query every 30 s stops the database proxy closing it as idle.
cat > /tmp/hatchet-locked.sh <<'EOF'
#!/bin/bash
/hatchet-migrate || { echo "FATAL: hatchet-migrate failed"; exit 1; }
users=$(psql "$DATABASE_URL" -XAtqc 'SELECT count(*) FROM "User"') || exit 1
if [ "$users" = "0" ]; then
  echo "first boot: creating the admin account $ADMIN_EMAIL and the default tenant"
  ADMIN_NAME=Admin DEFAULT_TENANT_NAME=Default DEFAULT_TENANT_SLUG=default /hatchet-admin seed || { echo "FATAL: hatchet-admin seed failed"; exit 1; }
else
  echo "accounts exist ($users): the admin secret is read on first boot only, skipping the seed"
fi
EOF
#    The lock is polled with pg_try_advisory_lock: a session blocked in pg_advisory_lock is an
#    open transaction, which the migrations' CREATE INDEX CONCURRENTLY would wait on forever.
#    While the database settles after a first start, the proxy can drop a new session: it is
#    reopened until the lock is held (540 s cap).
trap '' PIPE
open_lock_session() {
  exec 3>&-
  rm -f /tmp/lock.fifo /tmp/lock.held; mkfifo /tmp/lock.fifo
  psql "$DATABASE_URL" -XAtq -v ON_ERROR_STOP=1 < /tmp/lock.fifo >/dev/null &
  lockpid=$!
  exec 3>/tmp/lock.fifo
}
open_lock_session
echo "waiting for the migration lock"
waited=0
until [ -f /tmp/lock.held ]; do
  if ! kill -0 $lockpid 2>/dev/null; then
    [ $waited -ge 540 ] && fatal "no PostgreSQL session for the migration lock stayed open within 540 s"
    echo "the PostgreSQL session for the migration lock ended; reopening"
    sleep 5; waited=$(( waited + 5 )); open_lock_session
  fi
  printf '%s\n' 'SELECT pg_try_advisory_lock(4912001) AS got \gset' '\if :got' '\! touch /tmp/lock.held' '\endif' >&3
  sleep 2; waited=$(( waited + 2 ))
  [ $(( waited % 60 )) -eq 0 ] && echo "another replica holds the migration lock; waiting"
done
( while sleep 30; do printf 'SELECT 1;\n' >&3 || exit 0; done ) >/dev/null 2>&1 &
keepalive=$!
echo "migration lock held: applying migrations"
bash /tmp/hatchet-locked.sh; rc=$?
kill $keepalive 2>/dev/null
kill -0 $lockpid 2>/dev/null || echo "WARNING: the migration lock session ended before the migrations finished"
printf '\\q\n' >&3 2>/dev/null; exec 3>&-; wait $lockpid 2>/dev/null
[ $rc -eq 0 ] || fatal "migrations or the first-boot seed failed (log above)"

# 4. Derived settings for `cpln workload exec ... -- hatchet-admin ...`: exec starts a fresh process
#    without this script's exports, and tokens embed SERVER_URL and the broadcast address.
umask 077
{
  for v in DATABASE_URL SERVER_URL SERVER_AUTH_COOKIE_DOMAIN SERVER_GRPC_BROADCAST_ADDRESS; do
    printf 'export %s=%q\n' "$v" "${!v}"
  done
} > /tmp/hatchet.env
printf '%s\n' '#!/bin/bash' '. /tmp/hatchet.env' 'exec /hatchet-admin "$@"' > /usr/local/bin/hatchet-admin
chmod 755 /usr/local/bin/hatchet-admin
touch /hatchet-gate/ready || fatal "cannot open the gate file /hatchet-gate/ready"
echo "bootstrap complete; idling as the hatchet-admin CLI"

trap 'exit 0' TERM INT
while :; do sleep 86400 & wait $!; done
{{- end }}

{{/* Engine container (hatchet-engine image). */}}
{{- define "hatchet.script.engine" -}}
#!/bin/bash
waited=0
until [ -f /hatchet-gate/ready ]; do
  if [ $waited -ge 560 ]; then echo "FATAL: the bootstrap container has not finished the migrations after 560 s; see its log"; exit 1; fi
  [ $(( waited % 60 )) -eq 0 ] && echo "waiting for the bootstrap container to apply migrations"
  sleep 5; waited=$(( waited + 5 ))
done
{{ include "hatchet.script.derive" . }}
echo "workers receive the engine address $SERVER_GRPC_BROADCAST_ADDRESS in new API tokens"
exec /hatchet/hatchet-engine
{{- end }}

{{/* Dashboard container (hatchet-dashboard image, busybox sh): API on :8080, UI and /api proxy on :80. */}}
{{- define "hatchet.script.dashboard" -}}
waited=0
until wget -q -T 5 -O /dev/null "$HATCHET_ENGINE_READY_URL" 2>/dev/null; do
  if [ $waited -ge 560 ]; then echo "FATAL: the engine ($HATCHET_ENGINE_READY_URL) is not ready after 560 s; see its log"; exit 1; fi
  [ $(( waited % 60 )) -eq 0 ] && echo "waiting for the engine to finish migrations and become ready"
  sleep 5; waited=$(( waited + 5 ))
done
{{ include "hatchet.script.derive" . }}
cd /hatchet && exec ./entrypoint.sh
{{- end }}

{{/*
Example worker, container `token` (hatchet-lite image): mints an API token for the default tenant
and hands it to the worker container through the shared scratch volume.
*/}}
{{- define "hatchet.script.token" -}}
#!/bin/bash
{{ include "hatchet.script.derive" . }}
waited=0
until curl -fsS -m 5 -o /dev/null "$HATCHET_ENGINE_READY_URL" 2>/dev/null; do
  [ $(( waited % 60 )) -eq 0 ] && echo "waiting for the engine to become ready"
  sleep 5; waited=$(( waited + 5 ))
done
until /hatchet-admin token create --tenant-id "$HATCHET_TENANT_ID" --name example-worker --expiresIn 87600h 2>/tmp/token.err | tail -n 1 > /tmp/token \
    && grep -q '^ey' /tmp/token; do
  echo "could not create the worker's API token, retrying: $(tail -n 3 /tmp/token.err)"
  sleep 10
done
mv /tmp/token /hatchet-worker/token
echo "API token created for the example worker"
trap 'exit 0' TERM INT
while :; do sleep 86400 & wait $!; done
{{- end }}

{{/* Example worker, container `worker` (hatchet-loadtest image). */}}
{{- define "hatchet.script.worker" -}}
#!/bin/bash
until [ -s /hatchet-worker/token ]; do sleep 2; done
HATCHET_CLIENT_TOKEN=$(cat /hatchet-worker/token)
export HATCHET_CLIENT_TOKEN
echo "starting the example worker against $HATCHET_CLIENT_HOST_PORT"
exec /hatchet/hatchet-load-test-worker
{{- end }}
