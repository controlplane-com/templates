{{/*
The `bootstrap` container's script: busybox sh + curl (curlimages/curl), run
straight from the container args through mattermost.inlineScript (every $
doubled). It holds no credentials — ADMIN_* arrive as cpln://secret env vars —
so it needs no secret and no reveal grant of its own.

Why it exists: upstream Mattermost makes the FIRST account that signs up the
system admin, and the app image has no shell to wrap. This container creates
that account from the admin prerequisite secret over loopback (containers of a
workload share one network namespace) and only then writes the marker its
readiness probe tests. A replica is ready only when every container is ready,
and a not-ready replica receives no inbound traffic, so nobody else can reach
Mattermost before the admin exists.

  1. Location guard: never ready outside the one configured `location`.
  2. GVC report (fail-open): warn when the GVC has other locations — the
     bundled PostgreSQL runs, and is billed, in all of them.
  3. Wait for Mattermost to answer /api/v4/system/ping on loopback.
  4. If Mattermost has no accounts: create the admin (the first account becomes
     system_admin), then disable the Calls plugin (it needs UDP, which this
     template does not provide) and the Playbooks plugin (paid license only
     since v11; it fails to start on Team Edition). First boot only: existing accounts mean
     nothing is touched, so a changed password or a re-enabled plugin stays.
  5. Marker, then a watchdog: every 5 s it re-reads whether accounts exist.
     Three failed reads in a row (Mattermost restarting) or "no accounts"
     (database replaced under it) remove the marker, so the replica goes
     unready, and the admin is re-created before it is ready again.

Boot window: the platform derives a startup probe from the readiness probe and
restarts a never-ready container after about initialDelaySeconds + 30 x
periodSeconds = 5 + 30 x 15 = 455 s. Every first-boot wait is measured from T0
and gives up by 420 s, so its FATAL line reaches the log first.
*/}}
{{- define "mattermost.script.bootstrap" -}}
set -u
LOCATION='{{ .Values.location }}'
BASE=http://127.0.0.1:8065
MARK=/tmp/mattermost-bootstrap-done
DEADLINE=420
T0=$(date +%s)
rm -f "$MARK"

log() { echo "[bootstrap] $*"; }
warn() { echo "[bootstrap] WARNING: $*" >&2; }
fatal() { echo "[bootstrap] FATAL: $*" >&2; }
elapsed() { echo $(( $(date +%s) - T0 )); }
# Sleep in the background and wait, so SIGTERM ends the container at once.
nap() { sleep "$1" & wait $!; }
trap 'exit 0' TERM INT

# --- 1. Location guard ---
here=${CPLN_LOCATION:-}
here=${here##*/}
if [ -n "$here" ] && [ "$here" != "$LOCATION" ]; then
  fatal "this replica runs in location '$here', but the release is configured for '$LOCATION'. It stays unready and receives no traffic. Set 'location' in your values to the location you want."
  while :; do nap 3600; done
fi

# --- 2. GVC report (fail-open) ---
doc=""
if [ -n "${CPLN_TOKEN:-}" ] && [ -n "${CPLN_GVC:-}" ]; then
  i=1
  while [ $i -le 3 ]; do
    doc=$(curl -fsS -m 6 -H "Authorization: $CPLN_TOKEN" "${CPLN_ENDPOINT:-http://api.cpln.io}/org/${CPLN_ORG:-}/gvc/$CPLN_GVC" 2>/dev/null) && break
    doc=""
    i=$((i + 1))
    nap 2
  done
fi
if [ -z "$doc" ]; then
  warn "could not read GVC '${CPLN_GVC:-}' -- skipping the extra-location report. If this persists, check that the identity has 'view' on the GVC via this chart's GVC policy."
else
  extra=$(printf '%s' "$doc" | grep -o '"/org/[^"/]*/location/[^"]*"' | sed -e 's#.*/##' -e 's#"##g' | sort -u | grep -vx "$LOCATION" | tr '\n' ' ')
  if [ -n "$extra" ]; then
    warn "GVC '$CPLN_GVC' also has locations this release does not use: $extra. Mattermost runs ONLY in '$LOCATION', but the bundled PostgreSQL subchart cannot be pinned by this chart -- an empty copy runs in each of those locations and is billed for. Remove those locations from the GVC, or install into a single-location GVC."
  fi
fi

# --- helpers ---
# Prints none (no accounts yet), exist, or error.
accounts() {
  body=$(curl -fsS -m 10 "$BASE/api/v4/config/client?format=old" 2>/dev/null) || { echo error; return; }
  case "$body" in
    *'"NoAccounts":"true"'*) echo none ;;
    *'"NoAccounts":"false"'*) echo exist ;;
    *) echo error ;;
  esac
}

json_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

