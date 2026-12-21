#!/bin/bash
# pgEdge node start script (pgedge chart 5.x). Mounted from the startup secret
# together with the cluster topology (/pgedge/topology) and Spock's Zero
# Downtime Add Node procedure (/pgedge/zodan.sql).
#
# Roles
#   pgedge_admin  bootstrap superuser: Spock, replication between nodes, backups.
#                 Password from the admin credentials secret; never given to apps.
#   <username>    the application role from the credentials secret: NOSUPERUSER.
#                 It owns schema public and everything it creates, but not the
#                 database: a database owner can change the settings every admin
#                 session starts with. Every superuser session pins its own
#                 search_path (pg_catalog, pgedge), so no object the
#                 application creates is ever run by the superuser.
#
# App-access gate
#   Every node keeps pg_hba.conf closed to the application role until the node
#   holds the cluster's data: a fresh node until it has formed the cluster or
#   joined it, a restarted node until it has caught up with its peers. A closed
#   node rejects the application role, so HAProxy's health check fails and
#   clients are routed to another node. pgedge_admin is never gated.
#
# Fresh data directory
#   initial  no peer has ever formed a cluster: create the Spock node and the
#            full subscription mesh (the first install).
#   join     a peer already holds a formed cluster (scale-up, a new location, a
#            lost volume): copy the data from a peer with Spock's add_node
#            procedure (Z0DAN) before the gate opens.
set -euo pipefail

# --- Identity ---------------------------------------------------------------
LOCATION=$(basename "${CPLN_LOCATION}")
REPLICA_INDEX=$(echo "${HOSTNAME}" | awk -F'-' '{print $NF}')
WORKLOAD_NAME=$(basename "${CPLN_WORKLOAD}")
GVC="${CPLN_GVC}"
SELF_FQDN="replica-${REPLICA_INDEX}.${WORKLOAD_NAME}.${LOCATION}.${GVC}.cpln.local"
node_name() { echo "$(echo "$1" | tr '-' '_')_$2"; }
NODE_NAME=$(node_name "${LOCATION}" "${REPLICA_INDEX}")
ADMIN_USER=pgedge_admin
P="[pgedge] ${NODE_NAME}:"

log()   { echo "${P} $*"; }
warn()  { echo "${P} WARNING: $*" >&2; }
fatal() { echo "${P} FATAL: $*" >&2; exit 1; }

# --- PostgreSQL binaries: found at runtime, never hard-coded ------------------
PG_BIN=""
PG_BIN_FOUND=""
for d in /usr/pgsql-*/bin; do
  [ -x "${d}/postgres" ] || continue
  PG_BIN_FOUND="${PG_BIN_FOUND}${d} "
  PG_BIN="${d}"
done
if [ -z "${PG_BIN_FOUND}" ] || [ "$(echo ${PG_BIN_FOUND} | wc -w)" -ne 1 ]; then
  fatal "expected exactly one PostgreSQL install (/usr/pgsql-*/bin/postgres) in this image, found: ${PG_BIN_FOUND:-none}"
fi
export PATH="${PG_BIN}:${PATH}"

# --- Credentials ----------------------------------------------------------------
for v in PG_USERNAME PG_PASSWORD PG_DATABASE PG_ADMIN_PASSWORD; do
  [ -n "${!v:-}" ] || fatal "${v} is empty -- check the credentials secrets named in your values (README, Prerequisites)"
done
# Role and database names: letters, digits and underscore, up to 63 characters
# (PostgreSQL's limit), in any order. SQL always quotes them (psql variables,
# format('%I')), and pg_hba.conf, the HAProxy health check and PgBouncer take
# them as plain words, which this character set keeps safe. A name that is a
# pg_hba.conf keyword would change the meaning of the access rule, so those are
# refused too. Passwords are never placed in SQL text by hand: psql variables
# quote them.
IDENT_RE='^[A-Za-z0-9_]{1,63}$'
[[ "${PG_USERNAME}" =~ ${IDENT_RE} ]] || fatal "username '${PG_USERNAME}' must match ${IDENT_RE} (letters, digits, underscore; at most 63 characters)"
[[ "${PG_DATABASE}" =~ ${IDENT_RE} ]] || fatal "database '${PG_DATABASE}' must match ${IDENT_RE} (letters, digits, underscore; at most 63 characters)"
for n in "${PG_USERNAME}" "${PG_DATABASE}"; do
  case "${n,,}" in
    all|sameuser|samerole|samegroup|replication) fatal "'${n}' is a pg_hba.conf keyword and cannot be used as a username or database name" ;;
  esac
done
case "${PG_USERNAME}" in
  "${ADMIN_USER}"|postgres|pgbouncer) fatal "username '${PG_USERNAME}' is reserved; choose another application username" ;;
esac
case "${PG_DATABASE}" in
  postgres|template0|template1|pgbouncer) fatal "database '${PG_DATABASE}' is reserved; choose another database name" ;;
esac
[ "${PG_PASSWORD}" != "${PG_ADMIN_PASSWORD}" ] || fatal "the admin password must differ from the application password"
case "${PG_PASSWORD}${PG_ADMIN_PASSWORD}" in
  *$'\n'*|*$'\r'*) fatal "a password contains a line break; remove it from the credentials secret" ;;
esac
APP_PW_SHA=$(printf '%s' "${PG_PASSWORD}" | sha256sum | cut -d' ' -f1)

# libpq reads the admin password from a passfile -- for this script, for
# dblink, and for Spock's own connections between nodes, which inherit this
# environment from the server. Connection strings stored in Spock's catalogs
# therefore carry no password.
RUN_DIR=/tmp/pgedge
mkdir -p "${RUN_DIR}"
chmod 700 "${RUN_DIR}"
pgpass_escape() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/:/\\:/g'; }
( umask 077; printf '*:5432:*:%s:%s\n' "${ADMIN_USER}" "$(pgpass_escape "${PG_ADMIN_PASSWORD}")" > "${RUN_DIR}/pgpass" )
export PGPASSFILE="${RUN_DIR}/pgpass"

# --- Topology -------------------------------------------------------------------
# "location replicas" per line, rendered from values into the startup secret. It
# is a file, not env, so that a scale change does not restart the running nodes:
# new nodes join through add_node while the existing ones keep serving.
TOPOLOGY_FILE=/pgedge/topology
ALL_NODES=()      # "fqdn|node_name"
TOPO_LOCATIONS=""
load_topology() {   # leaves the previous topology in place if the file cannot be read
  local loc n i nodes=() locs=""
  [ -s "${TOPOLOGY_FILE}" ] || return 1
  while read -r loc n || [ -n "${loc}" ]; do   # the last line has no newline
    [ -n "${loc}" ] || continue
    [[ "${n}" =~ ^[0-9]+$ ]] || return 1
    locs="${locs}${loc} "
    for ((i = 0; i < n; i++)); do
      nodes+=("replica-${i}.${WORKLOAD_NAME}.${loc}.${GVC}.cpln.local|$(node_name "${loc}" "${i}")")
    done
  done < "${TOPOLOGY_FILE}" || return 1
  [ "${#nodes[@]}" -gt 0 ] || return 1
  ALL_NODES=("${nodes[@]}"); TOPO_LOCATIONS="${locs}"
}
load_topology || fatal "the topology file ${TOPOLOGY_FILE} is missing or empty"
MESH_ID=$(tr '\n' ' ' < "${TOPOLOGY_FILE}")

# --- Guard: never form a node identity in an undeclared location ----------------
case " ${TOPO_LOCATIONS} " in
  *" ${LOCATION} "*) : ;;
  *) fatal "running in location '${LOCATION}', which is not in the configured location list (${TOPO_LOCATIONS}). Remove this location from the GVC, or add it to 'locations' in your values." ;;
esac
IN_TOPOLOGY=0
for ni in "${ALL_NODES[@]}"; do [ "${ni%%|*}" = "${SELF_FQDN}" ] && IN_TOPOLOGY=1; done
[ "${IN_TOPOLOGY}" = 1 ] || fatal "replica ${REPLICA_INDEX} is beyond the configured replica count for ${LOCATION}"

# --- Held start: print a reason every 30 s, never start PostgreSQL ---------------
# The readiness probe fails while the hold file exists, so a stateful rollout
# stops at this node and nothing on the volume is touched.
HOLD=/tmp/pgedge-major-guard
SERVING=/tmp/pgedge-serving
rm -f "${HOLD}" "${SERVING}"
hold() {
  printf '%s\n' "$@" | sed "s/^/${P} /" > "${HOLD}"
  trap 'exit 0' TERM INT
  while :; do cat "${HOLD}" >&2; sleep 30 & wait $! || true; done
}

SERVER_MAJOR=$("${PG_BIN}/postgres" -V 2>/dev/null | sed -nE 's/^postgres \(PostgreSQL\) ([0-9]+).*/\1/p' || true)
if [ -n "${SERVER_MAJOR}" ] && [ -s "${PGDATA}/PG_VERSION" ]; then
  DATA_MAJOR=$(tr -dc '0-9' < "${PGDATA}/PG_VERSION" || true)
  if [ -n "${DATA_MAJOR}" ] && [ "${DATA_MAJOR}" != "${SERVER_MAJOR}" ]; then
    hold "REFUSING TO START: the data directory was created by PostgreSQL ${DATA_MAJOR}, but this image (${CPLN_IMAGE:-unknown}) runs PostgreSQL ${SERVER_MAJOR}." \
         "PostgreSQL has NOT been started and nothing on the volume was changed. Your data is intact." \
         "FIX: set 'image' back to a PostgreSQL ${DATA_MAJOR} pgEdge image and run the upgrade again."
  fi
fi

