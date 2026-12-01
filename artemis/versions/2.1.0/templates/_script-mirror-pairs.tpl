{{/*
Two locations with replication (one pair per location, kept in sync by the
two-way AMQP mirror). Both pieces are rendered only for that shape:
- artemis.script.pairsSupervisor: included into artemis.script.replication;
  opens and closes this broker's client acceptors.
- artemis.script.mirrorProxy: the mirror-proxy sidecar container's script.
*/}}

{{/*
pairs_supervisor runs in the background on every broker of the pair. The client
acceptors start CLOSED (autoStart=false) on every broker; the supervisor opens
them once its own broker serves:
- warm: this broker was a synced backup moments ago (an in-pair takeover). Its
  journal is the old serving broker's, so it opens at once.
- cold: the pair restarted, or the location came back. If the mirror-proxy
  refuses 127.0.0.1:61620, no broker serves in the other location and it opens
  at once. Otherwise it first catches up from the other location's serving
  broker (read through the proxy), as the single-broker mirror does; the
  active-passive primary then also holds while the other location has messages
  it lacks.
- passive (active-passive, not the primary): stays closed while the primary
  location serves clients, opens once the primary location has been unreachable
  for ARTEMIS_TAKEOVER seconds (or up but not serving clients for that plus
  ARTEMIS_CATCHUP_TIMEOUT), and closes again once it serves. The timers run
  while this broker is still a backup, so a backup that takes over after the
  primary location has been down that long opens at once.
Needs from the replication script: jx, log, MBEAN, ME, PEERLOC, WL, GVC, and
the instance directory as the working directory.
*/}}
{{- define "artemis.script.pairsSupervisor" -}}
# --- Two locations: open the client acceptors ---------------------------------
ROLE=active
if [ "${ARTEMIS_MIRROR_MODE}" = "active-passive" ] && [ "${ME}" != "${ARTEMIS_PRIMARY}" ]; then ROLE=passive; fi
log "role: ${ROLE} (mirror mode ${ARTEMIS_MIRROR_MODE}, primary ${ARTEMIS_PRIMARY})"
# acceptors start|stop: the client acceptors (61617, the mirror and the pair link, is never touched).
acceptors() {
  local op="$1" a ok
  for a in artemis amqp stomp mqtt; do
    ok=0
    for _ in 1 2 3 4 5; do
      jx "{\"type\":\"exec\",\"mbean\":\"${MBEAN},component=acceptors,name=\\\"${a}\\\"\",\"operation\":\"${op}\"}" 2>/dev/null \
        | grep -q '"status":200' && { ok=1; break; }
      sleep 2
    done
    [ "${ok}" = 1 ] || log "WARNING: could not ${op} the ${a} acceptor"
  done
}
# far_state: the other location's pair, read from each of its brokers over
# Jolokia (an HTTP answer, not a TCP connect: through the platform mesh a connect
# always succeeds). serving = a broker there has its client acceptor started;
# auth = a broker there answers but refuses this broker's admin login (the two
# locations hold different admin passwords): alive, state unknown; up = a broker
# there answers (a backup, a broker still catching up); down = no answer from
# either (the mesh's own 503 for a broker that is not ready).
far_state() {
  local j h r up=0 auth=0
  for j in 0 1; do
    h="replica-${j}.${WL}.${PEERLOC}.${GVC}.cpln.local"
    r=$(jx '{"type":"read","mbean":"org.apache.activemq.artemis:broker=*,component=acceptors,name=\"artemis\"","attribute":"Started"}' "${h}" 2>/dev/null)
    case "${r}" in
      *'"Started":true'*) echo serving; return ;;
      "HTTP/1.1 401"*|"HTTP/1.1 403"*) auth=1 ;;
      "HTTP/1.1 200"*) up=1 ;;
    esac
  done
  if [ "${auth}" = 1 ]; then echo auth; elif [ "${up}" = 1 ]; then echo up; else echo down; fi
}
# qtotal URL: the messages held in a broker's queues (internal $ queues excluded).
qtotal() {
  ./bin/artemis queue stat --url "$1" --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" \
      --maxColumnSize -1 --maxRows 100000 2>/dev/null \
    | awk -F'|' 'NF > 9 && $5 ~ /[0-9]/ { n = $2; gsub(/ /, "", n); m = $5; gsub(/ /, "", m)
                   if (n !~ /^\$/ && n != "NAME") { t += m; f = 1 } } END { if (f) print t + 0 }'
}
# catch_up: a cold start (ROLE active). Sets WHY.
FAR=tcp://127.0.0.1:61620
catch_up() {
  local t0=${SECONDS} row near=0 CATCHUP_MAX=20 MYQ='$ACTIVEMQ_ARTEMIS_MIRROR_to_'"${ME//-/_}"
  if ! (exec 3<>/dev/tcp/127.0.0.1/61620) 2>/dev/null; then
    WHY="no far broker serving"; return
  fi
  log "broker serves; client acceptors closed until caught up from ${PEERLOC}"
  WHY=timeout
  while [ $((SECONDS - t0)) -lt "${ARTEMIS_CATCHUP_TIMEOUT:-180}" ]; do
    row=$(./bin/artemis queue stat --url "${FAR}" --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" \
            --queueName "${MYQ}" --maxColumnSize -1 2>/dev/null \
          | awk -F'|' -v q="${MYQ}" '{ n = $2; gsub(/ /, "", n) } n == q { gsub(/ /, ""); print $4 " " $5; exit }')
    set -- ${row}
    if [ -n "${row}" ] && [ "$1" -ge 1 ] 2>/dev/null && [ "$2" -le "${CATCHUP_MAX}" ] 2>/dev/null; then
      near=$((near + 1))
      if [ "${near}" -ge 2 ]; then WHY="caught-up (backlog $2)"; break; fi
    else
      near=0
    fi
    sleep 3
  done
  WHY="${WHY} after $((SECONDS - t0))s"
  # active-passive primary: never open on a copy that lacks messages the other
  # location holds (a location added back after a region loss starts empty).
  if [ "${ARTEMIS_MIRROR_MODE}" = "active-passive" ]; then
    local mine peers inflight h0=${SECONDS} said=-1
    while true; do
      peers=$(qtotal "${FAR}")
      [ -z "${peers}" ] && break   # no far broker: nothing to compare against
      mine=$(qtotal "tcp://127.0.0.1:61617"); mine=${mine:-0}
      inflight=$(./bin/artemis queue stat --url "${FAR}" --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" \
                   --queueName "${MYQ}" --maxColumnSize -1 2>/dev/null \
                 | awk -F'|' -v q="${MYQ}" '{ n = $2; gsub(/ /, "", n) } n == q { m = $5; gsub(/ /, "", m); print m; exit }')
      [ "${peers}" -le $((mine + ${inflight:-0})) ] && break
      if [ "${said}" -lt 0 ] || [ $((SECONDS - said)) -ge 300 ]; then
        said=${SECONDS}
        log "HOLDING: ${PEERLOC} holds ${peers} messages and this broker ${mine} (${inflight:-0} in flight). This broker's copy lacks messages that only ${PEERLOC} holds -- the mirror copies only messages sent after a broker joins -- so the client acceptors stay CLOSED and ${PEERLOC} serves clients. To make ${PEERLOC} the primary, set mirror.primary: ${PEERLOC}. This broker opens by itself once ${PEERLOC} holds no message it lacks."
      fi
      sleep 5
    done
    [ "${said}" -ge 0 ] && WHY="${WHY}; held $((SECONDS - h0))s for messages only on ${PEERLOC}"
  fi
}
pairs_supervisor() {
  local r act open=0 synced=-100000 WARM=60 fl=-100 st down="" closed="" up=0 warned=-1
  local T=${ARTEMIS_TAKEOVER:-60} C=${ARTEMIS_CATCHUP_TIMEOUT:-180}
  while true; do
    r=$(jx "{\"type\":\"read\",\"mbean\":\"${MBEAN}\",\"attribute\":[\"Active\",\"Backup\",\"ReplicaSync\"]}" 2>/dev/null)
    case "${r}" in *'"status":200'*) : ;; *) sleep 2; continue ;; esac
    act=0
    case "${r}" in *'"Active":true'*) act=1 ;; esac
    case "${r}" in *'"Backup":true'*) case "${r}" in *'"ReplicaSync":true'*) synced=${SECONDS} ;; esac ;; esac
    if [ "${ROLE}" = passive ] && [ $((SECONDS - fl)) -ge 5 ]; then
      fl=${SECONDS}; st=$(far_state)
      if [ "${st}" = auth ]; then
        # alive but unreadable: hold the current role and count no time towards
        # a takeover or a failback (a real outage answers with nothing or a 503)
        down=""; closed=""; up=0
        if [ "${warned}" -lt 0 ] || [ $((SECONDS - warned)) -ge 60 ]; then
          warned=${SECONDS}
          log "WARN: ${PEERLOC} answers but refuses this broker's admin login -- the two locations hold different admin passwords; holding the current role (no takeover, no failback) until they match"
        fi
      elif [ "${st}" = serving ]; then
        down=""; closed=""; up=$((up + 1))
      else
        up=0
        [ -z "${closed}" ] && closed=${SECONDS}
        if [ "${st}" = down ]; then [ -z "${down}" ] && down=${SECONDS}; else down=""; fi
      fi
    fi
    if [ "${act}" = 0 ]; then
      if [ "${open}" = 1 ]; then open=0; log "this broker no longer serves; its client acceptors stopped with it"; fi
    elif [ "${open}" = 0 ]; then
      if [ "${ROLE}" = passive ]; then
        if [ -n "${down}" ] && [ $((SECONDS - down)) -ge "${T}" ]; then
          acceptors start; open=1
          log "TAKEOVER: primary location ${PEERLOC} unreachable for $((SECONDS - down))s -- CLIENTS OPEN"
        elif [ -n "${closed}" ] && [ $((SECONDS - closed)) -ge $((T + C)) ]; then
          acceptors start; open=1
          log "TAKEOVER: primary location ${PEERLOC} up but not serving clients for $((SECONDS - closed))s -- CLIENTS OPEN"
        fi
      elif [ $((SECONDS - synced)) -le "${WARM}" ]; then
        acceptors start; open=1
        log "CLIENTS OPEN (in-pair takeover)"
      else
        catch_up
        acceptors start; open=1
        log "CLIENTS OPEN (${WHY})"
      fi
    elif [ "${ROLE}" = passive ] && [ "${up}" -ge 2 ]; then
      acceptors stop; open=0
      log "FAILBACK: primary location ${PEERLOC} serves clients again -- client acceptors CLOSED"
    fi
    sleep 2
  done
}
{{- end -}}

