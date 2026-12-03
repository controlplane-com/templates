{{/*
Start script of the replication pairs (replication.enabled). Every broker of
a pair starts as an equal "primary" peer; the ZooKeeper lock (Curator) decides
which one serves, and the other is a backup that receives every write
synchronously. Replica i belongs to pair i/2; its peer is i XOR 1. The
instance (etc/) is rebuilt in /tmp on every boot from the values and the
secrets; only the data directories live on the volume.
*/}}
{{- define "artemis.script.replication" -}}
{{ include "artemis.script.prelude" . }}
INST=/tmp/artemis/instance
VOL=/var/lib/artemis-data
DATA="${VOL}/broker"

# --- This broker's place in the pairs ----------------------------------------
IDX="${HOSTNAME##*-}"
case "${IDX}" in ''|*[!0-9]*) log "FATAL: cannot read the replica index from HOSTNAME '${HOSTNAME}'"; exit 1 ;; esac
PAIRS="${ARTEMIS_PAIRS:-1}"
if [ "${IDX}" -ge $((2 * PAIRS)) ]; then
  log "FATAL: replica ${IDX} is beyond replication.pairs=${PAIRS} (replicas 0-$((2 * PAIRS - 1)))"; exit 1
fi
PAIR=$((IDX / 2))
PEERIDX=$((IDX ^ 1))
SELF="replica-${IDX}.${WL}.${ME}.${GVC}.cpln.local"
OTHERS=""
for j in $(seq 0 $((2 * PAIRS - 1))); do
  [ "${j}" = "${IDX}" ] && continue
  OTHERS="${OTHERS:+${OTHERS},}tcp://replica-${j}.${WL}.${ME}.${GVC}.cpln.local:61616"
done
{{- if eq (len .Values.locations) 2 }}
# Two locations (one pair each): the other location is the mirror peer. The
# pair link moves to 61617, which a serving broker always opens, because the
# client acceptors (61616 among them) may be closed here. 61616 stays second in
# the list for a peer still on a one-location config during an in-place upgrade.
PEERLOC=""
for l in ${LOCATIONS}; do [ "$l" != "${ME}" ] && PEERLOC="$l"; done
[ -n "${PEERLOC}" ] || { log "FATAL: no other location in 'locations' (${LOCATIONS})"; exit 1; }
PEERHOST="replica-${PEERIDX}.${WL}.${ME}.${GVC}.cpln.local"
OTHERS="tcp://${PEERHOST}:61617,tcp://${PEERHOST}:61616"
{{- end }}
{{ include "artemis.replication.cid" . }}
ZK_CONNECT="{{ include "artemis.replication.zkConnect" . }}"
log "replica ${IDX}: pair ${PAIR} (peer replica-${PEERIDX}), coordination id ${CID}, ${PAIRS} pair(s) in ${ME}"

# --- Layout guard ------------------------------------------------------------
# replication.enabled is fixed at install. A single broker's instance lives at
# the volume root (it mounts at /var/lib/artemis-instance), so its etc/ shows
# up here.
if [ -f "${VOL}/etc/broker.xml" ]; then
  log "FATAL: this volume holds a single-broker instance; replication.enabled cannot be turned on for an existing release. Set replication.enabled: false again, or install a new release (see the README)."
  exit 1
fi
printf 'replication\n' > "${VOL}/.artemis-layout" || { log "FATAL: cannot write to the volume ${VOL}"; exit 1; }
mkdir -p "${DATA}" || { log "FATAL: cannot create ${DATA}"; exit 1; }
{{- if eq (len .Values.locations) 2 }}

# --- Two locations: does the GVC have the peer's location? -----------------
# The platform accepts a localOptions entry for a location the GVC does not
# have and simply never runs it, so a typo leaves this pair queueing mirror
# events for a peer that never appears. Ask the GVC; fail-open on a failed
# read; FATAL only while this broker holds no journal yet.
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
      if [ -z "$(ls -A "${DATA}/journal" 2>/dev/null)" ]; then
        log "FATAL: the mirror peer's location '${PEERLOC}' (from 'locations') is not in GVC '${GVC}', which has: ${GVC_LOCS}"
        log "Refusing to create a broker that would queue mirror events for a peer that can never start. Add the location to the GVC, or fix 'locations' in your values."
        exit 1
      fi
      log "WARNING: the mirror peer's location '${PEERLOC}' is not in GVC '${GVC}', which has: ${GVC_LOCS}"
      log "This broker already holds messages, so it keeps running -- but its mirror events queue up until the peer exists."
      ;;
  esac