# Create the admin, log in, disable Calls and Playbooks, log out. 0 on success.
create_admin() {
  body=$(printf '{"email":"%s","username":"%s","password":"%s"}' \
    "$(json_escape "$ADMIN_EMAIL")" "$(json_escape "$ADMIN_USERNAME")" "$(json_escape "$ADMIN_PASSWORD")")
  code=$(printf '%s' "$body" | curl -sS -m 30 -o /tmp/bootstrap-resp -w '%{http_code}' \
    -H 'Content-Type: application/json' --data-binary @- "$BASE/api/v4/users" 2>/dev/null)
  if [ "$code" != "201" ]; then
    fatal "creating the admin '$ADMIN_USERNAME' failed (HTTP ${code:-none}): $(cat /tmp/bootstrap-resp 2>/dev/null). Fix the username, email or password in the admin secret, then run: cpln workload force-redeployment $(echo "${CPLN_WORKLOAD:-}" | sed 's#.*/##')"
    rm -f /tmp/bootstrap-resp
    return 1
  fi
  rm -f /tmp/bootstrap-resp
  log "created the first administrator '$ADMIN_USERNAME' (system_admin)"

  login=$(printf '{"login_id":"%s","password":"%s"}' "$(json_escape "$ADMIN_USERNAME")" "$(json_escape "$ADMIN_PASSWORD")")
  token=$(printf '%s' "$login" | curl -sS -m 30 -D - -o /dev/null -H 'Content-Type: application/json' \
    --data-binary @- "$BASE/api/v4/users/login" 2>/dev/null | tr -d '\r' | sed -n 's/^[Tt]oken: //p')
  if [ -z "$token" ]; then
    warn "could not log in as '$ADMIN_USERNAME' to disable the Calls and Playbooks plugins; disable them in System Console > Plugins."
    return 0
  fi
  # Calls needs UDP from every client, which this template does not provide;
  # Playbooks requires a paid license since v11 and fails to start on Team
  # Edition. The prepackaged plugins install shortly after the server starts:
  # retry each until it is installed and disabled.
  for p in com.mattermost.calls playbooks; do
    while :; do
      c=$(curl -sS -m 15 -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $token" \
        "$BASE/api/v4/plugins/$p/disable" 2>/dev/null)
      if [ "$c" = "200" ]; then log "disabled the $p plugin (re-enable it in System Console > Plugins if you need it)"; break; fi
      if [ "$(elapsed)" -ge "$DEADLINE" ]; then warn "could not disable the $p plugin (HTTP ${c:-none}); disable it in System Console > Plugins."; break; fi
      nap 5
    done
  done
  curl -sS -m 10 -o /dev/null -X POST -H "Authorization: Bearer $token" "$BASE/api/v4/users/logout" 2>/dev/null
  return 0
}

# Wait for Mattermost, then make sure an account exists. Retries every 30 s
# while creation fails; the replica stays unready meanwhile.
ensure_admin() {
  while :; do
    st=$(accounts)
    case "$st" in
      exist) return 0 ;;
      none)
        create_admin && return 0
        nap 30
        ;;
      *)
        if [ "$FIRST" = 1 ] && [ "$(elapsed)" -ge "$DEADLINE" ]; then
          fatal "Mattermost did not answer on $BASE within ${DEADLINE}s. Check the mattermost container's logs (database connection, migrations)."
          exit 1
        fi
        nap 5
        ;;
    esac
  done
}

# --- 3 + 4. First boot ---
FIRST=1
log "waiting for Mattermost on $BASE"
until curl -fsS -m 5 -o /dev/null "$BASE/api/v4/system/ping" 2>/dev/null; do
  if [ "$(elapsed)" -ge "$DEADLINE" ]; then
    fatal "Mattermost did not answer on $BASE within ${DEADLINE}s. Check the mattermost container's logs (database connection, migrations)."
    exit 1
  fi
  nap 5
done
if [ "$(accounts)" = exist ]; then
  log "accounts exist; nothing to do (the admin secret is read on the first boot only)"
fi
ensure_admin
touch "$MARK"
log "ready"
FIRST=0

# --- 5. Watchdog ---
fails=0
while :; do
  nap 5
  st=$(accounts)
  case "$st" in
    exist) fails=0 ;;
    none)
      warn "Mattermost reports no accounts (database replaced?); going unready and re-creating the admin"
      rm -f "$MARK"
      ensure_admin
      touch "$MARK"
      fails=0
      log "ready"
      ;;
    *)
      fails=$((fails + 1))
      if [ "$fails" -ge 3 ] && [ -f "$MARK" ]; then
        warn "Mattermost is not answering; going unready until it does and an account exists"
        rm -f "$MARK"
      fi
      if [ "$fails" -ge 3 ]; then
        ensure_admin
        touch "$MARK"
        fails=0
        log "ready"
      fi
      ;;
  esac
done
{{- end -}}
