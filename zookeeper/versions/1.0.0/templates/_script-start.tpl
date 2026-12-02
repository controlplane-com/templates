{{/*
Server start script. Rendered INLINE into the container args through
zookeeper.inlineScript (every $ doubled), so it needs no secret of its own.
It holds no credentials: those arrive as ZK_USER / ZK_PASSWORD /
ZK_QUORUM_PASSWORD env vars from the user's prerequisite secret, and are
written only to files inside the container (mode 0600) at boot.

It runs as root, writes zoo.cfg, the JAAS files and myid on EVERY boot (the
image's entrypoint writes zoo.cfg only once, which would freeze the first
boot's config), then drops to the image's zookeeper user (uid 1000) the way
the image's own entrypoint does.
*/}}
{{- define "zookeeper.script.start" -}}
set -euo pipefail
umask 077
log() { echo "[zookeeper] $*"; }

ME="${CPLN_LOCATION##*/}"
WL="${CPLN_WORKLOAD##*/}"
GVC="${CPLN_GVC}"
IDX="${HOSTNAME##*-}"
TOPOLOGY="${ZK_TOPOLOGY}"
LOCATIONS="${ZK_LOCATIONS:-}"
DATA=/data
TXLOG=/data/datalog

# --- Credentials -------------------------------------------------------------
# JAAS quotes each value in "...": a quote, backslash or whitespace in it breaks
# the login silently, so refuse it here with the key's name.
BAD='[[:space:]"\\]'
if [ -z "${ZK_USER:-}" ] || [[ ! "${ZK_USER}" =~ ^[A-Za-z0-9._-]+$ ]]; then
  log "FATAL: the credentials secret's 'username' must be letters, digits, '.', '_' or '-'."; exit 1
fi
if [ -z "${ZK_PASSWORD:-}" ] || [[ "${ZK_PASSWORD}" =~ $BAD ]]; then
  log "FATAL: the credentials secret's 'password' is empty or contains a space, quote or backslash. Use a hex password (openssl rand -hex 24)."; exit 1
fi
if [ -z "${ZK_QUORUM_PASSWORD:-}" ] || [[ "${ZK_QUORUM_PASSWORD}" =~ $BAD ]]; then
  log "FATAL: the credentials secret's 'quorumPassword' is empty or contains a space, quote or backslash. Use a hex password (openssl rand -hex 24)."; exit 1
fi
if [[ ! "${IDX}" =~ ^[0-9]+$ ]]; then
  log "FATAL: cannot read this replica's index from hostname '${HOSTNAME}'."; exit 1
fi

# --- Fresh data? ---------------------------------------------------------------
FRESH=true
if ls "${DATA}"/version-2/snapshot.* >/dev/null 2>&1 || ls "${TXLOG}"/version-2/log.* >/dev/null 2>&1; then
  FRESH=false
fi

# --- Membership: myid and the server list -----------------------------------
SERVERS=""
if [ "${TOPOLOGY}" = "global" ]; then
  # One server per listed location; myid is the location's 1-based position in
  # the list, so the list order is fixed at install.
  [ "${IDX}" = 0 ] || { log "FATAL: topology global runs one server per location; this is replica ${IDX}."; exit 1; }
  MYID=0; i=0
  for l in ${LOCATIONS}; do
    i=$((i + 1))
    [ "$l" = "${ME}" ] && MYID=$i
    SERVERS="${SERVERS}server.$i=replica-0.${WL}.$l.${GVC}.cpln.local:2888:3888;2181
"
  done
  if [ "${MYID}" = 0 ]; then
    log "FATAL: this server runs in location '${ME}', which 'locations' does not list (${LOCATIONS}). Refusing to start."; exit 1
  fi
  TOTAL=$i

  # The platform accepts a location the GVC does not have and simply runs
  # nothing there, so a typo leaves an ensemble with fewer members than it
  # counts on. Ask the GVC (HTTP/1.1 via wget, the workload's own token).
  # Fail-open on a failed read; FATAL only on fresh data.
  GVC_LOCS=""
  for attempt in 1 2 3 4; do
    BODY=$(timeout 12 wget -q -T 10 -t 1 -O - \
      --header="Authorization: ${CPLN_TOKEN:-}" --header="Accept: application/json" \
      "${CPLN_ENDPOINT:-http://api.cpln.io}/org/${CPLN_ORG:-}/gvc/${GVC}" 2>/dev/null) || BODY=""
    GVC_LOCS=$(printf '%s' "${BODY}" | tr -d ' \n\r' \
      | sed -n 's/.*"locationLinks":\[\([^]]*\)\].*/\1/p' \
      | tr ',' '\n' | sed 's#.*/##;s/"//g' | grep -v '^$' | tr '\n' ' ') || GVC_LOCS=""
    [ -n "${GVC_LOCS}" ] && break
    sleep 5
  done
  if [ -z "${GVC_LOCS}" ]; then
    log "WARNING: could not read the location list of GVC '${GVC}' -- skipping the location check."
  else
    MISSING=""; PRESENT=0
    for l in ${LOCATIONS}; do
      case " ${GVC_LOCS} " in
        *" $l "*) PRESENT=$((PRESENT + 1)) ;;
        *) MISSING="${MISSING}$l " ;;
      esac
    done
    if [ $((2 * PRESENT)) -le "${TOTAL}" ]; then
      if [ "${FRESH}" = true ]; then
        log "FATAL: only ${PRESENT} of the ${TOTAL} listed locations (${LOCATIONS}) exist in GVC '${GVC}' (which has: ${GVC_LOCS% }), so the ensemble can never reach a majority."
        log "Add the missing location(s) to the GVC, or fix 'locations' in your values."; exit 1
      fi
      log "WARNING: only ${PRESENT} of the ${TOTAL} listed locations exist in GVC '${GVC}' -- below the majority the ensemble needs."
    elif [ -n "${MISSING}" ]; then
      if [ "${FRESH}" = true ]; then
        log "FATAL: listed locations are not in GVC '${GVC}': ${MISSING% }. The ensemble would form with no fault tolerance; refusing to create it."
        log "Add the missing location(s) to the GVC, or fix 'locations' in your values."; exit 1
      fi
      log "WARNING: listed locations are not in GVC '${GVC}': ${MISSING% }. This server already has data, so it keeps serving."
    else
      log "GVC location check OK -- '${GVC}' has every listed location (${LOCATIONS})."
    fi
  fi
