{{/*
Pieces shared by the two start scripts (artemis.script.start for the single
broker and the two-location mirror, artemis.script.replication for the pairs).
Both are rendered INLINE into the container args through artemis.inlineScript
(every $ doubled), so they need no secret of their own. They hold no
credentials: those arrive as env vars from the user's prerequisite secrets and
are written only to files inside the container (mode 0600) at boot.
*/}}

{{/*
Prelude: shell setup, this replica's location, workload and GVC, the location
guard, and the helpers both scripts use (gvc_get, jx).
*/}}
{{- define "artemis.script.prelude" -}}
umask 077
HOME_BIN=/opt/artemis/bin/artemis
PROPS=/tmp/artemis/broker.properties
log() { echo "[artemis] $*"; }
mkdir -p /tmp/artemis

ME="${CPLN_LOCATION##*/}"
WL="${CPLN_WORKLOAD##*/}"
GVC="${CPLN_GVC}"
LOCATIONS="${ARTEMIS_LOCATIONS}"

# --- Location guard --------------------------------------------------------
# defaultOptions runs nothing outside the listed locations; this is the
# backstop should a replica ever start in a location the values do not list.
case " ${LOCATIONS} " in
  *" ${ME} "*) : ;;
  *) log "FATAL: this replica runs in location '${ME}', which 'locations' does not list (${LOCATIONS}). Refusing to start."; exit 1 ;;
esac

# gvc_get: this GVC as JSON from the Control Plane API. The image has no curl:
# HTTP/1.1 over bash /dev/tcp (the API's proxy refuses HTTP/1.0). Sets GVC_HTTP.
gvc_get() {
  local ep="${CPLN_ENDPOINT:-http://api.cpln.io}" hp host port status h sz n chunk chunked=0
  hp="${ep#http://}"; hp="${hp%%/*}"; host="${hp%%:*}"; port=80
  [ "$hp" != "$host" ] && port="${hp##*:}"
  exec 3<>"/dev/tcp/${host}/${port}" || return 1
  printf 'GET /org/%s/gvc/%s HTTP/1.1\r\nHost: %s\r\nAuthorization: %s\r\nAccept: application/json\r\nConnection: close\r\n\r\n' \
    "${CPLN_ORG}" "${GVC}" "${host}" "${CPLN_TOKEN}" >&3
  IFS= read -r -t 10 status <&3 || { exec 3<&-; return 1; }
  status="${status%$'\r'}"; set -- ${status}; GVC_HTTP="$2"
  while IFS= read -r -t 10 h <&3; do
    h="${h%$'\r'}"; [ -z "$h" ] && break
    case "${h,,}" in transfer-encoding:*chunked*) chunked=1 ;; esac
  done
  if [ "${chunked}" = 1 ]; then
    while IFS= read -r -t 10 sz <&3; do
      sz="${sz%$'\r'}"; sz="${sz%%;*}"; [ -z "$sz" ] && continue
      n=$((16#$sz)); [ "$n" -eq 0 ] && break
      IFS= read -r -t 10 -N "$n" chunk <&3; printf '%s' "$chunk"
    done
  else
    timeout 10 cat <&3
  fi
  exec 3<&-
}
# gvc_read: GVC_BODY and GVC_HTTP, retried for up to ~40 s.
gvc_read() {
  GVC_BODY=""; GVC_HTTP=000
  local attempt body
  for attempt in 1 2 3 4 5 6 7 8; do
    body=$(export LC_ALL=C; gvc_get; echo " HTTP=${GVC_HTTP}")
    GVC_HTTP="${body##* HTTP=}"; GVC_BODY="${body% HTTP=*}"
    [ "${GVC_HTTP}" = "200" ] && return 0
    sleep 5
  done
  return 1
}

# jx JSON [HOST]: one Jolokia request to this broker, or to HOST's broker.
# HTTP/1.1 with the peer's own Host: the platform mesh answers an HTTP/1.0
# request, or one for another host, with nothing.
jx() {
  local b="$1" h="${2:-localhost}" a
  a=$(printf '%s:%s' "${ARTEMIS_USER}" "${ARTEMIS_PASSWORD}" | base64 -w0)
  exec 4<>"/dev/tcp/${2:-127.0.0.1}/8161" || return 1
  printf 'POST /console/jolokia/ HTTP/1.1\r\nHost: %s\r\nConnection: close\r\nOrigin: http://localhost\r\nAuthorization: Basic %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s' \
    "$h" "$a" "${#b}" "$b" >&4
  timeout 5 cat <&4
  exec 4<&-
}
{{- end -}}

{{/*
externalAccess: the per-broker hostnames are served by the GVC's dedicated
load balancer. Without it the domain never routes, which the platform does not
report anywhere this broker can see, so say it in the log. Never fatal.
*/}}
{{- define "artemis.script.externalCheck" -}}
if [ "${ARTEMIS_EXTERNAL:-}" = "true" ]; then
  if gvc_read; then
    case "$(printf '%s' "${GVC_BODY}" | tr -d ' \n\r')" in
      *'"loadBalancer":{'*'"dedicated":true'*) log "externalAccess: the GVC's dedicated load balancer is on" ;;
      *) log "WARNING: externalAccess needs the GVC's dedicated load balancer, which is off -- clients outside Control Plane cannot reach the brokers until it is enabled on GVC '${GVC}'" ;;
    esac
  else
    log "WARNING: could not read GVC '${GVC}' (HTTP ${GVC_HTTP}) to check that its dedicated load balancer, which externalAccess needs, is on"
  fi
