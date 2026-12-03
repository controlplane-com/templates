{{/*
Start script of the single broker and of the two-location mirror (replication
off). The shared prelude and per-boot user handling are in _script-common.tpl.
*/}}
{{- define "artemis.script.start" -}}
{{ include "artemis.script.prelude" . }}
INST=/var/lib/artemis-instance

# --- Layout guard ------------------------------------------------------------
# replication.enabled is fixed at install: a volume that held a replication
# pair's broker is never reused as a single broker.
if [ "$(cat "${INST}/.artemis-layout" 2>/dev/null)" = replication ]; then
  log "FATAL: this volume holds a replication broker; replication.enabled cannot be turned off for an existing release. Set replication.enabled: true again."
  exit 1
fi

PEERLOC=""
for l in ${LOCATIONS}; do [ "$l" != "${ME}" ] && PEERLOC="$l"; done
PEER=""
if [ -n "${PEERLOC}" ]; then
  PEER="replica-0.${WL}.${PEERLOC}.${GVC}.cpln.local"
  log "location ${ME}; mirror peer ${PEERLOC} (${PEER})"
else
  log "location ${ME}; single broker, no mirror"
fi

# --- Two locations: does the GVC have the peer's location? -----------------
# The platform accepts a localOptions entry for a location the GVC does not
# have and simply never runs it, so a typo leaves this broker queueing mirror
# events for a peer that never appears. Ask the GVC; fail-open on a failed
# read; FATAL only on a fresh instance.
if [ -n "${PEERLOC}" ]; then
  GVC_LOCS=""
  if gvc_read; then
    GVC_LOCS=$(printf '%s' "${GVC_BODY}" | tr -d ' \n\r' \
      | sed -n 's/.*"locationLinks":\[\([^]]*\)\].*/\1/p' \
      | tr ',' '\n' | sed 's#.*/##;s/"//g' | tr '\n' ' ')
  fi
  if [ "${GVC_HTTP}" != "200" ] || [ -z "${GVC_LOCS}" ]; then
    log "WARNING: could not read the location list of GVC '${GVC}' (HTTP ${GVC_HTTP}) -- skipping the location check."
  else
    case " ${GVC_LOCS} " in
      *" ${PEERLOC} "*) log "GVC location check OK -- '${GVC}' has ${ME} and ${PEERLOC}" ;;
      *)
        if [ ! -f "${INST}/etc/broker.xml" ]; then
          log "FATAL: the mirror peer's location '${PEERLOC}' (from 'locations') is not in GVC '${GVC}', which has: ${GVC_LOCS}"
          log "Refusing to create a broker that would queue mirror events for a peer that can never start. Add the location to the GVC, or fix 'locations' in your values."
          exit 1
        fi
        log "WARNING: the mirror peer's location '${PEERLOC}' is not in GVC '${GVC}', which has: ${GVC_LOCS}"
        log "This broker is already initialised, so it keeps serving -- but its mirror events queue up until the peer exists."
        ;;
    esac
  fi
fi
{{ include "artemis.script.externalCheck" . }}

# --- First boot: create the instance ---------------------------------------
# The same `artemis create` the image's docker-run.sh runs, with the arguments
# quoted, run only while the engine-created etc/broker.xml is absent.
FRESH=0
if [ ! -f "${INST}/etc/broker.xml" ]; then
  FRESH=1
  log "creating the broker instance in ${INST}"
  "${HOME_BIN}" create --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" --silent --require-login \
    --http-host 0.0.0.0 --relax-jolokia --java-memory "${ARTEMIS_HEAP_MB}M" "${INST}" >/dev/null \
    || { log "FATAL: artemis create failed"; exit 1; }
fi
cd "${INST}" || exit 1

{{ include "artemis.script.common" . }}

