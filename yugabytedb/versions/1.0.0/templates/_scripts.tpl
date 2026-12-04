{{/*
Start scripts. They hold NO credentials (passwords arrive as cpln://secret env
vars), so they are rendered inline into args through yugabytedb.inlineScript
rather than mounted from a secret that would need its own reveal grant.
*/}}

{{/*
Shared prelude for both tiers. Expects TIER (master|tserver) and
YBTPL_WORKLOAD / YBTPL_LOCATIONS in the environment. Sets LOCATION, INDEX,
SELF_FQDN, DATA_DIR and FRESH.
*/}}
{{- define "yugabytedb.script.prelude" -}}
log() { echo "[yugabytedb] $*"; }
logerr() { echo "[yugabytedb] $*" >&2; }

# CPLN_LOCATION is a full link (/org/o/location/aws-us-east-1); the replica
# index is the last dash-separated field of a stateful replica's HOSTNAME.
LOCATION="${CPLN_LOCATION##*/}"
INDEX="${HOSTNAME##*-}"
GVC="${CPLN_GVC:-}"
SELF_FQDN="replica-${INDEX}.${YBTPL_WORKLOAD}.${LOCATION}.${GVC}.cpln.local"
DATA_DIR="/mnt/disk0/yb-data/${TIER}"
FRESH=true
[ -f "${DATA_DIR}/instance" ] && FRESH=false
log "${TIER} ${SELF_FQDN} starting (fresh data directory: ${FRESH})"

# --- Guard: never run in a location the release did not declare ---
# defaultOptions pins undeclared locations to 0 replicas; this is the last line
# of defence. A server there would advertise a placement no tablet asks for.
case " ${YBTPL_LOCATIONS} " in
  *" ${LOCATION} "*) : ;;
  *) logerr "FATAL: running in location '${LOCATION}', which is not in the configured locations (${YBTPL_LOCATIONS}). Remove it from the GVC or add it to 'locations'."
     exit 1 ;;
esac

# --- RPC bind address and mesh self-hairpin avoidance ---
# Every server advertises its own replicaDirect FQDN (unique per location, stable
# across restarts) and dials it itself (a master finds itself in
# --master_addresses that way). Through the mesh that is a call to its own VIP,
# which is reset while the replica is not ready, so pin ONLY this replica's own
# name to its own pod IP; every other workload still resolves it through mesh DNS.
# RPC binds to that same name, so the private address servers register is the
# FQDN too. Rejected forms, each seen breaking `list_all_masters`/leader lookup:
#   0.0.0.0              registers the bare hostname ({workload}-0), the same in
#                        every location;
#   <pod IP>,127.0.0.1   goes stale when a replica restarts with a new IP, and
#                        peers then fall back to 127.0.0.1 and reach THEMSELVES;
#   the pod's cluster DNS name  contains the GVC alias as namespace, so it is
#                        also the same in every location.
POD_IP=$(hostname -i 2>/dev/null | awk '{print $1}')
if [ -n "${POD_IP}" ]; then
  RPC_HOST="${SELF_FQDN}"
else
  logerr "WARNING: could not read this replica's IP -- binding RPC to 0.0.0.0"
  POD_IP=127.0.0.1
  RPC_HOST=0.0.0.0
fi
if ! grep -q " ${SELF_FQDN}\$" /etc/hosts 2>/dev/null; then
  echo "${POD_IP} ${SELF_FQDN}" >> /etc/hosts
fi

# --- GVC location check ---
# The platform stores a localOptions entry for a location the GVC lacks without
# any error, so a typo in `locations` would leave the cluster waiting forever
# for servers that never appear. Ask the GVC. Hard-fail only on a FRESH data
# directory: on a member with data a missing location looks exactly like a
# location outage, and surviving that is the point of the product.
# `timeout` bounds each call; the worst case is 3*8 + 2*2 = 28 s.
TIMEOUT_CMD="timeout 8"
command -v timeout >/dev/null 2>&1 || TIMEOUT_CMD=""
GVC_LOCS=""
for _try in 1 2 3; do
  if GVC_JSON=$(${TIMEOUT_CMD} curl -sS --max-time 6 \
        -H "Authorization: ${CPLN_TOKEN:-}" \
        "${CPLN_ENDPOINT:-http://api.cpln.io}/org/${CPLN_ORG:-}/gvc/${GVC}" 2>/dev/null); then
    GVC_LOCS=$(printf '%s' "${GVC_JSON}" | tr -d ' \n' \
      | sed -n 's/.*"locationLinks":\[\([^]]*\)\].*/\1/p' \
      | tr ',' '\n' | sed 's#.*/##;s/"//g' | tr '\n' ' ')
    [ -n "${GVC_LOCS}" ] && break
  fi
  sleep 2