fi
{{- end -}}

{{/*
Every boot, in the instance directory: the users and roles from the secrets,
the heap and the console's ignore-scheme. FRESH=1 when this boot created the
instance.
*/}}
{{- define "artemis.script.common" -}}
# --- Every boot: the secret is the source of truth for the admin login ------
# Other users in the files are left alone.
HASH=$("${HOME_BIN}" mask --hash "${ARTEMIS_PASSWORD}" 2>/dev/null | sed -n 's/^result: //p')
if [ -z "${HASH}" ]; then log "FATAL: could not hash the password from the credentials secret"; exit 1; fi
awk -v u="${ARTEMIS_USER}" -v h="${HASH}" '
  { k = $0; sub(/[ \t]*=.*/, "", k); gsub(/^[ \t]+/, "", k) }
  k == u { if (!done) print u " = ENC(" h ")"; done = 1; next }
  { print }
  END { if (!done) print u " = ENC(" h ")" }' etc/artemis-users.properties > etc/artemis-users.properties.new \
  && mv etc/artemis-users.properties.new etc/artemis-users.properties
awk -v u="${ARTEMIS_USER}" '
  /^[ \t]*amq[ \t]*=/ {
    found = 1; v = $0; sub(/^[^=]*=/, "", v); n = split(v, a, ","); has = 0
    for (i = 1; i <= n; i++) { x = a[i]; gsub(/[ \t]/, "", x); if (x == u) has = 1 }
    if (!has) { line = $0; sub(/[ \t]+$/, "", line); gsub(/[ \t]/, "", v); print line (v == "" ? " " : ",") u; next }
  }
  { print }
  END { if (!found) print "amq = " u }' etc/artemis-roles.properties > etc/artemis-roles.properties.new \
  && mv etc/artemis-roles.properties.new etc/artemis-roles.properties
log "admin user '${ARTEMIS_USER}' applied from the credentials secret"

# --- Every boot: application users and the mirror user ----------------------
# Each applicationUsers secret is a user in role app<i> (i = its index); what
# the role may do is set per address pattern in broker.properties. With two
# locations the mirror secret is a user in role mirror, which the PEER's mirror
# logs in as. Users and roles from the previous boot are removed first, so
# taking an entry out of the values revokes its login. The admin keeps role
# amq; app and mirror roles never get the console (hawtio.role=amq) or
# management.
APPS_FILE=etc/.application-users
MIRROR_FILE=etc/.mirror-user
prev=""; [ -f "${APPS_FILE}" ] && prev=$(cat "${APPS_FILE}")
[ -f "${MIRROR_FILE}" ] && prev="${prev} $(cat "${MIRROR_FILE}")"
awk -v drop=" ${prev} " -v admin="${ARTEMIS_USER}" '
  { k = $0; sub(/[ \t]*=.*/, "", k); gsub(/^[ \t]+/, "", k) }
  k != "" && k != admin && index(drop, " " k " ") { next }
  { print }' etc/artemis-users.properties > etc/artemis-users.properties.new \
  && mv etc/artemis-users.properties.new etc/artemis-users.properties