{{/*
mirror-proxy sidecar (two locations with replication). It listens on
127.0.0.1:61620, the local broker's mirror address, and forwards to the mirror
acceptor (61617) of whichever broker of the OTHER location's pair serves. One
backend per far broker, each checked with an AMQP protocol header on 61617:
only a serving broker opens 61617, so only it answers. The check holds no
credentials and this container reads no secret.
The listener is open only while a far broker passes the check: a mirror
connection that is accepted and then closed leaves Artemis idle for about a
minute, while a refused one is retried every 2 s. So the listener starts
closed, every far server starts DOWN, and the gate loop opens it once one is UP.
*/}}
{{- define "artemis.script.mirrorProxy" -}}
log() { echo "[mirror-proxy] $*"; }
ME="${CPLN_LOCATION##*/}"
WL="${CPLN_WORKLOAD##*/}"
GVC="${CPLN_GVC}"
PEERLOC=""
for l in ${ARTEMIS_LOCATIONS}; do if [ "$l" != "${ME}" ]; then PEERLOC="$l"; fi; done
[ -n "${PEERLOC}" ] || { log "FATAL: no other location in '${ARTEMIS_LOCATIONS}'"; exit 1; }
CFG=/tmp/haproxy.cfg
N=$((2 * ${ARTEMIS_PAIRS:-1}))
{
cat <<'EOF'
global
  log stdout format raw local0
  maxconn 256
  stats socket ipv4@127.0.0.1:61621 level admin

defaults
  mode tcp
  log global
  option tcplog
  timeout connect 5s
  timeout client 1h
  timeout server 1h
  timeout check 4s

resolvers mesh
  parse-resolv-conf
  resolve_retries 3
  timeout resolve 1s
  timeout retry 1s
  hold valid 10s
  hold obsolete 30s
  hold other 5m
  hold refused 5m
  hold nx 5m
  hold timeout 5m

frontend mirror_in
  bind 127.0.0.1:61620
EOF
for j in $(seq 0 $((N - 1))); do
  echo "  use_backend far_${j} if { nbsrv(far_${j}) gt 0 }"
done
echo "  default_backend far_0"
for j in $(seq 0 $((N - 1))); do
  H="replica-${j}.${WL}.${PEERLOC}.${GVC}.cpln.local"
  cat <<EOF

backend far_${j}
  option tcp-check
  tcp-check connect
  # the AMQP 1.0 SASL protocol header; only a serving broker's 61617 answers it
  tcp-check send-binary 414d515003010000
  tcp-check expect binary 414d5150
  server r${j} ${H}:61617 check inter 2s fall 2 rise 2 init-state down on-marked-down shutdown-sessions resolvers mesh resolve-prefer ipv4 init-addr last,libc,none
EOF
done
} > "${CFG}" || { log "FATAL: cannot write ${CFG}"; exit 1; }
haproxy -c -q -f "${CFG}" || { log "FATAL: the generated HAProxy configuration is invalid"; exit 1; }
log "following the serving broker of ${PEERLOC} (${N} brokers, AMQP header check on 61617)"