# A data directory from pgedge 4.x or earlier: the application role is its
# bootstrap superuser, which PostgreSQL cannot demote. 5.x needs a new release.
if [ -s "${PGDATA}/PG_VERSION" ] && [ ! -f "${PGDATA}/pgedge-v5" ]; then
  hold "REFUSING TO START: this data directory was created by pgedge 4.x or earlier, where the application user is the database superuser." \
       "pgedge 5.x cannot change that in place. PostgreSQL has NOT been started and nothing on the volume was changed." \
       "FIX: roll back to your previous chart version (cpln helm rollback ${PGEDGE_RELEASE:-RELEASE_NAME}), then move to 5.x with a backup and restore into a NEW release (README, \"Upgrading from 4.x\")."
fi
if [ -f "${PGDATA}/pgedge-v5" ]; then
  REC_DB=$(sed -n 's/^database=//p' "${PGDATA}/pgedge-v5")
  REC_USER=$(sed -n 's/^username=//p' "${PGDATA}/pgedge-v5")
  if [ "${REC_DB}" != "${PG_DATABASE}" ] || [ "${REC_USER}" != "${PG_USERNAME}" ]; then
    hold "REFUSING TO START: the credentials secret now names database '${PG_DATABASE}' / user '${PG_USERNAME}', but this cluster was created with database '${REC_DB}' / user '${REC_USER}'." \
         "Renaming the database or the application user is not supported. Nothing on the volume was changed." \
         "FIX: put the original 'database' and 'username' back in the credentials secret, then force a redeployment of this workload. Passwords CAN be changed (README, \"Rotating passwords\")."
  fi
fi

log "starting at ${SELF_FQDN} (cluster: ${#ALL_NODES[@]} nodes in ${TOPO_LOCATIONS})"

# --- GVC location reconciliation (unchanged from 4.x) ----------------------------
GVC_CHECK_TMP=$(mktemp)
GVC_HTTP=$(curl -sS -o "${GVC_CHECK_TMP}" -w '%{http_code}' \
  --max-time 10 --retry 5 --retry-max-time 40 --retry-all-errors \
  -H "Authorization: ${CPLN_TOKEN:-}" \
  "${CPLN_ENDPOINT:-http://api.cpln.io}/org/${CPLN_ORG:-}/gvc/${GVC}" 2>/dev/null) || GVC_HTTP="000"
GVC_LOCS=""
if [ "${GVC_HTTP}" = "200" ]; then
  GVC_LOCS=$(tr -d ' \n' < "${GVC_CHECK_TMP}" \
    | sed -n 's/.*"locationLinks":\[\([^]]*\)\].*/\1/p' \
    | tr ',' '\n' | sed 's#.*/##;s/"//g' | tr '\n' ' ')
fi
rm -f "${GVC_CHECK_TMP}"
if [ "${GVC_HTTP}" != "200" ] || [ -z "${GVC_LOCS}" ]; then
  warn "could not read the location list of GVC '${GVC}' (HTTP ${GVC_HTTP}) -- skipping the location check"
else
  MISSING=""
  for loc in ${TOPO_LOCATIONS}; do
    case " ${GVC_LOCS} " in *" ${loc} "*) : ;; *) MISSING="${MISSING}${loc} " ;; esac
  done
  if [ -z "${MISSING}" ]; then
    log "GVC location check OK"
  elif [ ! -f "${PGDATA}/PG_VERSION" ]; then
    fatal "locations declared in values are not in GVC '${GVC}': ${MISSING}(GVC has: ${GVC_LOCS}). Add them to the GVC, or remove them from 'locations'."
  else
    warn "locations declared in values are not in GVC '${GVC}': ${MISSING}-- this node keeps serving, but peers there will never appear"
  fi
fi

# --- Re-seed request: move the old data aside, start fresh, join ------------------
# Set by this script when the node can no longer catch up (a replication slot it
# depends on is gone), or by an operator (README, "Rebuilding a node"). The old
# data directory is kept next to the new one until the next successful join.
RESEED_FLAG="$(dirname "${PGDATA}")/pgedge-reseed"
OLD_PGDATA="$(dirname "${PGDATA}")/pgdata.before-reseed"
# A join that completed but died before removing the kept copy: the current
# data directory is the good one, the kept copy is stale.
if [ -d "${OLD_PGDATA}" ] && grep -qs '^joined from' "${PGDATA}/pgedge-cluster-formed"; then
  rm -rf "${OLD_PGDATA}"
  log "removed ${OLD_PGDATA} left behind by a completed rebuild"
fi
if [ -f "${RESEED_FLAG}" ]; then
  if [ -d "${OLD_PGDATA}" ]; then
    # An earlier rebuild never finished: the kept directory holds this node's
    # last good data, and the current one is an unfinished copy from a peer.
    if [ -e "${PGDATA}" ]; then
      rm -rf "${PGDATA}"
      log "re-seed requested ($(cat "${RESEED_FLAG}" 2>/dev/null || true)): discarded the unfinished copy; this node's previous data stays in ${OLD_PGDATA}"
    fi
  elif [ -f "${PGDATA}/PG_VERSION" ]; then
    # The kept copy and the new copy share the volume until the join succeeds.
    USED_KB=$(du -sk "${PGDATA}" 2>/dev/null | cut -f1 || echo 0)
    FREE_KB=$(df -Pk "$(dirname "${PGDATA}")" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
    if [ "${FREE_KB:-0}" -lt "${USED_KB:-0}" ] 2>/dev/null; then
      warn "the volume has $((FREE_KB / 1024)) MiB free and the data directory uses $((USED_KB / 1024)) MiB: the rebuild keeps the old copy until it succeeds, so it fits only if the volume grows (volumeset autoscaling) -- raise volumeset.capacity / maxCapacity if the rebuild fails for lack of space"
    fi
    mv "${PGDATA}" "${OLD_PGDATA}"
    log "re-seed requested ($(cat "${RESEED_FLAG}" 2>/dev/null || true)): previous data directory moved to ${OLD_PGDATA}"
  fi
  rm -f "${RESEED_FLAG}"
fi

mkdir -p "${PGDATA}"
if [ ! -f "${PGDATA}/PG_VERSION" ]; then
  log "fresh data directory -- running initdb"
  PWFILE="${RUN_DIR}/initpw"
  ( umask 077; printf '%s\n' "${PG_ADMIN_PASSWORD}" > "${PWFILE}" )
  "${PG_BIN}/initdb" -D "${PGDATA}" --username="${ADMIN_USER}" --pwfile="${PWFILE}" \
    --auth-host=scram-sha-256 --auth-local=trust --encoding=UTF8 --data-checksums >/dev/null
  rm -f "${PWFILE}"
  cat >> "${PGDATA}/postgresql.conf" <<'EOF'
# --- pgedge chart ---
shared_preload_libraries = 'spock'
# spock_output must be allow-listed or no replication slot can be created.
output_plugin_libraries = 'pgoutput, test_decoding, spock_output'
wal_level = logical
max_replication_slots = 40
max_wal_senders = 40
max_worker_processes = 40
listen_addresses = '*'
track_commit_timestamp = on
EOF
  printf 'database=%s\nusername=%s\n' "${PG_DATABASE}" "${PG_USERNAME}" > "${PGDATA}/pgedge-v5"
fi
chmod 700 "${PGDATA}"
rm -f "${PGDATA}/postmaster.pid"

# --- pg_hba.conf: rewritten on every boot --------------------------------------
# The gate file is included last; it is the only rule that admits the
# application role from the network.
GATE_FILE="${PGDATA}/pgedge_gate.conf"
GATE_STATE="${PGDATA}/pgedge-gate-state"
cat > "${PGDATA}/pg_hba.conf" <<EOF
# Managed by the pgedge chart; rewritten on every start.
local   all          all                          trust
host    all          ${ADMIN_USER}  0.0.0.0/0     scram-sha-256
host    replication  ${ADMIN_USER}  0.0.0.0/0     scram-sha-256
host    all          ${ADMIN_USER}  ::/0          scram-sha-256
host    replication  ${ADMIN_USER}  ::/0          scram-sha-256
include_if_exists pgedge_gate.conf
EOF
gate_close() {
  printf '# closed: %s\nhost all all 0.0.0.0/0 reject\nhost all all ::/0 reject\n' "$1" > "${GATE_FILE}"
  printf 'closed' > "${GATE_STATE}"
}
gate_open_file() {
  # "all" databases: HAProxy's pgsql-check logs in to a database named after
  # the user, and needs the authentication request (not a rejection) back.
  # Database access itself is limited by CONNECT privileges.
  printf '# open\nhost all %s 0.0.0.0/0 scram-sha-256\nhost all %s ::/0 scram-sha-256\n' \
    "${PG_USERNAME}" "${PG_USERNAME}" > "${GATE_FILE}"
  printf 'open' > "${GATE_STATE}"
}
# Every start begins closed. A single-node cluster has no peer to catch up with.
gate_close "starting"

# --- Server settings that must hold on every start --------------------------------
# Snowflake ids need a node number unique in the cluster (1-1023): 16 per
# location, in the order of 'locations' (the chart caps a cluster at 16 nodes).
LOC_INDEX=0
for l in ${TOPO_LOCATIONS}; do [ "${l}" = "${LOCATION}" ] && break; LOC_INDEX=$((LOC_INDEX + 1)); done
SNOWFLAKE_NODE=$(( LOC_INDEX * 16 + REPLICA_INDEX + 1 ))
# Workers: each node runs an apply worker per peer, sync workers while a node
# joins, and up to 8 parallel query workers. Origins: one per peer.
SERVER_OPTS=(
  -c max_connections=300
  -c "shared_preload_libraries=spock,snowflake,pg_stat_statements,pgaudit"
  -c "snowflake.node=${SNOWFLAKE_NODE}"
  -c max_worker_processes=64
  -c max_active_replication_origins=40
  -c spock.save_resolutions=on
  -c checkpoint_timeout=15min
  -c logging_collector=off
  -c spock.enable_ddl_replication=on
  -c spock.include_ddl_repset=on
  -c spock.allow_ddl_from_functions=on
  -c "max_slot_wal_keep_size=${PGEDGE_MAX_SLOT_WAL_KEEP_SIZE:--1}"
)

# --- Local setup: roles, database, extensions, chart functions --------------------
# Runs against a temporary server bound to the unix socket only, on every start,
# so password changes in the secrets take effect (README, "Rotating passwords").
# Nothing here is replicated: DDL replication is switched off in the session.
lpsql() { PGOPTIONS="-c search_path=pg_catalog,pgedge" psql -X -q -v ON_ERROR_STOP=1 -U "${ADMIN_USER}" "$@"; }
"${PG_BIN}/pg_ctl" -D "${PGDATA}" -l "${RUN_DIR}/setup.log" -w -t 240 \
  -o "-c listen_addresses='' ${SERVER_OPTS[*]}" start >/dev/null \
  || { cat "${RUN_DIR}/setup.log" >&2; fatal "PostgreSQL failed to start for local setup"; }

# Passwords reach psql through its environment (\getenv), never its argv.
lpsql -d postgres -v app="${PG_USERNAME}" -v db="${PG_DATABASE}" <<'SQL' >/dev/null
\getenv apppw PG_PASSWORD
\getenv adminpw PG_ADMIN_PASSWORD
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
SET spock.enable_ddl_replication = off;
SELECT format('CREATE ROLE %I LOGIN NOSUPERUSER NOCREATEROLE NOREPLICATION', :'app')
  WHERE NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = :'app') \gexec