# --- Broker properties, layered over broker.xml ------------------------------
# Client acceptors start CLOSED; the gate below opens them. The mirror has its
# own always-open acceptor on 61617, which is also the readiness port.
mkdir -p "${PROPS%/*}"
cat > "${PROPS}" <<PROPS_EOF
name=${ME}
acceptorConfigurations.artemis.params.autoStart=false
acceptorConfigurations.amqp.params.autoStart=false
acceptorConfigurations.stomp.params.autoStart=false
acceptorConfigurations.hornetq.params.autoStart=false
acceptorConfigurations.mqtt.params.autoStart=false
acceptorConfigurations.mirror.factoryClassName=org.apache.activemq.artemis.core.remoting.impl.netty.NettyAcceptorFactory
acceptorConfigurations.mirror.params.host=0.0.0.0
acceptorConfigurations.mirror.params.port=61617
acceptorConfigurations.mirror.params.protocols=CORE,AMQP
PROPS_EOF
# The mirror logs in to the PEER as the mirror user (mirror.credentialsSecretName),
# which both brokers hold from the same secret.
if [ -n "${PEERLOC}" ]; then
  C="to_${PEERLOC//-/_}"
  cat >> "${PROPS}" <<PROPS_EOF
AMQPConnections.${C}.uri=tcp://${PEER}:61617?connectionTTL=10000&clientFailureCheckPeriod=2000
AMQPConnections.${C}.user=${ARTEMIS_MIRROR_USER:-}
AMQPConnections.${C}.password=${ARTEMIS_MIRROR_PASSWORD:-}
AMQPConnections.${C}.retryInterval=2000
AMQPConnections.${C}.connectionElements.mirror.type=MIRROR
AMQPConnections.${C}.connectionElements.mirror.messageAcknowledgements=true
AMQPConnections.${C}.connectionElements.mirror.queueCreation=true
AMQPConnections.${C}.connectionElements.mirror.queueRemoval=true
{{- if and .Values.mirror.sync (eq (len .Values.locations) 2) }}
AMQPConnections.${C}.connectionElements.mirror.sync=true
{{- end }}
PROPS_EOF
  [ "${MIRROR_OK}" = 1 ] || log "ERROR: no usable mirror user -- the peer's mirror cannot log in to this broker until the mirror secret is fixed (then force a redeployment)"
fi

# Application-user and mirror permissions, and the queues (rendered by the chart).
if [ -n "${ARTEMIS_BROKER_PROPERTIES:-}" ]; then
  printf '%s\n' "${ARTEMIS_BROKER_PROPERTIES}" >> "${PROPS}"
fi

# --- Gate: open the client acceptors ----------------------------------------
# ROLE is single (one location), active (active-active, or the primary of
# active-passive) or passive (the other location of active-passive).
# single: open as soon as the broker has started.
# active: open once this broker has caught up from its peer (the peer's
#   mirror queue towards us has a consumer and at most CATCHUP_MAX messages on
#   two polls in a row), or after ARTEMIS_CATCHUP_TIMEOUT seconds when the peer
#   cannot be reached. A small backlog rather than exactly 0: while the peer is
#   taking writes its mirror queue always holds a few events in flight.
# passive: stay closed while the primary serves clients; open once the primary
#   broker has been unreachable for ARTEMIS_TAKEOVER seconds (a primary that
#   is up but still catching up is not taken over unless it stays closed past
#   its own catch-up timeout as well); close again once the primary serves
#   again, which moves failover clients back to it.
ROLE=single
if [ -n "${PEERLOC}" ]; then
  ROLE=active
  if [ "${ARTEMIS_MIRROR_MODE}" = "active-passive" ] && [ "${ME}" != "${ARTEMIS_PRIMARY}" ]; then ROLE=passive; fi
fi
log "role: ${ROLE} (mirror mode ${ARTEMIS_MIRROR_MODE:-n/a}, primary ${ARTEMIS_PRIMARY:-n/a})"