done
if [ -z "${GVC_LOCS}" ]; then
  logerr "WARNING: could not read the locations of GVC '${GVC}' -- skipping the GVC location check."
else
  MISSING=""
  for loc in ${YBTPL_LOCATIONS}; do
    case " ${GVC_LOCS} " in *" ${loc} "*) : ;; *) MISSING="${MISSING}${loc} " ;; esac
  done
  if [ -z "${MISSING}" ]; then
    log "GVC location check OK -- '${GVC}' has every configured location (${YBTPL_LOCATIONS})"
  elif [ "${FRESH}" = "true" ]; then
    logerr "FATAL: locations in 'locations' are not in GVC '${GVC}': ${MISSING% } (the GVC has: ${GVC_LOCS% })."
    logerr "FATAL: refusing to start a cluster whose servers can never all appear. Add the location(s) to the GVC, or remove them from 'locations'."
    exit 1
  else
    logerr "WARNING: locations in 'locations' are not in GVC '${GVC}': ${MISSING% } (the GVC has: ${GVC_LOCS% }). This server has data, so it keeps running."
  fi
fi
{{- end -}}


{{- define "yugabytedb.script.master" -}}
#!/bin/bash
set -uo pipefail
TIER=master
{{ include "yugabytedb.script.prelude" . }}


exec /home/yugabyte/bin/yb-master \
  --fs_data_dirs=/mnt/disk0 \
  --master_addresses="${YBTPL_MASTER_ADDRESSES}" \
  --replication_factor="${YBTPL_REPLICATION_FACTOR}" \
  --rpc_bind_addresses="${RPC_HOST}:7100" \
  --server_broadcast_addresses="${SELF_FQDN}:7100" \
  --webserver_interface=0.0.0.0 \
  --placement_cloud=cpln \
  --placement_region="${LOCATION}" \
  --placement_zone="${LOCATION}" \
  --memory_limit_hard_bytes="${YBTPL_MEMORY_LIMIT_BYTES}" \
  --use_memory_defaults_optimized_for_ysql=true \
  --durable_wal_write=true \
  --callhome_enabled=false \
  --logtostderr
{{- end -}}


{{/*
The tserver start script. On replica 0 of the first location it also runs the
bootstrap in the background: placement, then passwords, app role and database.
It runs on EVERY boot (it is idempotent), which is also the password rotation
path: change the secret, then force-redeploy the tserver workload.
*/}}
{{- define "yugabytedb.script.tserver" -}}
#!/bin/bash
set -uo pipefail
TIER=tserver
{{ include "yugabytedb.script.prelude" . }}


ysql_socket() { ls -d /tmp/.yb.*5433 2>/dev/null | head -1; }

# YCQL first: its roles live in the masters' catalog, so this works with one
# tserver up, before this replica can turn ready (see ycql_gate).
ycql_password_once() {
  # Log in with the secret's password first (already applied), then with the
  # built-in default (first boot). The password goes through a 0600 cqlshrc
  # file and a statement file, never argv.
  local rc cql pw ok="" q="'"
  rc=$(mktemp); cql=$(mktemp); chmod 600 "${rc}" "${cql}"
  printf "ALTER ROLE cassandra WITH PASSWORD = '%s';\n" "${YBTPL_SUPERUSER_PASSWORD//${q}/${q}${q}}" > "${cql}"
  for pw in "${YBTPL_SUPERUSER_PASSWORD}" cassandra; do
    printf '[authentication]\nusername = cassandra\npassword = %s\n' "${pw}" > "${rc}"
    if ycqlsh 127.0.0.1 9042 --cqlshrc="${rc}" -f "${cql}" >/tmp/yb-bootstrap.log 2>&1; then
      ok=yes; break
    fi
  done
  rm -f "${rc}" "${cql}"
  if [ -z "${ok}" ]; then
    if grep -qi 'authenticat\|password\|credentials' /tmp/yb-bootstrap.log && [ $(( $(date +%s) - BOOT_START )) -lt 300 ]; then
      # Right after a restart YCQL rejects even the correct password for a
      # while (its role data is not loaded yet; seen live ~7 s after start).
      # Retry for the first 5 minutes before calling it a real mismatch.
      logerr "bootstrap FAILED: ycql-password (YCQL refused both passwords; retrying while it settles)"
      return 1
    elif grep -qi 'authenticat\|password\|credentials' /tmp/yb-bootstrap.log; then
      # Neither the secret's password nor the default works: the YCQL
      # password was changed by hand, or the secret was rotated. YCQL has no
      # trusted local login, so this cannot be fixed from here.
      logerr "bootstrap WARNING: ycql-password (the cassandra role accepts neither the secret's superuserPassword nor the default; change it with ycqlsh using the current password -- see Password rotation in the README)"
    else
      logerr "bootstrap FAILED: ycql-password ($(grep -m1 -i error /tmp/yb-bootstrap.log))"
      return 1
    fi
  fi
  return 0
}