ALTER ROLE :"app" WITH LOGIN NOSUPERUSER NOCREATEROLE NOREPLICATION NOBYPASSRLS PASSWORD :'apppw';
ALTER ROLE CURRENT_USER WITH PASSWORD :'adminpw';
-- Admin sessions pin search_path themselves (PGOPTIONS here, options= in the
-- node DSNs that Spock and add_node's dblink use). Not a role setting: Spock's
-- apply workers log in as this role and run application code as its owner.
ALTER ROLE CURRENT_USER RESET search_path;
SELECT format('CREATE DATABASE %I', :'db')
  WHERE NOT EXISTS (SELECT 1 FROM pg_database WHERE datname = :'db') \gexec
ALTER DATABASE :"db" OWNER TO CURRENT_USER;
GRANT CONNECT, CREATE, TEMPORARY ON DATABASE :"db" TO :"app";
REVOKE CONNECT ON DATABASE postgres FROM PUBLIC;
REVOKE CONNECT ON DATABASE template1 FROM PUBLIC;
SQL

printf '%s\n' "${APP_PW_SHA}" > "${PGDATA}/pgedge-app-pw"
lpsql -d "${PG_DATABASE}" -v app="${PG_USERNAME}" <<'SQL' >/dev/null
SET spock.enable_ddl_replication = off;
-- The application owns schema public (a new database's public belongs to
-- pg_database_owner, i.e. the admin). Schema public and everything in it belong
-- to the application, which may have dropped or replaced them: this runs on
-- every start, so it acts only on the state it expects and never fails on theirs.
SELECT format('ALTER SCHEMA public OWNER TO %I', :'app')
  FROM pg_namespace n JOIN pg_roles r ON r.oid = n.nspowner
 WHERE n.nspname = 'public' AND (r.rolsuper OR r.rolname = 'pg_database_owner') \gexec
CREATE EXTENSION IF NOT EXISTS spock;
-- 4.x's auto-add event trigger: AutoDDL replaces it (the two must not be combined).
DROP EVENT TRIGGER IF EXISTS spock_auto_replicate;
SELECT 'DROP FUNCTION public.spock_auto_add_table()'
  FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
 WHERE p.oid = to_regprocedure('public.spock_auto_add_table()') AND r.rolsuper
   AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.refobjid = p.oid AND d.deptype = 'n') \gexec
CREATE SCHEMA IF NOT EXISTS pgedge AUTHORIZATION CURRENT_USER;
REVOKE ALL ON SCHEMA pgedge FROM PUBLIC;
GRANT USAGE ON SCHEMA pgedge TO :"app";
-- dblink (used by add_node) lives in the admin-only schema, out of the
-- application's reach.
CREATE EXTENSION IF NOT EXISTS dblink SCHEMA pgedge;
SELECT 'ALTER EXTENSION dblink SET SCHEMA pgedge'
  FROM pg_extension WHERE extname = 'dblink' AND extnamespace <> 'pgedge'::regnamespace \gexec
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA pgedge FROM PUBLIC;
-- Read by PgBouncer's readiness check as the application role.
CREATE OR REPLACE FUNCTION pgedge.cluster_formed() RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog
  AS $$ SELECT pg_catalog.pg_read_file('pgedge-cluster-formed', 0, 1, true) IS NOT NULL $$;
REVOKE ALL ON FUNCTION pgedge.cluster_formed() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pgedge.cluster_formed() TO :"app";