MB="org.apache.activemq.artemis:broker=\\\"${ME}\\\""
# acceptors start|stop: the client acceptors (the mirror's 61617 is never touched).
acceptors() {
  local op="$1" a ok
  for a in artemis amqp stomp mqtt; do
    ok=0
    for _ in 1 2 3 4 5; do
      jx "{\"type\":\"exec\",\"mbean\":\"${MB},component=acceptors,name=\\\"${a}\\\"\",\"operation\":\"${op}\"}" 2>/dev/null \
        | grep -q '"status":200' && { ok=1; break; }
      sleep 2
    done
    [ "${ok}" = 1 ] || log "WARNING: could not ${op} the ${a} acceptor"
  done
}
# peer_state: the primary's state, read from its own broker over Jolokia
# (an HTTP answer, not a TCP connect: through the platform mesh a connect
# always succeeds). serving = its client acceptor is started; up = the broker
# answers but its client acceptor is closed (starting or catching up);
# auth = the broker answers with an HTTP 4xx: 401/403 refuse this broker's
# admin login (the two locations hold different admin passwords), 429 is the
# console's login rate limit after repeated failures: alive, state unknown;
# down = no answer.
peer_state() {
  local r
  r=$(jx "{\"type\":\"read\",\"mbean\":\"org.apache.activemq.artemis:broker=\\\"${PEERLOC}\\\",component=acceptors,name=\\\"artemis\\\"\",\"attribute\":\"Started\"}" "${PEER}" 2>/dev/null)
  case "${r}" in
    *'"value":true'*) echo serving ;;
    *'"status":200'*) echo up ;;
    "HTTP/1.1 4"*) echo auth ;;
    *) echo down ;;
  esac
}
# qtotal URL: the messages held in a broker's queues (internal $ queues excluded).
qtotal() {
  ./bin/artemis queue stat --url "$1" --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" \
      --maxColumnSize -1 --maxRows 100000 2>/dev/null \
    | awk -F'|' 'NF > 9 && $5 ~ /[0-9]/ { n = $2; gsub(/ /, "", n); m = $5; gsub(/ /, "", m)
                   if (n !~ /^\$/ && n != "NAME") { t += m; f = 1 } } END { if (f) print t + 0 }'
}
started() {
  until jx "{\"type\":\"read\",\"mbean\":\"${MB}\",\"attribute\":\"Started\"}" 2>/dev/null | grep -q '"value":true'; do sleep 2; done
}
gate() {
  started
  local t0=${SECONDS} why="no peer"
  if [ "${ROLE}" = "active" ]; then
    log "broker started; client acceptors closed until caught up from ${PEERLOC}"
    local MYQ='$ACTIVEMQ_ARTEMIS_MIRROR_to_'"${ME//-/_}" row CATCHUP_MAX=20 near=0
    why="timeout"
    while [ $((SECONDS - t0)) -lt "${ARTEMIS_CATCHUP_TIMEOUT:-180}" ]; do
      row=$(./bin/artemis queue stat --url "tcp://${PEER}:61617" --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" \
              --queueName "${MYQ}" --maxColumnSize -1 2>/dev/null \
            | awk -F'|' -v q="${MYQ}" '{ n = $2; gsub(/ /, "", n) } n == q { gsub(/ /, ""); print $4 " " $5; exit }')
      set -- ${row}
      if [ -n "${row}" ] && [ "$1" -ge 1 ] 2>/dev/null && [ "$2" -le "${CATCHUP_MAX}" ] 2>/dev/null; then
        near=$((near + 1))
        if [ "${near}" -ge 2 ]; then why="caught-up (backlog $2)"; break; fi
      else
        near=0
      fi
      sleep 3
    done
    why="${why} after $((SECONDS - t0))s"
    # active-passive primary: never open on a copy that is missing messages the
    # other broker holds -- a primary location added back after a region loss
    # (or added later) starts empty, because the mirror copies only new events.
    # Hold closed while the peer holds more than this broker plus what is still
    # in flight; the other broker then takes over (primary up but not serving),
    # and this broker opens by itself once the difference is gone.
    if [ "${ARTEMIS_MIRROR_MODE}" = "active-passive" ]; then
      local mine peers inflight h0=${SECONDS} said=-1 PQ='$ACTIVEMQ_ARTEMIS_MIRROR_to_'"${ME//-/_}"
      while true; do
        peers=$(qtotal "tcp://${PEER}:61617")
        [ -z "${peers}" ] && break   # peer unreachable: nothing to compare against
        mine=$(qtotal "tcp://127.0.0.1:61617"); mine=${mine:-0}
        inflight=$(./bin/artemis queue stat --url "tcp://${PEER}:61617" --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" \
                     --queueName "${PQ}" --maxColumnSize -1 2>/dev/null \
                   | awk -F'|' -v q="${PQ}" '{ n = $2; gsub(/ /, "", n) } n == q { m = $5; gsub(/ /, "", m); print m; exit }')
        [ "${peers}" -le $((mine + ${inflight:-0})) ] && break
        if [ "${said}" -lt 0 ] || [ $((SECONDS - said)) -ge 300 ]; then
          said=${SECONDS}
          log "HOLDING: ${PEERLOC} holds ${peers} messages and this broker ${mine} (${inflight:-0} in flight). This broker's copy lacks messages that only ${PEERLOC} holds -- the mirror copies only messages sent after a broker joins -- so the client acceptors stay CLOSED and ${PEERLOC} serves clients. To make ${PEERLOC} the primary, set mirror.primary: ${PEERLOC}. This broker opens by itself once ${PEERLOC} holds no message it lacks."
        fi
        sleep 5
      done
      [ "${said}" -ge 0 ] && why="${why}; held $((SECONDS - h0))s for messages only on ${PEERLOC}"
    fi
  fi
  acceptors start
  log "client acceptors OPEN (${why})"
}
standby() {
  started
  local open=0 down="" closed="" up=0 warned=-1 polled=-100 st="" T=${ARTEMIS_TAKEOVER:-60} C=${ARTEMIS_CATCHUP_TIMEOUT:-180}
  log "broker started; standing by -- client acceptors stay closed while the primary ${PEERLOC} serves clients"
  while true; do
    # after a 4xx (a refused login) poll only every 60 s, so this loop does not
    # keep the primary's console login rate limit tripped
    if [ "${st}" = auth ] && [ $((SECONDS - polled)) -lt 60 ]; then sleep 5; continue; fi
    polled=${SECONDS}; st=$(peer_state)
    if [ "${st}" = auth ]; then
      # alive but unreadable: hold the current role and count no time towards
      # a takeover or a failback (a real outage answers with nothing or a 503)
      down=""; closed=""; up=0
      if [ "${warned}" -lt 0 ] || [ $((SECONDS - warned)) -ge 60 ]; then
        warned=${SECONDS}
        log "WARN: ${PEERLOC} answers but refuses this broker's admin login (HTTP 401/403, or 429 after repeated failures) -- the two locations hold different admin passwords; holding the current role (no takeover, no failback) until they match"
      fi
    elif [ "${st}" = serving ]; then
      down=""; closed=""; up=$((up + 1))
      if [ "${open}" = 1 ] && [ "${up}" -ge 2 ]; then
        acceptors stop; open=0
        log "FAILBACK: primary ${PEERLOC} serves clients again -- client acceptors CLOSED"
      fi
    else
      up=0
      [ -z "${closed}" ] && closed=${SECONDS}
      if [ "${st}" = down ]; then [ -z "${down}" ] && down=${SECONDS}; else down=""; fi
      if [ "${open}" = 0 ]; then
        if [ -n "${down}" ] && [ $((SECONDS - down)) -ge "${T}" ]; then
          acceptors start; open=1
          log "TAKEOVER: primary ${PEERLOC} unreachable for $((SECONDS - down))s -- client acceptors OPEN"
        elif [ $((SECONDS - closed)) -ge $((T + C)) ]; then
          acceptors start; open=1
          log "TAKEOVER: primary ${PEERLOC} up but not serving clients for $((SECONDS - closed))s -- client acceptors OPEN"
        fi
      fi
    fi
    sleep 5
  done
}
case "${ROLE}" in
  passive) standby & ;;
  *) gate & ;;
esac

# --- Run the broker as a child, forwarding SIGTERM for a graceful stop -------
./bin/artemis run --properties "${PROPS}" &
pid=$!
stopping=0
trap 'stopping=1; kill -TERM "${pid}" 2>/dev/null' TERM INT
wait "${pid}"; rc=$?
while kill -0 "${pid}" 2>/dev/null; do wait "${pid}"; rc=$?; done
log "broker exited (${rc})"
[ "${stopping}" = 1 ] && exit 0
exit 1
{{- end -}}