bootstrap_once() {
  local sock placement="" loc
  for v in YBTPL_SUPERUSER_PASSWORD YBTPL_APP_USER YBTPL_APP_PASSWORD YBTPL_APP_DATABASE; do
    if [ -z "${!v:-}" ]; then
      logerr "bootstrap FAILED: credentials (the secret has no value for ${v}; it needs the keys superuserPassword, username, password and database)"
      return 1
    fi
  done
  if [ "${YBTPL_YCQL_ENABLED}" = "true" ] && [ -z "${YCQL_DONE:-}" ]; then
    ycql_password_once || return 1
    YCQL_DONE=yes
  fi
  sock=$(ysql_socket)
  for loc in ${YBTPL_LOCATIONS}; do
    placement="${placement:+${placement},}cpln.${loc}.${loc}"
  done
  if ! yb-admin --master_addresses "${YBTPL_MASTER_ADDRESSES}" \
        modify_placement_info "${placement}" "${YBTPL_REPLICATION_FACTOR}" >/tmp/yb-bootstrap.log 2>&1; then
    logerr "bootstrap FAILED: placement ($(tail -1 /tmp/yb-bootstrap.log))"
    return 1
  fi
  # Passwords never reach argv: psql reads them from the environment with
  # \getenv and quotes them itself (:'var' and :"var").
  if ! ysqlsh -h "${sock}" -p 5433 -U yugabyte -d yugabyte -X -q -v ON_ERROR_STOP=1 >/tmp/yb-bootstrap.log 2>&1 <<'SQL'
\getenv superpw YBTPL_SUPERUSER_PASSWORD
\getenv appuser YBTPL_APP_USER
\getenv apppw YBTPL_APP_PASSWORD
\getenv appdb YBTPL_APP_DATABASE
ALTER ROLE yugabyte WITH PASSWORD :'superpw';
SELECT 'CREATE ROLE ybtpl_credentials_applied NOLOGIN' WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'ybtpl_credentials_applied') \gexec
SELECT 'GRANT ybtpl_credentials_applied TO yugabyte' WHERE NOT EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.roleid JOIN pg_roles u ON u.oid = m.member WHERE r.rolname = 'ybtpl_credentials_applied' AND u.rolname = 'yugabyte') \gexec
SELECT format('CREATE ROLE %I LOGIN', :'appuser') WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'appuser') \gexec
ALTER ROLE :"appuser" WITH LOGIN PASSWORD :'apppw';
SELECT format('CREATE DATABASE %I OWNER %I', :'appdb', :'appuser') WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'appdb') \gexec
SQL
  then
    logerr "bootstrap FAILED: ysql-credentials ($(grep -m1 -i error /tmp/yb-bootstrap.log))"
    return 1
  fi
  return 0
}

BOOT_START=$(date +%s)