-- The application may not put a function of its own (not built in, not from
-- an extension) in CHECK constraints (also a domain's), index expressions and
-- predicates, partition keys, generated columns or ENABLE ALWAYS/REPLICA
-- triggers (README, "Functions in constraints, indexes and generated columns").
CREATE OR REPLACE FUNCTION pgedge.untrusted_code_uses(rels oid[] DEFAULT NULL)
  RETURNS TABLE (obj text, fn text)
  LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  -- Untrusted: a function defined in this database (not built in, not from an
  -- extension); a built-in the application could not call itself (its rights
  -- are checked only when it runs); a built-in that runs SQL text or reads a
  -- relation (which may be a view of the application's own functions).
  WITH userfn AS (
    SELECT p.oid FROM pg_proc p
     WHERE (p.pronamespace NOT IN ('pg_catalog'::regnamespace, 'information_schema'::regnamespace)
            AND NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.classid = 'pg_proc'::regclass
                              AND e.objid = p.oid AND e.deptype = 'e'))
        OR NOT has_function_privilege('public', p.oid, 'EXECUTE')
        OR (p.pronamespace = 'pg_catalog'::regnamespace
            AND (p.proname ~ '^(query|cursor|table|schema|database)_to_xml'
                 OR p.proname IN ('ts_stat', 'ts_rewrite')))),
  -- Expression trees, with the table (or domain) they belong to. Functions
  -- are read from the stored trees themselves: pg_depend leaves out built-in
  -- functions, which are pinned.
  expr(label, rel, tree) AS (
    SELECT format('constraint %s on %s', quote_ident(c.conname),
                  coalesce(nullif(c.conrelid, 0)::regclass::text, 'domain ' || c.contypid::regtype::text)),
           coalesce(nullif(c.conrelid, 0), c.contypid), c.conbin::text
      FROM pg_constraint c WHERE c.contype = 'c'
    UNION ALL
    SELECT format('index %s', i.indexrelid::regclass), i.indrelid,
           coalesce(i.indexprs::text, '') || coalesce(i.indpred::text, '')
      FROM pg_index i WHERE i.indexprs IS NOT NULL OR i.indpred IS NOT NULL
    UNION ALL
    SELECT format('partition key of %s', pt.partrelid::regclass), pt.partrelid, pt.partexprs::text
      FROM pg_partitioned_table pt WHERE pt.partexprs IS NOT NULL
    UNION ALL
    SELECT format('generated column %s.%s', d.adrelid::regclass, quote_ident(a.attname)), d.adrelid, d.adbin::text
      FROM pg_attrdef d JOIN pg_attribute a ON a.attrelid = d.adrelid AND a.attnum = d.adnum
     WHERE a.attgenerated <> ''),
  refs AS (
    SELECT x.label, x.rel, m[1]::oid AS fn
      FROM expr x, regexp_matches(x.tree, ':(?:funcid|opfuncid|hashfuncid|negfuncid) ([0-9]+)', 'g') AS m
    UNION
    SELECT x.label, x.rel, o.oprcode::oid
      FROM expr x, regexp_matches(x.tree, ':opno ([0-9]+)', 'g') AS m
      JOIN pg_operator o ON o.oid = m[1]::oid)
  SELECT r.label, r.fn::regprocedure::text FROM refs r
   WHERE r.fn IN (SELECT oid FROM userfn) AND (rels IS NULL OR r.rel = ANY (rels))
  UNION ALL
  SELECT format('trigger %s on %s (ENABLE %s)', quote_ident(t.tgname), t.tgrelid::regclass,
                CASE t.tgenabled WHEN 'A' THEN 'ALWAYS' ELSE 'REPLICA' END), t.tgfoid::regprocedure::text
    FROM pg_trigger t
   WHERE NOT t.tgisinternal AND t.tgenabled IN ('A','R')
     AND (rels IS NULL OR t.tgrelid = ANY (rels))
$$;
-- Runs as whoever does the DDL (event triggers do), so the application must be
-- able to call it: it only reads catalogs, under a fixed search_path.
GRANT EXECUTE ON FUNCTION pgedge.untrusted_code_uses(oid[]) TO PUBLIC;

CREATE OR REPLACE FUNCTION pgedge.refuse_untrusted_code() RETURNS event_trigger
  LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE rels oid[]; bad record;
BEGIN
  IF current_setting('is_superuser') = 'on' THEN RETURN; END IF;
  -- ALTER EXTENSION ... ADD would make any function count as an extension's.
  IF EXISTS (SELECT 1 FROM pg_event_trigger_ddl_commands() WHERE command_tag = 'ALTER EXTENSION') THEN
    RAISE EXCEPTION 'pgedge: ALTER EXTENSION is reserved for the database administrator'
      USING HINT = 'Create extensions with CREATE EXTENSION; to update one, ask the administrator (README, "Connecting").';
  END IF;
  SELECT array_agg(DISTINCT r) INTO rels FROM (
    SELECT CASE
             WHEN c.classid = 'pg_class'::regclass THEN
               coalesce((SELECT indrelid FROM pg_index WHERE indexrelid = c.objid), c.objid)
             WHEN c.classid = 'pg_constraint'::regclass THEN
               (SELECT coalesce(nullif(conrelid, 0), contypid) FROM pg_constraint WHERE oid = c.objid)
             WHEN c.classid = 'pg_trigger'::regclass THEN (SELECT tgrelid FROM pg_trigger WHERE oid = c.objid)
             WHEN c.classid = 'pg_attrdef'::regclass THEN (SELECT adrelid FROM pg_attrdef WHERE oid = c.objid)
             WHEN c.classid = 'pg_type'::regclass THEN c.objid
           END AS r
      FROM pg_event_trigger_ddl_commands() c) x WHERE r IS NOT NULL;
  IF rels IS NULL THEN RETURN; END IF;
  SELECT * INTO bad FROM pgedge.untrusted_code_uses(rels) LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'pgedge: % calls %, which is not allowed there', bad.obj, bad.fn
      USING DETAIL = 'CHECK constraints, domains, index expressions, partition keys, generated columns and ENABLE ALWAYS/REPLICA triggers may use only built-in functions and functions from extensions, and not those that run SQL text or that the application role cannot call.',
            HINT = 'Enforce the rule in an ordinary BEFORE INSERT OR UPDATE trigger, or use plain built-in functions only.';
  END IF;
END $$;
GRANT EXECUTE ON FUNCTION pgedge.refuse_untrusted_code() TO PUBLIC;
DROP EVENT TRIGGER IF EXISTS pgedge_refuse_untrusted_code;
CREATE EVENT TRIGGER pgedge_refuse_untrusted_code ON ddl_command_end
  EXECUTE FUNCTION pgedge.refuse_untrusted_code();
CREATE OR REPLACE FUNCTION pgedge.refuse_concurrent_index() RETURNS event_trigger
  LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
  IF current_setting('is_superuser') = 'on' THEN RETURN; END IF;
  -- Spock does not replicate the CONCURRENTLY forms: the index would exist on
  -- one node only (a UNIQUE one would be enforced there only).
  IF current_query() ~* '\mconcurrently\M' THEN
    RAISE EXCEPTION 'pgedge: % CONCURRENTLY does not replicate to the other nodes', tg_tag
      USING HINT = 'Run it without CONCURRENTLY (it then replicates), or ask the administrator to run it on every node (README, "Schema Changes").';
  END IF;
END $$;
GRANT EXECUTE ON FUNCTION pgedge.refuse_concurrent_index() TO PUBLIC;
-- Schema changes made with Spock's DDL settings switched off in a session would
-- exist on one node only: the schemas diverge, and a constraint on one node can
-- stop it applying its peers' rows. The restore job applies the schema to each
-- node itself with replication off; it opens a window here (admin only) first.
-- The window is the epoch second it ends at, held in a sequence: Spock's
-- add_node refuses a database that holds any table, so a joining node can have
-- none here.
CREATE SEQUENCE IF NOT EXISTS pgedge.unreplicated_ddl_until;
REVOKE ALL ON SEQUENCE pgedge.unreplicated_ddl_until FROM PUBLIC;
CREATE OR REPLACE FUNCTION pgedge.unreplicated_ddl_allowed() RETURNS boolean
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT last_value > extract(epoch FROM now()) FROM pgedge.unreplicated_ddl_until
$$;
REVOKE ALL ON FUNCTION pgedge.unreplicated_ddl_allowed() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pgedge.unreplicated_ddl_allowed() TO PUBLIC;
CREATE OR REPLACE FUNCTION pgedge.refuse_unreplicated_ddl() RETURNS event_trigger
  LANGUAGE plpgsql SET search_path = pg_catalog AS $$
DECLARE s text;
BEGIN
  IF current_setting('is_superuser') = 'on' THEN RETURN; END IF;
  FOREACH s IN ARRAY ARRAY['spock.enable_ddl_replication', 'spock.include_ddl_repset', 'spock.allow_ddl_from_functions'] LOOP
    IF coalesce(current_setting(s, true), 'on') NOT IN ('on', 'true', '1', 'yes')
       AND NOT pgedge.unreplicated_ddl_allowed() THEN
      RAISE EXCEPTION 'pgedge: % with % off would change this node only', tg_tag, s
        USING HINT = format('Leave %s on (RESET %s); schema changes replicate to every node (README, "Schema Changes").', s, s);
    END IF;
  END LOOP;
END $$;
GRANT EXECUTE ON FUNCTION pgedge.refuse_unreplicated_ddl() TO PUBLIC;
DROP EVENT TRIGGER IF EXISTS pgedge_refuse_unreplicated_ddl;
CREATE EVENT TRIGGER pgedge_refuse_unreplicated_ddl ON ddl_command_start
  EXECUTE FUNCTION pgedge.refuse_unreplicated_ddl();
DROP EVENT TRIGGER IF EXISTS pgedge_refuse_concurrent_index;
CREATE EVENT TRIGGER pgedge_refuse_concurrent_index ON ddl_command_start
  WHEN TAG IN ('CREATE INDEX', 'DROP INDEX')
  EXECUTE FUNCTION pgedge.refuse_concurrent_index();
SQL
"${PG_BIN}/pg_ctl" -D "${PGDATA}" -w -m fast stop >/dev/null
log "local setup done (roles, database '${PG_DATABASE}', extensions)"

FORMED_FLAG="${PGDATA}/pgedge-cluster-formed"
JOINING_FLAG="${PGDATA}/pgedge-joining"
MESH_MARKER="${PGDATA}/pgedge-mesh-ready"
PEER_COUNT=$(( ${#ALL_NODES[@]} - 1 ))

# --- Daemon ---------------------------------------------------------------------
# Runs beside the server for the container's lifetime: forms or joins the
# cluster, opens the gate, then watches for conditions that need the gate shut.
(
  set +e
  export PGCONNECT_TIMEOUT=5
  # Every admin session resolves names only in pg_catalog and the admin-only
  # schema pgedge, never in a schema the application can create objects in.
  export PGOPTIONS="-c search_path=pg_catalog,pgedge"
  until pg_isready -q -U "${ADMIN_USER}" -d postgres; do sleep 1; done

  # q HOST SQL: HOST "" = local socket. Prints rows; returns psql's status, so a
  # peer that cannot be asked is never mistaken for one that answered "nothing".
  q() {
    local h="$1"; shift
    if [ -z "${h}" ]; then
      psql -X -qtA -v ON_ERROR_STOP=1 -U "${ADMIN_USER}" -d "${PG_DATABASE}" -c "$*" 2>>"${RUN_DIR}/daemon.err"
    else
      psql -X -qtA -v ON_ERROR_STOP=1 -h "${h}" -p 5432 -U "${ADMIN_USER}" -d "${PG_DATABASE}" -c "$*" 2>>"${RUN_DIR}/daemon.err"
    fi
  }
  up() { pg_isready -q -t 5 -h "$1" -p 5432 -U "${ADMIN_USER}" -d postgres 2>/dev/null && q "$1" "SELECT 1" >/dev/null; }
  # Sequences are not replicated: each node's own sequences only count what it
  # inserted itself. A node that serves applications keeps every sequence that
  # feeds an indexed integer column at or above the highest value it holds, so
  # after a failover (or failback) it does not hand out ids the rows replicated
  # from its peers already use. Bounded: an index lookup per sequence, a short
  # lock timeout, and a table that cannot be read right now is skipped.
  align_sequences() {
    q "" "SET lock_timeout = '1s'; SET statement_timeout = '20s';
      DO \$\$ DECLARE r record; m bigint; BEGIN
        FOR r IN
          SELECT d.objid::regclass AS seq, c.oid::regclass AS tbl, a.attname AS col
            FROM pg_catalog.pg_depend d
            JOIN pg_catalog.pg_class s ON s.oid = d.objid AND s.relkind = 'S'
            JOIN pg_catalog.pg_class c ON c.oid = d.refobjid AND c.relkind IN ('r','p')
            JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
            JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum = d.refobjsubid
           WHERE d.classid = 'pg_catalog.pg_class'::regclass AND d.refclassid = 'pg_catalog.pg_class'::regclass
             AND d.deptype IN ('a','i')
             AND n.nspname NOT IN ('pg_catalog','information_schema','spock','pgedge')
             AND a.atttypid IN ('pg_catalog.int2'::regtype, 'pg_catalog.int4'::regtype, 'pg_catalog.int8'::regtype)
             AND EXISTS (SELECT 1 FROM pg_catalog.pg_index i WHERE i.indrelid = c.oid AND i.indkey[0] = a.attnum)
        LOOP
          BEGIN
            EXECUTE pg_catalog.format('SELECT pg_catalog.max(%I)::bigint FROM %s', r.col, r.tbl) INTO m;
            IF m > coalesce(pg_catalog.pg_sequence_last_value(r.seq), 0) THEN
              PERFORM pg_catalog.setval(r.seq, m);
            END IF;
          EXCEPTION WHEN OTHERS THEN NULL;
          END;
        END LOOP; END \$\$" >/dev/null 2>&1 || true
  }
  # options=: the same pin for every session opened from a node DSN (add_node's
  # dblink calls, Spock's copy and replication connections).
  dsn() { echo "host=$1 port=5432 dbname=${PG_DATABASE} user=${ADMIN_USER} options=-csearch_path=pg_catalog,pgedge"; }
  reload() { [ "$(q "" "SELECT pg_reload_conf()")" = t ]; }
  set_gate() {  # open|closed reason
    local cur; cur=$(cat "${GATE_STATE}" 2>/dev/null)
    if [ "$1" = open ]; then
      [ "${cur}" = open ] && return 0
      gate_open_file
      # The state file is what peers and the backup read: if the reload failed,
      # say "closed" so the next pass tries again.
      if reload; then log "app access OPEN -- $2"; else printf 'closed' > "${GATE_STATE}"; warn "could not reload pg_hba.conf; retrying"; fi
    else
      [ "${cur}" = closed ] && return 0
      gate_close "$2"
      reload || { printf 'open' > "${GATE_STATE}"; warn "could not reload pg_hba.conf; retrying"; return 0; }
      warn "app access CLOSED -- $2"
    fi
  }
  # In-sync epoch: the time this node was last in sync, written to its own
  # volume first and then recorded on every peer, once a minute. A peer holding
  # a time well past the one on the node's volume means the volume went back
  # in time (restored from a snapshot): the node's data is missing changes its
  # peers will never send again.
  EPOCH_FILE="${PGDATA}/pgedge-epoch"
  EPOCH_SLACK=300
  my_epoch() { local e; e=$(cat "${EPOCH_FILE}" 2>/dev/null); [[ "${e}" =~ ^[0-9]+$ ]] && echo "${e}" || echo 0; }
  peer_epoch_of_me() { q "$1" "SELECT coalesce(rtrim(pg_catalog.pg_read_file('pgedge-epoch-${NODE_NAME}', 0, 20, true), E'\\n'), '0')"; }
  raise_epoch() {
    local e h ni; e=$(date +%s)
    { printf '%s\n' "${e}" > "${EPOCH_FILE}.tmp" && mv "${EPOCH_FILE}.tmp" "${EPOCH_FILE}" && sync "${EPOCH_FILE}"; } 2>/dev/null || return 0
    for ni in "${ALL_NODES[@]}"; do
      h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
      q "${h}" "COPY (SELECT ${e}) TO '$(q "${h}" "SELECT current_setting('data_directory')")/pgedge-epoch-${NODE_NAME}'" >/dev/null 2>&1 || true
    done
  }
  # A peer is a member of a formed cluster if it says so, or if it already
  # holds user tables (a 4.x-era cluster or a flag lost with a volume).
  peer_formed() {
    local r
    r=$(q "$1" "SELECT (pg_catalog.pg_read_file('pgedge-cluster-formed', 0, 1, true) IS NOT NULL)
                     OR EXISTS (SELECT 1 FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
                                 WHERE c.relkind IN ('r','p') AND n.nspname NOT IN
                                 ('pg_catalog','information_schema','spock','pgedge') AND n.nspname NOT LIKE 'pg_t%')") || return 2
    [ "${r}" = t ]
  }
  request_reseed() {
    echo "$1" > "${RESEED_FLAG}"
    warn "this node will be rebuilt from a peer: $1"
    warn "stopping PostgreSQL; the container restarts and joins the cluster again"
    pg_ctl -D "${PGDATA}" -m fast stop >/dev/null 2>&1
    exit 0
  }

  LOCAL_NODE=$(q "" "SELECT node_name FROM spock.local_node l JOIN spock.node n ON n.node_id = l.node_id")

  # Spock and add_node reach this node through its own replica address, which
  # the platform serves only once the readiness probe has passed.
  # Routing to a just-restarted replica settles a few seconds after that, so
  # wait for three answers in a row.
  OK=0
  while [ "${OK}" -lt 3 ]; do
    if [ "$(q "${SELF_FQDN}" "SELECT 1")" = 1 ]; then OK=$((OK + 1)); else OK=0; fi
    sleep 3
  done

  # A join cut short (restart, eviction, OOM) leaves a half-made node whose
  # subscriptions never start: copy again from a clean data directory.
  if [ -f "${JOINING_FLAG}" ] && [ ! -f "${FORMED_FLAG}" ]; then
    request_reseed "an earlier join ($(cat "${JOINING_FLAG}" 2>/dev/null)) did not finish"
  fi

  # ---------- 1. form or join ----------
  if [ -z "${LOCAL_NODE}" ]; then
    MODE=""
    while [ -z "${MODE}" ]; do
      SEEN_FORMED=""; UNREACH=""
      for ni in "${ALL_NODES[@]}"; do
        h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
        if up "${h}"; then
          peer_formed "${h}"; rc=$?
          [ "${rc}" -eq 0 ] && SEEN_FORMED="${h}"
          [ "${rc}" -eq 2 ] && UNREACH="${UNREACH} ${ni##*|}"
        else
          UNREACH="${UNREACH} ${ni##*|}"
        fi
        [ -n "${SEEN_FORMED}" ] && break
      done
      if [ -n "${SEEN_FORMED}" ]; then MODE=join
      elif [ -d "${OLD_PGDATA}" ]; then
        # This node is being rebuilt: it only ever copies from a formed
        # cluster, never starts a new (empty) one. Its previous data is kept.
        log "rebuild: waiting for a member of the formed cluster to copy from (previous data kept in ${OLD_PGDATA}; README, \"Rebuilding a node\")"
        sleep 30
      elif [ "${PEER_COUNT}" -eq 0 ] || [ -z "${UNREACH}" ] || [ "${REPLICA_INDEX}" = 0 ]; then
        # Nobody holds a formed cluster. Each location's node-0 starts first
        # (stateful order) and may not see the other locations yet; the others
        # are only started once their node-0 is up, so they always see it.
        MODE=initial
      else
        log "waiting for peers before deciding initial vs join (unreachable:${UNREACH})"
        sleep 10
      fi
    done
    log "fresh node: mode=${MODE}"

    if [ "${MODE}" = initial ]; then
      q "" "SET spock.enable_ddl_replication = off; SELECT spock.node_create(node_name := '${NODE_NAME}', dsn := '$(dsn "${SELF_FQDN}")')" >/dev/null \
        || { warn "node_create failed: $(tail -n 3 "${RUN_DIR}/daemon.err"); restarting"; pg_ctl -D "${PGDATA}" -m fast stop >/dev/null 2>&1; exit 0; }
      LOCAL_NODE="${NODE_NAME}"
    else
      # -- join: Z0DAN add_node from a formed peer, preferring this location --
      SRC=""; SRC_NAME=""
      for pass in local any; do
        for ni in "${ALL_NODES[@]}"; do
          h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
          [ "${pass}" = local ] && [[ "${h}" != *".${LOCATION}.${GVC}.cpln.local" ]] && continue
          up "${h}" || continue
          [ "$(q "${h}" "SELECT pg_catalog.pg_read_file('pgedge-gate-state', 0, 4, true)")" = open ] || continue
          SRC="${h}"; SRC_NAME="${ni##*|}"; break 2
        done
      done
      while [ -z "${SRC}" ]; do
        log "join: waiting for a peer that is in sync to copy from"
        sleep 15
        for ni in "${ALL_NODES[@]}"; do
          h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
          up "${h}" || continue
          [ "$(q "${h}" "SELECT pg_catalog.pg_read_file('pgedge-gate-state', 0, 4, true)")" = open ] || continue
          SRC="${h}"; SRC_NAME="${ni##*|}"; break
        done
      done
      SRC_NODE=$(q "${SRC}" "SELECT n.node_name FROM spock.local_node l JOIN spock.node n ON n.node_id = l.node_id")
      [ -n "${SRC_NODE}" ] || SRC_NODE="${SRC_NAME}"
      log "join: source ${SRC_NODE} (${SRC})"

      # One join at a time, cluster-wide. Two joins at once race: one node's
      # clean-up below removes what the other's add_node is waiting on. The
      # lock is a session on the first in-sync member in topology order, so
      # every joiner picks the same one; it covers the checks, the clean-up
      # and add_node, and is released when this session ends.
      # Every node add_node talks to must be up for the whole procedure: wait
      # for that BEFORE taking the lock, so a down location does not hold up
      # every other join behind this one.
      members_up() {
        local rows
        DOWN=""
        rows=$(q "${SRC}" "SELECT n.node_name || '|' || regexp_replace(i.if_dsn, '.*host=([^ ]+).*', '\1') FROM spock.node n JOIN spock.node_interface i ON i.if_nodeid = n.node_id WHERE n.node_name <> '${NODE_NAME}'") \
          || { DOWN=" ${SRC_NODE} (the source)"; return 1; }
        for row in ${rows}; do
          up "${row##*|}" || DOWN="${DOWN} ${row%%|*}"
        done
        [ -z "${DOWN}" ]
      }
      # Never copy a database that holds application functions in those places.
      LAST_LOG=0
      while :; do
        BAD=$(q "${SRC}" "SELECT string_agg(obj || ' calls ' || fn, '; ') FROM pgedge.untrusted_code_uses()")
        [ $? -eq 0 ] && [ -z "${BAD}" ] && break
        now=$(date +%s)
        if [ $((now - LAST_LOG)) -ge 60 ]; then LAST_LOG=${now}; warn "join: refusing to copy the cluster while it holds application functions in constraints, indexes or generated columns: ${BAD:-cannot check ${SRC_NODE}} (README, \"Functions in constraints, indexes and generated columns\")"; fi
        sleep 30
      done
      LAST_LOG=0
      until members_up; do
        now=$(date +%s)
        if [ $((now - LAST_LOG)) -ge 60 ]; then LAST_LOG=${now}; log "join: waiting for every cluster member to be reachable (down:${DOWN}); a location that is gone for good is forgotten once it is removed from 'locations'"; fi
        sleep 15
      done

      # One join at a time, cluster-wide. Two joins at once race: one node's
      # clean-up below removes what the other's add_node is waiting on. The
      # lock is a session on the first reachable member in topology order
      # (not chosen by gate state, which changes while a join runs), and it
      # covers the checks, the clean-up and add_node. It is released when the
      # session ends; a holder that died behind the mesh is cut off below.
      LOCK_HOST=""
      for ni in "${ALL_NODES[@]}"; do
        h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
        up "${h}" || continue
        # a formed member: a node in the middle of its own join is not one yet
        peer_formed "${h}" || continue
        LOCK_HOST="${h}"; break
      done
      LOCK_HOST="${LOCK_HOST:-${SRC}}"
      log "join: waiting for the cluster-wide join lock on ${LOCK_HOST}"
      rm -f "${RUN_DIR}/joinlock.in"; mkfifo "${RUN_DIR}/joinlock.in"
      PGAPPNAME="pgedge-join:${NODE_NAME}" psql -X -qtA -h "${LOCK_HOST}" -p 5432 -U "${ADMIN_USER}" -d postgres \
        < "${RUN_DIR}/joinlock.in" > "${RUN_DIR}/joinlock.out" 2>&1 &
      LOCK_PID=$!
      exec 7> "${RUN_DIR}/joinlock.in"
      printf '%s\n' "SELECT pg_advisory_lock(728374);" "SELECT 'LOCKED';" >&7
      LOCKED=0; WAITED=0
      while kill -0 "${LOCK_PID}" 2>/dev/null; do
        grep -qx LOCKED "${RUN_DIR}/joinlock.out" && { LOCKED=1; break; }
        sleep 2; WAITED=$((WAITED + 2))
        # Every 5 minutes: a lock session opened before its node's PostgreSQL
        # last started (the node restarted mid-join), or whose node is
        # unreachable, is a dead session kept alive by the mesh.
        if [ $((WAITED % 300)) -eq 0 ]; then
          holder=$(q "${LOCK_HOST}" "SELECT a.pid || '|' || extract(epoch FROM a.backend_start)::bigint || '|' || substr(a.application_name, 13) FROM pg_locks l JOIN pg_stat_activity a ON a.pid = l.pid WHERE l.locktype = 'advisory' AND l.objid = 728374 AND l.granted AND a.application_name LIKE 'pgedge-join:%' LIMIT 1")
          hn="${holder##*|}"; hs="${holder#*|}"; hs="${hs%%|*}"; hh=""
          for ni in "${ALL_NODES[@]}"; do [ "${ni##*|}" = "${hn}" ] && hh="${ni%%|*}"; done
          [ "${hn}" = "${NODE_NAME}" ] && hh="${SELF_FQDN}"
          if [ -n "${hh}" ] && ! up "${hh}"; then HOLDER_DOWN=$(( ${HOLDER_DOWN:-0} + 1 )); else HOLDER_DOWN=0; fi
          if [ -n "${holder}" ] && [ -n "${hh}" ] && { [ "${HOLDER_DOWN}" -ge 3 ] \
               || [ "$(q "${hh}" "SELECT extract(epoch FROM pg_postmaster_start_time())::bigint")" -gt "${hs}" ] 2>/dev/null; }; then
            warn "join: the lock holder ${hn} is gone or finished; releasing its stale lock"
            q "${LOCK_HOST}" "SELECT pg_terminate_backend(${holder%%|*})" >/dev/null
          fi
        fi
      done
      if [ "${LOCKED}" != 1 ]; then
        warn "join: could not take the join lock on ${LOCK_HOST}"
        sleep 30
        request_reseed "join lock on ${LOCK_HOST} unavailable"
      fi

      # Forget a node name on every other member: its subscriptions, the
      # slots that fed it, and its node record.
      forget_node() {
        local gone="$1" h
        for h in $(q "${SRC}" "SELECT regexp_replace(i.if_dsn, '.*host=([^ ]+).*', '\1') FROM spock.node n JOIN spock.node_interface i ON i.if_nodeid = n.node_id WHERE n.node_name NOT IN ('${gone}', '${NODE_NAME}')"); do
          q "${h}" "SET spock.enable_ddl_replication = off;
            SELECT spock.sub_drop(s.sub_name, true) FROM spock.subscription s
              JOIN spock.node o ON o.node_id = s.sub_origin WHERE o.node_name = '${gone}';
            SELECT pg_drop_replication_slot(r.slot_name) FROM pg_replication_slots r
              JOIN spock.node me ON me.node_id = (SELECT node_id FROM spock.local_node)
              WHERE NOT r.active AND r.slot_name = spock.spock_gen_slot_name(current_database()::name, me.node_name::name, ('sub_' || me.node_name || '_${gone}')::name);
            SELECT spock.node_drop('${gone}', true) WHERE EXISTS (SELECT 1 FROM spock.node WHERE node_name = '${gone}');" \
            >/dev/null 2>&1 || true
        done
      }

      # Every node add_node talks to must be up for the whole procedure. A
      # member that answers but is no longer a Spock node is being rebuilt:
      # its old identity is removed so add_node does not wait on it (it
      # creates a new one when it joins).
      for row in $(q "${SRC}" "SELECT n.node_name || '|' || regexp_replace(i.if_dsn, '.*host=([^ ]+).*', '\1') FROM spock.node n JOIN spock.node_interface i ON i.if_nodeid = n.node_id WHERE n.node_name <> '${NODE_NAME}'"); do
        mn="${row%%|*}"; h="${row##*|}"
        if up "${h}" && [ "$(q "${h}" "SELECT count(*) FROM spock.local_node")" = 0 ]; then
          log "join: ${mn} is being rebuilt; removing its old identity first"
          forget_node "${mn}"
        fi
      done
      if ! members_up; then
        exec 7>&-
        warn "join: a cluster member went away while waiting for the lock (down:${DOWN}); starting over"
        sleep 15
        request_reseed "cluster member unreachable before add_node"
      fi

      # Forget a previous incarnation of this node.
      forget_node "${NODE_NAME}"

      # add_node copies the source's schema with pg_dump, which carries the
      # (schema-less) guard event triggers, and its restore stops at the first
      # one that already exists: drop the local ones so the copy can create
      # them. App access is closed on this node until the join completes.
      q "" "DROP EVENT TRIGGER IF EXISTS pgedge_refuse_untrusted_code;
            DROP EVENT TRIGGER IF EXISTS pgedge_refuse_unreplicated_ddl;
            DROP EVENT TRIGGER IF EXISTS pgedge_refuse_concurrent_index" >/dev/null
      log "join: copying the cluster from ${SRC_NODE} with Spock add_node (Z0DAN) -- this takes as long as the copy"
      printf 'from %s, started %s' "${SRC_NODE}" "$(date -u +%FT%TZ)" > "${JOINING_FLAG}"; sync
      JOIN_LOG="${RUN_DIR}/join.log"
      # add_node first connects back to this node through its replica address;
      # right after a restart that route can drop connections for a few
      # seconds. A failure before Phase 2 has created nothing, so retry it.
      for attempt in 1 2 3 4 5 6; do
        psql -X -v ON_ERROR_STOP=1 -U "${ADMIN_USER}" -d "${PG_DATABASE}" > "${JOIN_LOG}" 2>&1 <<SQL
SET spock.enable_ddl_replication = off;
SET client_min_messages = notice;
-- add_node's waits fail after this many seconds without visible progress; a
-- large index build or the source's schema dump shows none for minutes.
SET spock.sync_timeout = 1800;
\i /pgedge/zodan.sql
CALL spock.add_node('${SRC_NODE}', '$(dsn "${SRC}")', '${NODE_NAME}', '$(dsn "${SELF_FQDN}")', true, '${LOCATION}', 'cpln', '{}'::jsonb);
SQL
        rc=$?
        [ "${rc}" -eq 0 ] && break
        grep -q 'Phase 2' "${JOIN_LOG}" && break
        grep -q 'could not establish connection' "${JOIN_LOG}" || break
        log "join: a node was not reachable yet (attempt ${attempt}); retrying in 15 s"
        sleep 15
      done
      exec 7>&-   # releases the join lock
      grep -E '✓|✗|ERROR|Phase|FAILED' "${JOIN_LOG}" | sed "s/^/${P} join: /" | tail -n 60
      if [ "${rc}" -ne 0 ]; then
        warn "join failed (psql exit ${rc}); last lines:"; tail -n 15 "${JOIN_LOG}" | sed "s/^/${P}   /" >&2
        sleep 30
        request_reseed "join from ${SRC_NODE} failed"
      fi
      LOCAL_NODE="${NODE_NAME}"
      for et in "pgedge_refuse_untrusted_code ON ddl_command_end EXECUTE FUNCTION pgedge.refuse_untrusted_code()" \
                "pgedge_refuse_unreplicated_ddl ON ddl_command_start EXECUTE FUNCTION pgedge.refuse_unreplicated_ddl()" \
                "pgedge_refuse_concurrent_index ON ddl_command_start WHEN TAG IN ('CREATE INDEX', 'DROP INDEX') EXECUTE FUNCTION pgedge.refuse_concurrent_index()"; do
        q "" "SELECT 1 FROM pg_event_trigger WHERE evtname = '${et%% *}'" | grep -q 1 \
          || q "" "CREATE EVENT TRIGGER ${et}" >/dev/null \
          || warn "join: could not recreate the ${et%% *} event trigger"
      done
      # add_node does not copy sequence positions: start each where the source's
      # is, so a serial column does not hand out ids that already exist.
      SEQ_SQL=$(q "${SRC}" "SELECT string_agg(format('SELECT pg_catalog.setval(%L, %s) WHERE %s > coalesce(pg_catalog.pg_sequence_last_value(%L), 0);',
                  format('%I.%I', n.nspname, c.relname), v, v, format('%I.%I', n.nspname, c.relname)), ' ')
                FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace,
                     LATERAL (SELECT pg_catalog.pg_sequence_last_value(c.oid) AS v) s
                WHERE c.relkind = 'S' AND s.v IS NOT NULL AND n.nspname NOT IN ('spock', 'pgedge')")
      if [ -n "${SEQ_SQL}" ]; then
        q "" "SET spock.enable_ddl_replication = off; ${SEQ_SQL}" >/dev/null \
          && log "join: sequences set to the source's positions" || warn "join: could not set sequence positions"
      fi
      # add_node copies tables, not the contents of materialized views. REFRESH
      # runs each view's query as the view's owner. The names never leave SQL:
      # a view name is application-chosen text.
      q "" "SET spock.enable_ddl_replication = off;
        DO \$\$ DECLARE v regclass; BEGIN
          FOR v IN SELECT c.oid::regclass FROM pg_catalog.pg_class c
                   WHERE c.relkind = 'm' AND NOT c.relispopulated LOOP
            BEGIN
              EXECUTE pg_catalog.format('REFRESH MATERIALIZED VIEW %s', v);
            EXCEPTION WHEN OTHERS THEN
              RAISE WARNING 'join: could not refresh materialized view %: %', v, SQLERRM;
            END;
          END LOOP; END \$\$" >/dev/null \
        && log "join: refreshed unpopulated materialized views" || warn "join: could not refresh materialized views"
      printf '%s' "${MESH_ID}" > "${MESH_MARKER}"
      raise_epoch
      printf 'joined from %s' "${SRC_NODE}" > "${FORMED_FLAG}"; sync
      rm -f "${JOINING_FLAG}"
      rm -rf "${OLD_PGDATA}"
      log "join: complete"
    fi
  fi

  # ---------- 2. initial formation: full subscription mesh ----------
  if [ ! -f "${FORMED_FLAG}" ]; then
    while :; do
      # A node or location removed before the cluster first formed is not waited for.
      load_topology && { PEER_COUNT=$(( ${#ALL_NODES[@]} - 1 )); MESH_ID=$(tr '\n' ' ' < "${TOPOLOGY_FILE}"); }
      PENDING=0
      for ni in "${ALL_NODES[@]}"; do
        h="${ni%%|*}"; pn="${ni##*|}"; [ "${h}" = "${SELF_FQDN}" ] && continue
        sub="sub_${pn}_${NODE_NAME}"
        [ "$(q "" "SELECT count(*) FROM spock.subscription WHERE sub_name = '${sub}'")" = 1 ] && continue
        PENDING=$((PENDING + 1))
        up "${h}" || continue
        # A peer that already belongs to a formed cluster must not receive an
        # empty node: this node lost its data while every peer was away.
        if peer_formed "${h}"; then request_reseed "a peer already holds a formed cluster"; fi
        [ "$(q "${h}" "SELECT count(*) FROM spock.local_node")" = 1 ] || continue
        if q "" "SET spock.enable_ddl_replication = off; SELECT spock.sub_create(
              subscription_name := '${sub}', provider_dsn := '$(dsn "${h}")',
              replication_sets := ARRAY['default','default_insert_only','ddl_sql'],
              synchronize_structure := false, synchronize_data := false, forward_origins := '{}')" >/dev/null; then
          log "created ${sub}"
        else
          warn "creating ${sub} failed: $(tail -n 1 "${RUN_DIR}/daemon.err")"
        fi
      done
      # Formed = every node in the topology has a replicating subscription from
      # every other node (checked on each node, by name).
      if [ "${PENDING}" -eq 0 ]; then
        INCOMPLETE=""
        for ni in "${ALL_NODES[@]}"; do
          h="${ni%%|*}"; nn="${ni##*|}"
          [ "${h}" = "${SELF_FQDN}" ] && h=""
          if [ -n "${h}" ] && ! up "${h}"; then INCOMPLETE="${INCOMPLETE} ${nn}=unreachable"; continue; fi
          ok=$(q "${h}" "SELECT count(*) FROM spock.sub_show_status() WHERE status = 'replicating' AND subscription_name LIKE 'sub\_%\_${nn}'")
          [ "${ok}" = "${PEER_COUNT}" ] || INCOMPLETE="${INCOMPLETE} ${nn}=${ok:-?}/${PEER_COUNT}"
        done
        if [ -z "${INCOMPLETE}" ]; then
          printf '%s' "${MESH_ID}" > "${MESH_MARKER}"
          printf 'formed' > "${FORMED_FLAG}"
          log "cluster formed: replication between all ${#ALL_NODES[@]} nodes is established"
          break
        fi
        log "waiting for replication between all nodes:${INCOMPLETE}"
      fi
      sleep 10
    done
  fi

  # ---------- 2b. application password: one value cluster-wide ----------
  # ALTER ROLE does not replicate. A node restarted after the credentials
  # secret changed carries the new password; it sets it on every peer that
  # still has another, so all nodes accept the same password at once and only
  # PgBouncer needs a restart (README, "Rotating passwords"). Only at boot: a
  # node still on the previous secret must never push the old password back.
  push_app_pw() {
    local ni h
    for ni in "${ALL_NODES[@]}"; do
      h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
      up "${h}" || continue
      [ "$(q "${h}" "SELECT rtrim(pg_catalog.pg_read_file('pgedge-app-pw', 0, 80, true), E'\\n')")" = "${APP_PW_SHA}" ] && continue
      if PGOPTIONS="${PGOPTIONS}" psql -X -q -v ON_ERROR_STOP=1 -h "${h}" -p 5432 -U "${ADMIN_USER}" -d postgres \
           -v app="${PG_USERNAME}" -v sha="${APP_PW_SHA}" >/dev/null 2>>"${RUN_DIR}/daemon.err" <<'SQL'
\getenv pw PG_PASSWORD
SET log_statement = 'none';
SET log_min_error_statement = 'panic';
ALTER ROLE :"app" PASSWORD :'pw';
SELECT format('COPY (SELECT %L) TO %L', :'sha', current_setting('data_directory') || '/pgedge-app-pw') \gexec
SQL
      then log "application password updated on ${ni##*|}"
      else warn "could not update the application password on ${ni##*|}"
      fi
    done
  }
  push_app_pw

  # ---------- 3. catch up, then open; keep watching ----------
  # Opens once every subscription is replicating and each reachable provider
  # has less than LAG_MAX bytes of WAL this node has not confirmed. Providers
  # that cannot be reached do not block (surviving an outage is the point) --
  # unless NONE can be reached and this node was last known in sync more than
  # STALE_MAX ago: it may have been forgotten or left far behind.
  LAG_MAX=$((64 * 1024 * 1024))
  STALE_MAX=1800
  INSYNC_FILE="${PGDATA}/pgedge-last-in-sync"
  LAST_EXC=$(q "" "SELECT count(*) FROM spock.exception_log" || echo 0)
  LAST_LOG=0; LAST_EPOCH=0
  GONE_SINCE=""
  while :; do
    REASON=""; MISSING_SLOT=0; REACHED=0
    : > "${RUN_DIR}/daemon.err"
    # Fail closed: a status query that errors twice in a row is not "nothing
    # to wait for".
    if SUBS=$(q "" "SELECT subscription_name, status, slot_name, provider_dsn FROM spock.sub_show_status()"); then
      STATUS_FAILS=0
    else
      STATUS_FAILS=$(( ${STATUS_FAILS:-0} + 1 )); SUBS=""
      [ "${STATUS_FAILS}" -ge 2 ] && REASON="cannot read this node's subscription status: $(tail -n 1 "${RUN_DIR}/daemon.err")"
      [ "${STATUS_FAILS}" -lt 2 ] && { sleep 15; continue; }
    fi
    while IFS='|' read -r sub status slot pdsn; do
      [ -n "${sub}" ] || continue
      ph=$(echo "${pdsn}" | sed -E 's/.*host=([^ ]+).*/\1/')
      if ! up "${ph}"; then continue; fi
      # A provider that is not a formed member (it is being rebuilt) does not
      # count: its old slots are gone by design, and it re-subscribes when it joins.
      peer_formed "${ph}" || continue
      st=$(q "${ph}" "SELECT coalesce(wal_status,'') || '|' || coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn)::bigint, -1) FROM pg_replication_slots WHERE slot_name = '${slot}'") || continue
      REACHED=1
      if [ -z "${st}" ]; then
        # The provider answered, and the slot that feeds this node is gone.
        REASON="slot ${slot} on ${ph} is gone"; MISSING_SLOT=1; break
      fi
      ws="${st%%|*}"; lag="${st##*|}"
      if [ "${ws}" = lost ]; then REASON="slot ${slot} on ${ph} was invalidated (max_slot_wal_keep_size)"; MISSING_SLOT=1; break; fi
      # The volume went back in time (restored from a snapshot): changes this
      # node already confirmed are missing and will never be sent again.
      pe=$(peer_epoch_of_me "${ph}")
      if [ "$(my_epoch)" -gt 0 ] && [ "${pe:-0}" -gt $(( $(my_epoch) + EPOCH_SLACK )) ] 2>/dev/null; then
        REASON="${ph} saw this node in sync at $(date -u -d "@${pe}" +%FT%TZ 2>/dev/null || echo "${pe}"), but its volume was last in sync at $(date -u -d "@$(my_epoch)" +%FT%TZ 2>/dev/null || my_epoch): the volume was restored from an older state"; MISSING_SLOT=1; break
      fi
      if [ "${status}" != replicating ]; then REASON="${REASON:-subscription ${sub} is ${status}}"; fi
      [ "${lag}" -ge 0 ] 2>/dev/null && [ "${lag}" -gt "${LAG_MAX}" ] && REASON="${REASON:-${lag} bytes behind ${ph}}"
    done <<< "${SUBS}"

    if [ -z "${REASON}" ] && [ "${REACHED}" = 0 ] && [ "${PEER_COUNT}" -gt 0 ] && [ "$(cat "${GATE_STATE}")" != open ]; then
      last=$(cat "${INSYNC_FILE}" 2>/dev/null || echo 0)
      if [ $(( $(date +%s) - last )) -gt "${STALE_MAX}" ]; then
        if [ "${last}" -gt 0 ] 2>/dev/null; then
          REASON="no peer can be reached, and this node was last in sync $(( ($(date +%s) - last) / 60 )) minutes ago"
        else
          REASON="no peer can be reached, and this node has not been in sync with a peer yet"
        fi
      fi
    fi

    if [ "${MISSING_SLOT}" = 1 ]; then
      printf '%s' "${REASON}" > "${PGDATA}/pgedge-needs-rebuild"
      set_gate closed "${REASON}; this node can no longer receive those changes"
      # Rebuild only from a peer that is in sync: never discard the last copy.
      OPEN_PEER=""
      for ni in "${ALL_NODES[@]}"; do
        h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
        up "${h}" || continue
        [ "$(q "${h}" "SELECT pg_catalog.pg_read_file('pgedge-gate-state', 0, 4, true)")" = open ] && { OPEN_PEER="${ni##*|}"; break; }
      done
      if [ -z "${OPEN_PEER}" ]; then
        # No node is in sync. Only if EVERY node in the topology answers and
        # every one of them also needs a rebuild (a partition that outlived the
        # retained WAL on both sides), the first in topology order becomes the
        # copy the others rebuild from, so the cluster does not stay closed
        # forever. Anything else (a node unreachable, one still catching up)
        # keeps waiting: never two copies serving apart.
        ALL_NEED=1
        for ni in "${ALL_NODES[@]}"; do
          h="${ni%%|*}"; [ "${h}" = "${SELF_FQDN}" ] && continue
          up "${h}" || { ALL_NEED=0; break; }
          [ -n "$(q "${h}" "SELECT pg_catalog.pg_read_file('pgedge-needs-rebuild', 0, 1, true)")" ] || { ALL_NEED=0; break; }
        done
        FIRST="${ALL_NODES[0]%%|*}"
        now=$(date +%s)
        if [ "${ALL_NEED}" = 1 ] && [ "${FIRST}" = "${SELF_FQDN}" ] && [ -n "${NONE_OPEN_SINCE:-}" ] && [ $((now - NONE_OPEN_SINCE)) -ge 300 ]; then
          warn "no node has been in sync for 5 minutes (${REASON}): this node is the first in the topology and serves again; the others rebuild from it, and changes only they held since they lost contact are lost"
          q "" "SET spock.enable_ddl_replication = off; SELECT spock.sub_drop(sub_name, true) FROM spock.subscription" >/dev/null
          rm -f "${PGDATA}/pgedge-needs-rebuild"
          set_gate open "serving as the copy the other nodes rebuild from"
          NONE_OPEN_SINCE=""
          sleep 15; continue
        fi
        NONE_OPEN_SINCE="${NONE_OPEN_SINCE:-${now}}"
        if [ $((now - LAST_LOG)) -ge 60 ]; then LAST_LOG=${now}; warn "this node needs a rebuild (${REASON}), but no peer is in sync to copy from: keeping its data and waiting (README, \"Rebuilding a node\")"; fi
      else
        NONE_OPEN_SINCE=""
        # Let every known peer receive what only this node has, then rebuild
        # it. A peer that is down is waited for (its slot here holds what it
        # has not received); a slot that is already lost cannot be drained.
        DRAINED=0
        for _ in $(seq 1 60); do
          BEHIND=$(q "" "SELECT string_agg(s.slot_name, ' ') FROM pg_replication_slots s
                         JOIN spock.node me ON me.node_id = (SELECT node_id FROM spock.local_node)
                         JOIN spock.node n ON n.node_id <> me.node_id
                         WHERE s.slot_name = spock.spock_gen_slot_name(current_database()::name, me.node_name::name, ('sub_' || me.node_name || '_' || n.node_name)::name)
                           AND coalesce(s.wal_status, '') <> 'lost'
                           AND pg_wal_lsn_diff(pg_current_wal_lsn(), s.confirmed_flush_lsn) > 1048576")
          [ $? -eq 0 ] && [ -z "${BEHIND}" ] && { DRAINED=1; break; }
          sleep 10
        done
        if [ "${DRAINED}" = 1 ]; then request_reseed "${REASON}"; fi
        warn "this node needs a rebuild (${REASON}); these peers have not yet received all of its changes: ${BEHIND:-?} -- waiting"
      fi
    else
      NONE_OPEN_SINCE=""
    fi

    if [ -z "${REASON}" ]; then
      set_gate open "in sync with every reachable peer"
      rm -f "${PGDATA}/pgedge-needs-rebuild"
      date +%s > "${INSYNC_FILE}"
      # Record the in-sync epoch on the peers once a minute.
      if [ $(( $(date +%s) - LAST_EPOCH )) -ge 60 ]; then raise_epoch; LAST_EPOCH=$(date +%s); fi
    elif [ "$(cat "${GATE_STATE}")" != open ]; then
      now=$(date +%s)
      if [ $((now - LAST_LOG)) -ge 60 ]; then LAST_LOG=${now}; log "app access stays closed until caught up: ${REASON}"; fi
    else
      # Open, but not in sync (a subscription down, or lag): warn, keep serving.
      # Closing here could close every node at once (one large transaction
      # lags them all), and nothing would reopen them in a coordinated way.
      now=$(date +%s)
      if [ $((now - LAST_LOG)) -ge 60 ]; then LAST_LOG=${now}; warn "serving, but not in sync: ${REASON}"; fi
    fi
    [ "$(cat "${GATE_STATE}")" = open ] && align_sequences


    # Visible conflicts: rows the subscription could not apply.
    EXC=$(q "" "SELECT count(*) FROM spock.exception_log")
    if [ -n "${EXC}" ] && [ "${EXC}" -gt "${LAST_EXC:-0}" ] 2>/dev/null; then
      warn "$((EXC - LAST_EXC)) new row(s) in spock.exception_log -- changes from a peer could not be applied here:"
      q "" "SELECT format('  %s from %s: %s', retry_errored_at, coalesce((SELECT node_name FROM spock.node WHERE node_id = remote_origin), remote_origin::text), left(error_message, 200)) FROM spock.exception_log ORDER BY retry_errored_at DESC LIMIT 3" | sed "s/^/${P} /" >&2
      LAST_EXC=${EXC}
    fi

    # Scale-down: a node no longer in the topology, unreachable for 10 minutes,
    # is forgotten here (its subscriptions, its slots, its node record).
    if load_topology; then
      WANT=" $(for ni in "${ALL_NODES[@]}"; do printf '%s ' "${ni##*|}"; done)"
      for gone in $(q "" "SELECT node_name FROM spock.node WHERE node_name <> '${NODE_NAME}'"); do
        case "${WANT}" in *" ${gone} "*) continue ;; esac
        gh=$(q "" "SELECT regexp_replace(i.if_dsn, '.*host=([^ ]+).*', '\1') FROM spock.node n JOIN spock.node_interface i ON i.if_nodeid = n.node_id WHERE n.node_name = '${gone}' LIMIT 1")
        if [ -n "${gh}" ] && up "${gh}"; then continue; fi
        case " ${GONE_SINCE} " in
          *" ${gone}="*) t0=$(echo " ${GONE_SINCE} " | sed -E "s/.* ${gone}=([0-9]+) .*/\1/") ;;
          *) GONE_SINCE="${GONE_SINCE} ${gone}=$(date +%s)"; continue ;;
        esac
        [ $(( $(date +%s) - t0 )) -ge 600 ] || continue
        log "removing ${gone}: no longer in the topology and unreachable for 10 minutes"
        q "" "SET spock.enable_ddl_replication = off;
          SELECT spock.sub_drop(s.sub_name, true) FROM spock.subscription s
            JOIN spock.node o ON o.node_id = s.sub_origin WHERE o.node_name = '${gone}';
          SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots
            WHERE NOT active AND slot_name = spock.spock_gen_slot_name(current_database()::name, '${NODE_NAME}'::name, 'sub_${NODE_NAME}_${gone}'::name);
          SELECT spock.node_drop('${gone}', true);" >/dev/null \
          || warn "could not remove ${gone}: $(tail -n 1 "${RUN_DIR}/daemon.err")"
      done
    fi
    # Between passes, an open node re-aligns its sequences every 2 s: after a
    # failover or failback the previous node's last inserts keep arriving for a
    # few seconds, and each one could otherwise be handed out again here.
    for _ in 1 2 3 4 5 6 7; do
      sleep 2
      [ "$(cat "${GATE_STATE}")" = open ] && align_sequences
    done
  done
) &
DAEMON_PID=$!

# --- PostgreSQL, supervised --------------------------------------------------------
# This shell stays PID 1. A stop signal becomes a FAST shutdown (SIGINT): the
# platform's SIGTERM would otherwise be a smart shutdown that waits for every
# open session (a backup, a peer's join, an idle client) until the grace period
# runs out, and the next start would begin with crash recovery. The daemon above
# is part of the node (gate, rebuild detection, sequence alignment): if it ever
# ends while PostgreSQL runs, PostgreSQL is stopped so the container restarts.
echo "${PG_BIN}" > "${SERVING}"
log "starting PostgreSQL"
"${PG_BIN}/postgres" -D "${PGDATA}" "${SERVER_OPTS[@]}" &
PG_PID=$!
STOPPING=""
DAEMON_LOST=""
trap 'STOPPING=1; kill -INT "${PG_PID}" 2>/dev/null || true' TERM INT
while kill -0 "${PG_PID}" 2>/dev/null; do
  if [ -z "${STOPPING}" ] && ! kill -0 "${DAEMON_PID}" 2>/dev/null; then
    warn "the node's background process ended; stopping PostgreSQL so the node restarts"
    STOPPING=1; DAEMON_LOST=1
    kill -INT "${PG_PID}" 2>/dev/null || true
  fi
  sleep 2 & wait $! || true
done
PG_RC=0
wait "${PG_PID}" || PG_RC=$?
kill "${DAEMON_PID}" 2>/dev/null || true
log "PostgreSQL stopped (exit ${PG_RC})"
[ -z "${DAEMON_LOST}" ] || exit 1
exit "${PG_RC}"