# --- Gate: the listener is open only while a far broker serves -------------
adm() { exec 5<>/dev/tcp/127.0.0.1/61621 || return 1; printf '%s\n' "$1" >&5; timeout 2 cat <&5; exec 5<&-; }
gate() {
  local open=1 up i
  # Close the listener as soon as the admin socket answers (no broker
  # connects this early; the broker starts far more slowly than HAProxy).
  for i in $(seq 1 50); do
    if adm "disable frontend mirror_in" >/dev/null 2>&1; then open=0; break; fi
    sleep 0.1
  done
  if [ "${open}" = 0 ]; then log "mirror port CLOSED until a far broker serves"
  else log "WARNING: could not reach the HAProxy admin socket to close the mirror port"; fi
  while kill -0 "${HP}" 2>/dev/null; do
    up=$(adm "show stat" 2>/dev/null | awk -F, '$1 ~ /^far_/ && $2 ~ /^r[0-9]+$/ && $18 == "UP" {n++} END {print n+0}')
    if [ "${up:-0}" -gt 0 ] && [ "${open}" = 0 ]; then
      adm "enable frontend mirror_in" >/dev/null 2>&1 && open=1 && log "far broker serving: mirror port OPEN"
    elif [ "${up:-0}" = 0 ] && [ "${open}" = 1 ]; then
      adm "disable frontend mirror_in" >/dev/null 2>&1 && open=0 && log "no far broker serving: mirror port CLOSED"
    fi
    sleep 1
  done
}
haproxy -W -db -f "${CFG}" &
HP=$!
gate &
trap 'kill -TERM "${HP}" 2>/dev/null' TERM INT
wait "${HP}"; rc=$?
while kill -0 "${HP}" 2>/dev/null; do wait "${HP}"; rc=$?; done
log "haproxy exited (${rc})"
exit 1
{{- end -}}