grep -Ev '^[[:space:]]*(app[0-9]+|mirror)[[:space:]]*=' etc/artemis-roles.properties > etc/artemis-roles.properties.new
mv etc/artemis-roles.properties.new etc/artemis-roles.properties
now=""
for i in $(seq 0 $(( ${ARTEMIS_APP_COUNT:-0} - 1 ))); do
  uv="ARTEMIS_APP_${i}_USER"; pv="ARTEMIS_APP_${i}_PASSWORD"; u="${!uv}"; p="${!pv}"
  if [ -z "${u}" ] || [ -z "${p}" ]; then
    log "ERROR: applicationUsers[${i}]: its secret has no username or password -- this application cannot log in"; continue
  fi
  case "${u}" in *[!A-Za-z0-9._@-]*)
    log "ERROR: applicationUsers[${i}]: username '${u}' may only contain letters, digits and . _ @ - -- this application cannot log in"; continue ;;
  esac
  if [ "${u}" = "${ARTEMIS_USER}" ] || [ "${u}" = "${ARTEMIS_MIRROR_USER:-}" ]; then
    log "ERROR: applicationUsers[${i}]: username '${u}' is the admin's or the mirror's -- give the application its own username; skipped"; continue
  fi
  case " ${now} " in *" ${u} "*)
    log "ERROR: applicationUsers[${i}]: username '${u}' is used by another application user; skipped"; continue ;;
  esac
  h=$("${HOME_BIN}" mask --hash "${p}" 2>/dev/null | sed -n 's/^result: //p')
  [ -z "${h}" ] && { log "ERROR: applicationUsers[${i}]: could not hash its password; skipped"; continue; }
  printf '%s = ENC(%s)\n' "${u}" "${h}" >> etc/artemis-users.properties
  printf 'app%s = %s\n' "${i}" "${u}" >> etc/artemis-roles.properties
  now="${now} ${u}"
  log "application user '${u}' applied (role app${i})"
done
printf '%s\n' "${now# }" > "${APPS_FILE}"
: > "${MIRROR_FILE}"
MIRROR_OK=0
if [ -n "${ARTEMIS_MIRROR_USER:-}${ARTEMIS_MIRROR_PASSWORD:-}" ]; then
  mu="${ARTEMIS_MIRROR_USER:-}"; mp="${ARTEMIS_MIRROR_PASSWORD:-}"
  if [ -z "${mu}" ] || [ -z "${mp}" ]; then
    log "ERROR: the mirror secret has no username or password -- the peer's mirror cannot log in to this broker"
  elif [ "${mu}" = "${ARTEMIS_USER}" ]; then
    if [ "${FRESH:-0}" = 1 ]; then
      log "FATAL: the mirror secret's username '${mu}' is the admin's -- give the mirror its own username (mirror.credentialsSecretName)"; exit 1
    fi
    log "ERROR: the mirror secret's username '${mu}' is the admin's -- give the mirror its own username (mirror.credentialsSecretName); the mirror user was NOT applied"
  else
    case "${mu}${mp}" in *[[:space:]\\\"\']*)
      log "ERROR: the mirror secret's username or password contains whitespace, a quote or a backslash -- use letters and digits (hex); the mirror user was NOT applied" ;;
    *)
      h=$("${HOME_BIN}" mask --hash "${mp}" 2>/dev/null | sed -n 's/^result: //p')
      if [ -z "${h}" ]; then
        log "ERROR: could not hash the mirror password; the mirror user was NOT applied"
      else
        printf '%s = ENC(%s)\n' "${mu}" "${h}" >> etc/artemis-users.properties
        printf 'mirror = %s\n' "${mu}" >> etc/artemis-roles.properties
        printf '%s\n' "${mu}" > "${MIRROR_FILE}"
        MIRROR_OK=1
        log "mirror user '${mu}' applied (role mirror)"
      fi ;;
    esac
  fi
fi

# --- Every boot: heap from resources.memory ---------------------------------
sed -i -E "s/-Xmx[0-9]+[GgMmKk]?/-Xmx${ARTEMIS_HEAP_MB}M/; s/-Xms[0-9]+[GgMmKk]?/-Xms$((ARTEMIS_HEAP_MB / 2))M/" etc/artemis.profile

# --- Every boot: console behind the platform's TLS edge ---------------------
# The public endpoint ends TLS at the edge, so the browser's https Origin
# reaches Jolokia over plain HTTP and is discarded, leaving the console empty
# after login. Jolokia's own access file says to enable <ignore-scheme/> for a
# TLS-terminating proxy.
sed -i 's#<!--[[:space:]]*ignore-scheme/[[:space:]]*-->#<ignore-scheme/>#' etc/jolokia-access.xml
grep -q '<ignore-scheme/>' etc/jolokia-access.xml \
  || log "WARNING: could not enable <ignore-scheme/> in etc/jolokia-access.xml; the public console may be empty after login"
{{- end -}}