fi
{{- end }}

{{ include "artemis.script.externalCheck" . }}

# --- ZooKeeper credentials ---------------------------------------------------
# JAAS quotes each value in "...": a quote, backslash or whitespace in it
# breaks the login file.
ZKU="${ARTEMIS_ZK_USER:-}"; ZKP="${ARTEMIS_ZK_PASSWORD:-}"
if [ -z "${ZKU}" ] || [ -z "${ZKP}" ]; then
  log "FATAL: the ZooKeeper secret (zookeeper.credentialsSecretName) has no username or password"; exit 1
fi
case "${ZKU}${ZKP}" in *[[:space:]\\\"\']*)
  log "FATAL: the ZooKeeper secret's username or password contains whitespace, a quote or a backslash -- use letters and digits (hex)"; exit 1 ;;
esac

# A stop while waiting below (or while the instance is created) exits at once;
# the graceful stop further down replaces this once the broker runs.
trap 'log "stopped before the broker started"; exit 0' TERM INT

# --- Wait for the ZooKeeper quorum -------------------------------------------
# A broker without the lock never serves, so start only once a server of this
# location's ensemble answers `srvr` as leader or follower (real bytes: through
# the platform mesh a bare TCP connect always succeeds).
zk_ok() {
  local hp h p r
  for hp in ${ZK_CONNECT//,/ }; do
    h="${hp%:*}"; p="${hp##*:}"
    r=$(timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1" && printf srvr >&3 && cat <&3' "${h}" "${p}" 2>/dev/null)
    case "${r}" in *"Mode: leader"*|*"Mode: follower"*) return 0 ;; esac
  done
  return 1
}
t0=${SECONDS}; said=${SECONDS}
until zk_ok; do
  if [ $((SECONDS - t0)) -ge 300 ]; then
    log "FATAL: no ZooKeeper quorum after 300s (${ZK_CONNECT}) -- check the ${WL%-artemis}-zookeeper workload and its secret"; exit 1
  fi
  if [ $((SECONDS - said)) -ge 30 ]; then
    said=${SECONDS}; log "waiting for ZooKeeper quorum ($((SECONDS - t0))s)"
  fi
  sleep 3
done
log "ZooKeeper quorum reachable after $((SECONDS - t0))s"

# --- Create the instance -----------------------------------------------------
FRESH=1
rm -rf "${INST}"
"${HOME_BIN}" create --user "${ARTEMIS_USER}" --password "${ARTEMIS_PASSWORD}" --silent --require-login \
  --http-host 0.0.0.0 --relax-jolokia --java-memory "${ARTEMIS_HEAP_MB}M" \
  --replicated --clustered --cluster-user "${ARTEMIS_USER}" --cluster-password "${ARTEMIS_PASSWORD}" \
  --host "${SELF}" --staticCluster "${OTHERS}" \
  --data "${DATA}" --nio --no-autotune "${INST}" >/dev/null \
  || { log "FATAL: artemis create failed"; exit 1; }
X="${INST}/etc/broker.xml"
# Acceptors listen on every interface; the connectors keep this replica's
# address, which is what the other brokers and the clients are told.
sed -i "/<acceptor /s#tcp://${SELF}:#tcp://0.0.0.0:#" "${X}"
if grep -q "<acceptor .*tcp://${SELF}:" "${X}"; then log "FATAL: could not bind the acceptors to 0.0.0.0"; exit 1; fi
# Peers mode: both brokers of a pair are equal primaries sharing one
# coordination id; the ZooKeeper lock picks the one that serves. group-name
# keeps a broker that steps down paired with its own pair's broker.
# session-ms 18000 + session-percent 100: ZooKeeper must stay unreachable a full 18 s before a
# serving broker gives up its lock. The default session-percent (33) cuts the session to a third,
# which expired during a routine ZooKeeper rolling restart and forced a failover.
MGR="<manager><class-name>org.apache.activemq.artemis.lockmanager.zookeeper.CuratorDistributedLockManager</class-name><properties><property key=\"connect-string\" value=\"${ZK_CONNECT}\"/><property key=\"session-ms\" value=\"18000\"/><property key=\"session-percent\" value=\"100\"/><property key=\"namespace\" value=\"${WL}-${ME}\"/></properties></manager>"
HA="<ha-policy><replication><primary>${MGR}<group-name>p${PAIR}</group-name><coordination-id>${CID}</coordination-id></primary></replication></ha-policy>"
HA="${HA}" perl -0pi -e 's#<ha-policy>.*?</ha-policy>#$ENV{HA}#s' "${X}"
grep -q 'CuratorDistributedLockManager' "${X}" || { log "FATAL: could not set the replication policy in broker.xml"; exit 1; }
{{- if eq (len .Values.locations) 2 }}
# Two locations: this broker announces 61617 to its pair (the backup replicates
# from the address announced here), so the pair link survives closed client ports.
sed -i "s#<connector name=\"artemis\">tcp://${SELF}:61616<#<connector name=\"artemis\">tcp://${SELF}:61617<#" "${X}"
grep -q "<connector name=\"artemis\">tcp://${SELF}:61617<" "${X}" || { log "FATAL: could not move the pair link to 61617 in broker.xml"; exit 1; }
{{- end }}

# --- ZooKeeper login (SASL) --------------------------------------------------
# The broker's JAAS file (etc/login.config) gets the ZooKeeper client login.
cat >> "${INST}/etc/login.config" <<JAAS_EOF

Client {
   org.apache.zookeeper.server.auth.DigestLoginModule required
   username="${ZKU}"
   password="${ZKP}";
};
JAAS_EOF
# fips-mode=false: ZooKeeper's client otherwise refuses DIGEST-MD5.
# artemis.profile ends without a newline, hence the leading \n.
printf '\nJAVA_ARGS="$JAVA_ARGS -Dzookeeper.fips-mode=false"\n' >> "${INST}/etc/artemis.profile"
cd "${INST}" || exit 1

{{ include "artemis.script.common" . }}

# --- Broker properties, layered over broker.xml ------------------------------
# No client-acceptor gate: a backup never opens client ports, the serving
# broker opens them as soon as it activates. Messages move between pairs to
# where the consumers are (ON_DEMAND + redistribution).
B="${ME}-${IDX}"
cat > "${PROPS}" <<PROPS_EOF
name=${B}
acceptorConfigurations.hornetq.params.autoStart=false
clusterConfigurations.my-cluster.messageLoadBalancingType=ON_DEMAND
addressSettings."#".redistributionDelay=0
PROPS_EOF
{{- if eq (len .Values.locations) 2 }}
# Two locations: the client acceptors start CLOSED (the supervisor below opens
# them); the mirror acceptor on 61617 opens whenever this broker serves, and
# this broker's mirror goes to 127.0.0.1:61620, the mirror-proxy sidecar, which
# forwards to whichever broker of the other location's pair serves. Both
# brokers of the pair carry the same connection name, so the queue of mirror
# events not yet sent (replicated with the journal) resumes after a failover.
C="to_${PEERLOC//-/_}"
cat >> "${PROPS}" <<PROPS_EOF
acceptorConfigurations.artemis.params.autoStart=false
acceptorConfigurations.amqp.params.autoStart=false
acceptorConfigurations.stomp.params.autoStart=false
acceptorConfigurations.mqtt.params.autoStart=false
acceptorConfigurations.mirror.factoryClassName=org.apache.activemq.artemis.core.remoting.impl.netty.NettyAcceptorFactory
acceptorConfigurations.mirror.params.host=0.0.0.0
acceptorConfigurations.mirror.params.port=61617
acceptorConfigurations.mirror.params.protocols=CORE,AMQP
AMQPConnections.${C}.uri=tcp://127.0.0.1:61620?connectionTTL=10000&clientFailureCheckPeriod=2000
AMQPConnections.${C}.user=${ARTEMIS_MIRROR_USER:-}
AMQPConnections.${C}.password=${ARTEMIS_MIRROR_PASSWORD:-}
AMQPConnections.${C}.retryInterval=2000
AMQPConnections.${C}.connectionElements.mirror.type=MIRROR
AMQPConnections.${C}.connectionElements.mirror.messageAcknowledgements=true
AMQPConnections.${C}.connectionElements.mirror.queueCreation=true
AMQPConnections.${C}.connectionElements.mirror.queueRemoval=true
{{- if .Values.mirror.sync }}
AMQPConnections.${C}.connectionElements.mirror.sync=true
{{- end }}
PROPS_EOF
[ "${MIRROR_OK}" = 1 ] || log "ERROR: no usable mirror user -- the other location's mirror cannot log in to this broker until the mirror secret is fixed (then force a redeployment)"
log "mirror to ${PEERLOC} through the mirror-proxy sidecar (127.0.0.1:61620)"
{{- end }}
if [ -n "${ARTEMIS_BROKER_PROPERTIES:-}" ]; then
  printf '%s\n' "${ARTEMIS_BROKER_PROPERTIES}" >> "${PROPS}"
fi

# --- Readiness ---------------------------------------------------------------
# Ready = this broker serves, or it is a backup (synced or still syncing):
# requiring a synced backup deadlocks an ordered start when replica-0 holds
# the older journal.
printf '%s' "${B}" > /tmp/artemis/broker.name
cat > /tmp/artemis/ready.sh <<'READY_EOF'
#!/bin/bash
B=$(cat /tmp/artemis/broker.name) || exit 1
a=$(printf '%s:%s' "$ARTEMIS_USER" "$ARTEMIS_PASSWORD" | base64 -w0)
body='{"type":"read","mbean":"org.apache.activemq.artemis:broker=\"'"$B"'\"","attribute":["Active","Backup"]}'
exec 3<>/dev/tcp/127.0.0.1/8161 || exit 1
printf 'POST /console/jolokia/ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nOrigin: http://localhost\r\nAuthorization: Basic %s\r\nContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s' "$a" "${#body}" "$body" >&3
r=$(timeout 4 cat <&3)
case "$r" in *'"Active":true'*|*'"Backup":true'*) exit 0 ;; esac
exit 1
READY_EOF
chmod 700 /tmp/artemis/ready.sh

# --- Stop: let a syncing backup finish first -----------------------------------
# A rollout restarts one broker at a time. If this broker serves and its
# backup is still copying the journal (it has just restarted), stopping now
# would leave the pair with no broker able to serve until this one is back.
# Wait for the backup to finish, at most 45 s (inside the 90 s grace period).
MBEAN="org.apache.activemq.artemis:broker=\\\"${B}\\\""
graceful_stop() {
  stopping=1
  local r topo w=0
  r=$(jx "{\"type\":\"read\",\"mbean\":\"${MBEAN}\",\"attribute\":[\"Active\",\"ReplicaSync\"]}" 2>/dev/null)
  case "${r}" in
    *'"Active":true'*'"ReplicaSync":false'*|*'"ReplicaSync":false'*'"Active":true'*)
      topo=$(jx "{\"type\":\"exec\",\"mbean\":\"${MBEAN}\",\"operation\":\"listNetworkTopology\"}" 2>/dev/null \
        | tr -d '\\' | grep -o "{\"nodeID\":\"${CID}\"[^}]*}")
      case "${topo}" in
        *'"backup":"'*)
          log "STOP: waiting for the backup to finish syncing"
          while [ "${w}" -lt 45 ]; do
            sleep 2; w=$((w + 2))
            if jx "{\"type\":\"read\",\"mbean\":\"${MBEAN}\",\"attribute\":\"ReplicaSync\"}" 2>/dev/null | grep -q '"value":true'; then
              log "STOP: backup in sync (${w}s)"; break
            fi
          done
          [ "${w}" -ge 45 ] && log "STOP: gave up after 45s"
          ;;
      esac
      ;;
  esac
  kill -TERM "${pid}" 2>/dev/null
}
{{- if eq (len .Values.locations) 2 }}

{{ include "artemis.script.pairsSupervisor" . }}
pairs_supervisor &
{{- end }}

# --- Run the broker as a child -------------------------------------------------
# It exits by itself when it loses the ZooKeeper quorum (it stops rather than
# risk two brokers of a pair serving); the script then exits 1 and the platform
# restarts the container.
./bin/artemis run --properties "${PROPS}" &
pid=$!
stopping=0
trap graceful_stop TERM INT
wait "${pid}"; rc=$?
while kill -0 "${pid}" 2>/dev/null; do wait "${pid}"; rc=$?; done
log "broker exited (${rc})"
[ "${stopping}" = 1 ] && exit 0
exit 1
{{- end -}}