bootstrap() {
  local start now last=0
  start=$(date +%s)
  # Wait for YSQL on the local socket (trusted for `yugabyte` only).
  until [ -n "$(ysql_socket)" ] && ysqlsh -h "$(ysql_socket)" -p 5433 -U yugabyte -d yugabyte -X -tAc 'select 1' >/dev/null 2>&1; do
    now=$(date +%s)
    if [ $((now - last)) -ge 30 ]; then
      log "bootstrap waiting for YSQL ($((now - start)) s)"
      last=${now}
    fi
    if [ $((now - start)) -ge 1200 ]; then
      logerr "bootstrap FAILED: wait-for-ysql (YSQL has not answered for 20 minutes; check the masters and this tserver's log above). Still retrying."
      start=${now}
    fi
    sleep 5
  done
  until bootstrap_once; do
    sleep 5
  done
  log "bootstrap complete"
}

# The readiness probe also needs /tmp/ybtpl-ycql-gate: until then the mesh
# sends this replica no traffic. It opens once YCQL takes the secret's
# password, so the built-in cassandra/cassandra never answers a caller. It
# needs only the masters and the bootstrapping tserver, never a ready peer.
ycql_gate() {
  local rc refused_since=""
  rm -f /tmp/ybtpl-ycql-gate
  if [ "${YBTPL_YCQL_ENABLED}" != "true" ]; then
    touch /tmp/ybtpl-ycql-gate; return 0
  fi
  rc=$(mktemp); chmod 600 "${rc}"
  while :; do
    printf '[authentication]\nusername = cassandra\npassword = %s\n' "${YBTPL_SUPERUSER_PASSWORD:-}" > "${rc}"
    if ycqlsh 127.0.0.1 9042 --cqlshrc="${rc}" -e 'SELECT release_version FROM system.local' >/tmp/yb-gate.log 2>&1; then
      break
    fi
    if grep -qi 'authenticat\|password\|credentials' /tmp/yb-gate.log; then
      printf '[authentication]\nusername = cassandra\npassword = cassandra\n' > "${rc}"
      if ycqlsh 127.0.0.1 9042 --cqlshrc="${rc}" -e 'SELECT release_version FROM system.local' >/dev/null 2>&1; then
        refused_since=""   # still the default: stay closed until the bootstrap applies the secret
      else
        # Neither password works (changed by hand, or the secret rotated before
        # YCQL was): the default is gone, so opening is safe. Wait 2 minutes
        # first -- right after a start YCQL refuses every password for a while.
        refused_since=${refused_since:-$(date +%s)}
        if [ $(( $(date +%s) - refused_since )) -ge 120 ]; then
          logerr "WARNING: YCQL accepts neither the secret's superuserPassword nor the default for the cassandra role; opening anyway (see Password rotation in the README)"
          break
        fi
      fi
    fi
    sleep 3
  done
  rm -f "${rc}"
  touch /tmp/ybtpl-ycql-gate
  log "YCQL default password closed: replica may turn ready"
}
ycql_gate &

if [ "${LOCATION}" = "${YBTPL_LOCATIONS%% *}" ] && [ "${INDEX}" = "0" ]; then
  bootstrap &
fi

YCQL_FLAGS="--start_cql_proxy=false"
if [ "${YBTPL_YCQL_ENABLED}" = "true" ]; then
  YCQL_FLAGS="--start_cql_proxy=true --use_cassandra_authentication=true --cql_proxy_bind_address=0.0.0.0:9042"
fi

exec /home/yugabyte/bin/yb-tserver \
  --fs_data_dirs=/mnt/disk0 \
  --tserver_master_addrs="${YBTPL_MASTER_ADDRESSES}" \
  --rpc_bind_addresses="${RPC_HOST}:9100" \
  --server_broadcast_addresses="${SELF_FQDN}:9100" \
  --webserver_interface=0.0.0.0 \
  --pgsql_proxy_bind_address=0.0.0.0:5433 \
  --placement_cloud=cpln \
  --placement_region="${LOCATION}" \
  --placement_zone="${LOCATION}" \
  --memory_limit_hard_bytes="${YBTPL_MEMORY_LIMIT_BYTES}" \
  --use_memory_defaults_optimized_for_ysql=true \
  --durable_wal_write=true \
  --ysql_enable_auth=true \
  --ysql_hba_conf_csv="local all yugabyte trust,host all +ybtpl_credentials_applied all scram-sha-256,host all yugabyte all reject,host all all all scram-sha-256" \
  --start_redis_proxy=false \
  --enable_ysql_conn_mgr=false \
  --callhome_enabled=false \
  ${YCQL_FLAGS} \
  --logtostderr
{{- end -}}