else
  # perLocation: an independent ensemble of ZK_REPLICAS servers in this location.
  if [ -n "${LOCATIONS}" ]; then
    case " ${LOCATIONS} " in
      *" ${ME} "*) : ;;
      *) log "FATAL: this server runs in location '${ME}', which 'locations' does not list (${LOCATIONS}). Refusing to start."; exit 1 ;;
    esac
  fi
  N="${ZK_REPLICAS}"
  [ "${IDX}" -lt "${N}" ] || { log "FATAL: replica ${IDX} is outside this location's ${N}-server ensemble."; exit 1; }
  MYID=$((IDX + 1))
  i=0
  while [ "$i" -lt "${N}" ]; do
    SERVERS="${SERVERS}server.$((i + 1))=replica-$i.${WL}.${ME}.${GVC}.cpln.local:2888:3888;2181
"
    i=$((i + 1))
  done
fi
# The connect string clients of this location use (zookeeper.connectString,
# the helper consumer charts call). Logged, and kept in /tmp/zk-connect.
CONNECT="{{ include "zookeeper.connectString" (dict "release" .Release.Name "gvc" .Values.global.cpln.gvc "topology" .Values.topology "replicas" .Values.replicas "locations" .Values.locations "location" "${ME}") }}"

# A server must never start on another server's data: in global the myid is
# the location's position in the list, so reordering the list would swap
# identities. The wizard keeps the list fixed; YAML edits land here.
mkdir -p "${TXLOG}"
if [ -f "${DATA}/myid" ] && [ "$(cat "${DATA}/myid")" != "${MYID}" ]; then
  log "FATAL: ${DATA}/myid is $(cat "${DATA}/myid"), but this server is now myid ${MYID}. The ensemble's membership (topology, replicas or the order of locations) changed since install. Restore the installed values, or install a new release."
  exit 1
fi
echo "${MYID}" > "${DATA}/myid"

# --- zoo.cfg (rewritten on every boot) --------------------------------------
# Keys QuorumPeerConfig does not know become system properties (zookeeper.KEY),
# which is how 4lw.*, authProvider.* and enforce.auth.* take effect.
cat > /conf/zoo.cfg <<EOF
dataDir=${DATA}
dataLogDir=${TXLOG}
tickTime=2000
initLimit=10
syncLimit=5
maxClientCnxns=0
standaloneEnabled=false
reconfigEnabled=false
quorumListenOnAllIPs=true
admin.enableServer=false
4lw.commands.whitelist=ruok,srvr,mntr
autopurge.snapRetainCount=3
autopurge.purgeInterval=1
authProvider.sasl=org.apache.zookeeper.server.auth.SASLAuthenticationProvider
enforce.auth.enabled=true
enforce.auth.schemes=sasl
quorum.auth.enableSasl=true
quorum.auth.learnerRequireSasl=true
quorum.auth.serverRequireSasl=true
quorum.auth.learner.saslLoginContext=QuorumLearner
quorum.auth.server.saslLoginContext=QuorumServer
quorum.cnxn.threads.size=20
${SERVERS}
EOF

# --- JAAS: the server's logins, and a client login for operators ------------
cat > /conf/jaas.conf <<EOF
Server {
  org.apache.zookeeper.server.auth.DigestLoginModule required
  user_${ZK_USER}="${ZK_PASSWORD}";
};
QuorumServer {
  org.apache.zookeeper.server.auth.DigestLoginModule required
  user_zkquorum="${ZK_QUORUM_PASSWORD}";
};
QuorumLearner {
  org.apache.zookeeper.server.auth.DigestLoginModule required
  username="zkquorum"
  password="${ZK_QUORUM_PASSWORD}";
};
EOF
cat > /conf/client-jaas.conf <<EOF
Client {
  org.apache.zookeeper.server.auth.DigestLoginModule required
  username="${ZK_USER}"
  password="${ZK_PASSWORD}";
};
EOF
chmod 600 /conf/jaas.conf /conf/client-jaas.conf
chown zookeeper:zookeeper /conf/zoo.cfg /conf/jaas.conf
chown -R zookeeper:zookeeper "${DATA}"
[ -d /logs ] && chown -R zookeeper:zookeeper /logs

printf '%s\n' "${CONNECT}" > /tmp/zk-connect
chmod 644 /tmp/zk-connect
log "myid ${MYID} in ${ME} (${TOPOLOGY}); fresh data: ${FRESH}; ensemble: $(printf '%s' "${SERVERS}" | tr '\n' ' ')"
log "clients connect with: ${CONNECT}"

unset ZK_PASSWORD ZK_QUORUM_PASSWORD
exec gosu zookeeper zkServer.sh start-foreground
{{- end -}}
