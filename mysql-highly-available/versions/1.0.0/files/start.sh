#!/bin/bash
# mysql-highly-available member supervisor (PID 1 of the mysql container).
# Starts mysqld as a child (so a clone's "restart me" exit 16 restarts it in place),
# and runs a reconciler that forms, joins and recovers the InnoDB Cluster with MySQL Shell.
set -u

log() { echo "[mysql-ha] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

WL=${CPLN_WORKLOAD##*/}
LOC=${CPLN_LOCATION##*/}
IDX=${HOSTNAME##*-}
N=${REPLICAS:-3}
BASE=/var/lib/mysql-ha
D=$BASE/data
R=$BASE/restore
STATE=$BASE/backup-state
RUN=/var/run/mysqld
SOCK=$RUN/mysqld.sock
CNF=/etc/mysql-ha.cnf
ROOTCNF=/tmp/mysql-ha-root.cnf
CLUSTER=$(printf 'ha_%s' "${MYSQL_HA_RELEASE:-cluster}" | tr -c 'A-Za-z0-9_\n' '_' | cut -c1-40)

fq() { echo "replica-$1.${WL}.${LOC}.${CPLN_GVC}.cpln.local"; }
SELF=$(fq "$IDX")

# ── SQL quoting: string literals and identifiers built from secret values ──
sql_str() { local s=${1//\\/\\\\}; s=${s//\'/\'\'}; printf "'%s'" "$s"; }
sql_id() { local s=${1//\`/\`\`}; printf '`%s`' "$s"; }
cnf_str() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; printf '"%s"' "$s"; }

hold() {
  # Never start mysqld; the readiness probe prints the first lines and fails, liveness passes.
  printf '%s\n' "$@" > /tmp/mysql-ha-guard
  while true; do cat /tmp/mysql-ha-guard; sleep 30; done
}

# ── Own FQDN → pod IPv4 (Group Replication needs its address to be a local interface) ──
pin_self() {
  local ip
  ip=$(getent ahostsv4 "$HOSTNAME" | awk '{print $1; exit}')
  [ -z "$ip" ] && ip=$(awk '/32 host LOCAL/{print f} {f=$2}' /proc/net/fib_trie 2>/dev/null | grep -v '^127\.' | head -1)
  [ -z "$ip" ] && { log "WARN cannot determine the pod IPv4 address"; return; }
  if ! grep -qx "$ip $SELF" /etc/hosts; then
    grep -v " ${SELF}\$" /etc/hosts > /tmp/hosts.new
    echo "$ip $SELF" >> /tmp/hosts.new
    cat /tmp/hosts.new > /etc/hosts
    log "pinned $SELF to $ip"
  fi
}

if ! [[ "$IDX" =~ ^[0-9]+$ ]] || [ "$IDX" -ge "$N" ]; then
  hold "mysql-ha: replica index $IDX is not below replicas=$N; this replica should not exist"
fi

mkdir -p "$RUN" "$BASE"
chown mysql:mysql "$RUN" "$BASE"
# State directories the backup container (another uid in the mysql group) writes into.
mkdir -p "$STATE"; chown mysql:mysql "$STATE"; chmod 2770 "$STATE"
umask 077
printf '[client]\nuser=root\npassword=%s\n' "$(cnf_str "$MYSQL_ROOT_PASSWORD")" > "$ROOTCNF"
umask 022
pin_self
touch /tmp/mysql-ha-starting
log "replica $IDX of $N, self $SELF, cluster $CLUSTER"

# ── Series guard: a datadir from another MySQL series is never opened ──
if [ -f "$D/mysql_upgrade_history" ]; then
  data_series=$(grep -o '"version":"[0-9]*\.[0-9]*' "$D/mysql_upgrade_history" | tail -1 | sed 's/.*"//')
  image_series=$(mysqld --version | grep -o 'Ver [0-9]*\.[0-9]*' | awk '{print $2}')
  if [ -n "$data_series" ] && [ -n "$image_series" ] && [ "$data_series" != "$image_series" ]; then
    hold "mysql-ha: REFUSING TO START: the data directory is MySQL $data_series and the image is MySQL $image_series." \
         "Set image back to a MySQL $data_series image (helm upgrade --set image=...)." \
         "Moving to another series is a restore into a new release (README, Restoring to a point in time)."
  fi
fi

start_temp() { # $1 = socket; extra args follow
  local sock=$1; shift
  mysqld --no-defaults --user=mysql --datadir="$D" --skip-networking --socket="$sock" \
    --pid-file="$RUN/temp.pid" --plugin-load-add=auth_socket.so "$@" > /tmp/mysqld-temp.log 2>&1 &
  for _ in $(seq 1 120); do
    mysqladmin --socket="$sock" -u ha_local ping >/dev/null 2>&1 && return 0
    mysqladmin --socket="$sock" -uroot ping >/dev/null 2>&1 && return 0
    sleep 1
  done
  log "ERROR temporary server did not start:"; tail -20 /tmp/mysqld-temp.log; return 1
}
stop_temp() { mysqladmin --socket="$1" -u ha_local shutdown >/dev/null 2>&1; for _ in $(seq 1 60); do [ -e "$RUN/temp.pid" ] || break; sleep 1; done; sleep 1; }

# This release's passwords, applied on first creation and after a restore.
apply_local_accounts() { # $1 = socket; connects as ha_local
  mysql --socket="$1" -u ha_local <<SQL
SET sql_log_bin=0;
ALTER USER root@localhost IDENTIFIED BY $(sql_str "$MYSQL_ROOT_PASSWORD");
CREATE USER IF NOT EXISTS root@'%' IDENTIFIED BY $(sql_str "$MYSQL_ROOT_PASSWORD");
ALTER USER root@'%' IDENTIFIED BY $(sql_str "$MYSQL_ROOT_PASSWORD");
GRANT ALL ON *.* TO root@'%' WITH GRANT OPTION;
SQL
}

# ── Point-in-time restore into an empty datadir (replica-0 only) ──
restore_flow() {
  log "restore: requesting a point-in-time restore from the backup container"
  mkdir -p "$R"; chown mysql:mysql "$R"; chmod 2770 "$R"
  rm -rf "$R"/data "$R"/prepared "$R"/server-up "$R"/replayed "$R"/failed
  touch /tmp/mysql-ha-restoring "$R/request"
  until [ -f "$R/prepared" ] || [ -f "$R/failed" ]; do sleep 5; done
  if [ -f "$R/failed" ]; then log "ERROR restore failed: $(cat "$R/failed"); retrying in 60 s"; rm -f "$R/request"; sleep 60; return 1; fi
  log "restore: moving the prepared backup into the data directory"
  rm -rf "$D"; mv "$R/data" "$D"; chown -R mysql:mysql "$D"
  rm -f "$D/auto.cnf" "$D/mysqld-auto.cnf"
  start_temp "$RUN/restore.sock" --server-id=1 --gtid-mode=ON --enforce-gtid-consistency=ON \
    --skip-replica-start --loose-group-replication-start-on-boot=OFF || { rm -f "$R/request"; return 1; }
  apply_local_accounts "$RUN/restore.sock" || { log "ERROR restore: cannot set the root password"; stop_temp "$RUN/restore.sock"; return 1; }
  touch "$R/server-up"
  until [ -f "$R/replayed" ] || [ -f "$R/failed" ]; do sleep 5; done
  if [ -f "$R/failed" ]; then log "ERROR restore replay failed: $(cat "$R/failed"); retrying in 60 s"; stop_temp "$RUN/restore.sock"; rm -f "$R/request"; sleep 60; return 1; fi
  log "restore: binlogs replayed; resetting cluster metadata and accounts"
  mysql --socket="$RUN/restore.sock" -u ha_local <<SQL
SET sql_log_bin=0;
DROP SCHEMA IF EXISTS mysql_innodb_cluster_metadata;
SQL
  for u in $(mysql --socket="$RUN/restore.sock" -u ha_local -N -B -e "SELECT CONCAT(QUOTE(user),'@',QUOTE(host)) FROM mysql.user WHERE user LIKE 'mysql_innodb_cluster_%' OR user LIKE 'mysql_router%' OR user='mysqlrouter'"); do
    mysql --socket="$RUN/restore.sock" -u ha_local -e "SET sql_log_bin=0; DROP USER $u"
  done
  apply_local_accounts "$RUN/restore.sock"
  # This release's application login replaces the source release's.
  mysql --socket="$RUN/restore.sock" -u ha_local <<SQL
SET sql_log_bin=0;
CREATE DATABASE IF NOT EXISTS $(sql_id "$APP_DATABASE");
CREATE USER IF NOT EXISTS $(sql_str "$APP_USERNAME")@'%' IDENTIFIED BY $(sql_str "$APP_PASSWORD");
ALTER USER $(sql_str "$APP_USERNAME")@'%' IDENTIFIED BY $(sql_str "$APP_PASSWORD");
GRANT ALL ON $(sql_id "$APP_DATABASE").* TO $(sql_str "$APP_USERNAME")@'%';
SQL
  stop_temp "$RUN/restore.sock"
  rm -f "$R/request" "$R/prepared" "$R/server-up" "$R/replayed"
  touch "$BASE/restore.done"
  rm -f /tmp/mysql-ha-restoring
  log "restore: complete"
}

if [ ! -d "$D/mysql" ]; then
  if [ "${MYSQL_HA_RESTORE:-false}" = "true" ] && [ "$IDX" = 0 ] && [ ! -f "$BASE/restore.done" ]; then
    until restore_flow; do :; done
  else
    log "fresh data directory: initializing"
    rm -rf "$D"
    mysqld --no-defaults --initialize-insecure --user=mysql --datadir="$D" 2>&1 | tail -2
    start_temp /tmp/init.sock --skip-log-bin || exit 1
    mysql --socket=/tmp/init.sock -uroot <<SQL
SET sql_log_bin=0;
CREATE USER ha_local@localhost IDENTIFIED WITH auth_socket AS 'root';
GRANT ALL ON *.* TO ha_local@localhost WITH GRANT OPTION;
SQL
    apply_local_accounts /tmp/init.sock
    stop_temp /tmp/init.sock
  fi
fi

cat > "$CNF" <<CNF
[mysqld]
user=mysql
datadir=$D
socket=$SOCK
pid-file=$RUN/mysqld.pid
server_id=$((IDX + 1))
report_host=$SELF
report_port=3306
gtid_mode=ON
enforce_gtid_consistency=ON
plugin_load_add=group_replication.so;mysql_clone.so;auth_socket.so
disabled_storage_engines=MyISAM,BLACKHOLE,FEDERATED,ARCHIVE,MEMORY
sql_generate_invisible_primary_key=ON
binlog_expire_logs_seconds=259200
innodb_buffer_pool_size=${INNODB_BUFFER_POOL_SIZE:-768M}
loose-group_replication_message_cache_size=268435456
# AdminAPI persists ON once the member is in a cluster (mysqld-auto.cnf wins over this file)
loose-group_replication_start_on_boot=OFF
mysqlx=OFF
skip_name_resolve=ON
host_cache_size=0
CNF

# ── Helpers for the reconciler ──
sq() { mysql --socket="$SOCK" -u ha_local -N -B -e "$1" 2>/dev/null; }
rq() { mysql --defaults-extra-file="$ROOTCNF" -h "$1" -P3306 --connect-timeout=3 -N -B -e "$2" 2>/dev/null; }
# MySQL Shell (JavaScript) as root; the password comes from the 0600 option file, and AdminAPI
# reuses the session's credentials for the other members. (mysqlsh reads [client] option groups:
# without --defaults-file it would auto-connect to the local socket as the OS user.)
shell() {
  mysqlsh --defaults-file="$ROOTCNF" --js --no-wizard -h "$1" -P 3306 -e "$2" 2>&1 | grep -v -E '^$|LC_ALL'
}
inst() { echo "'$1:3306'"; }

housekeeping() {
  # Runs on the primary: the app user and database, the Router account, metadata pruning.
  local now; now=$(date +%s)
  if [ -f /tmp/mysql-ha-hk ] && [ $((now - $(cat /tmp/mysql-ha-hk))) -lt 600 ]; then return; fi
  local ok=1
  if [ "$(sq "SELECT COUNT(*) FROM mysql.user WHERE user=$(sql_str "$APP_USERNAME") AND host='%'")" != 1 ]; then
    log "creating the application user and database"
    mysql --socket="$SOCK" -u ha_local <<SQL || ok=0
CREATE DATABASE IF NOT EXISTS $(sql_id "$APP_DATABASE");
CREATE USER IF NOT EXISTS $(sql_str "$APP_USERNAME")@'%' IDENTIFIED BY $(sql_str "$APP_PASSWORD");
GRANT ALL ON $(sql_id "$APP_DATABASE").* TO $(sql_str "$APP_USERNAME")@'%';
SQL
  fi
  if [ "$(sq "SELECT COUNT(*) FROM mysql.user WHERE user='mysqlrouter' AND host='%'")" != 1 ]; then
    log "creating the MySQL Router account"
    shell "$SELF" "dba.getCluster().setupRouterAccount('mysqlrouter@%',{password:os.getenv('ROUTER_PASSWORD')})" | tail -2
    [ "$(sq "SELECT COUNT(*) FROM mysql.user WHERE user='mysqlrouter' AND host='%'")" = 1 ] || ok=0
  fi
  # Members removed by a scale-down, and Router registrations not seen for a day.
  shell "$SELF" "
    var c=dba.getCluster(), n=$N;
    var t=c.status().defaultReplicaSet.topology;
    for (var k in t) { var m=k.match(/^replica-([0-9]+)\\./); if (m && parseInt(m[1])>=n) { print('pruning removed member '+k+'\\n'); c.removeInstance(k,{force:true}); } }
    var r=c.listRouters().routers;
    for (var k in r) { var lc=r[k].lastCheckIn; if (lc && (Date.now()-Date.parse(lc.replace(' ','T')+'Z'))>86400000) { print('pruning router '+k+'\\n'); c.removeRouterMetadata(k); } }
  " | grep -E 'pruning|rror' || true
  [ "$ok" = 1 ] && echo "$now" > /tmp/mysql-ha-hk
}

reconcile() {
  local last_add=0
  while true; do
    sleep 5
    pin_self
    sq "SELECT 1" >/dev/null || continue
    rm -f /tmp/mysql-ha-starting
    local st role meta
    st=$(sq "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")
    role=$(sq "SELECT MEMBER_ROLE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")
    meta=$(sq "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='mysql_innodb_cluster_metadata'")
    echo "${st:-NONE} ${role:-} meta=${meta:-?}" > /tmp/mysql-ha-state
    case "$st" in
      ONLINE)
        rm -f /tmp/mysql-ha-ready-anyway
        [ "$role" = PRIMARY ] && housekeeping
        continue ;;
      RECOVERING) touch /tmp/mysql-ha-ready-anyway; continue ;;
    esac
    # Not in a group: a not-ready replica is unreachable, so stay "ready" while the group forms.
    touch /tmp/mysql-ha-ready-anyway
    if [ "$(sq "SELECT COUNT(*) FROM performance_schema.clone_status WHERE STATE='In Progress'")" = 1 ]; then continue; fi
    local prim="" reach=0 peers_meta=0 j h r p
    for j in $(seq 0 $((N - 1))); do
      [ "$j" = "$IDX" ] && continue
      h=$(fq "$j")
      r=$(rq "$h" "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='mysql_innodb_cluster_metadata'") || continue
      [ -n "$r" ] || continue
      reach=$((reach + 1)); [ "$r" -gt 0 ] && peers_meta=$((peers_meta + 1))
      p=$(rq "$h" "SELECT MEMBER_HOST FROM performance_schema.replication_group_members WHERE MEMBER_ROLE='PRIMARY' AND MEMBER_STATE='ONLINE'")
      [ -n "$p" ] && prim=$p
    done
    if [ -n "$prim" ]; then
      [ $(($(date +%s) - last_add)) -lt 120 ] && continue
      last_add=$(date +%s)
      local inmeta
      inmeta=$(rq "$prim" "SELECT COUNT(*) FROM mysql_innodb_cluster_metadata.instances WHERE address='${SELF}:3306'")
      if [ "${inmeta:-0}" -gt 0 ]; then
        log "rejoining the cluster via $prim"
        shell "$prim" "dba.getCluster().rejoinInstance($(inst "$SELF"))" | tail -3
      else
        log "joining the cluster by clone via $prim"
        shell "$prim" "dba.getCluster().addInstance($(inst "$SELF"),{recoveryMethod:'clone',recoveryProgress:0})" | tail -5
      fi
      continue
    fi
    if [ "${meta:-0}" = 0 ] && [ "$IDX" = 0 ] && [ "$reach" = $((N - 1)) ] && [ "$peers_meta" = 0 ]; then
      log "every member is fresh: creating cluster $CLUSTER"
      shell "$SELF" "dba.createCluster('$CLUSTER',{communicationStack:'MYSQL',memberSslMode:'REQUIRED',gtidSetIsComplete:true})" | tail -3
      continue
    fi
    if [ "${meta:-0}" -gt 0 ] && [ "$reach" = $((N - 1)) ]; then
      local mine best=1 g sup eq
      mine=$(sq "SELECT @@gtid_executed" | tr -d '\n')
      for j in $(seq 0 $((N - 1))); do
        [ "$j" = "$IDX" ] && continue
        g=$(rq "$(fq "$j")" "SELECT @@gtid_executed" | tr -d '\n')
        sup=$(sq "SELECT GTID_SUBSET('$g','$mine')"); [ "$sup" = 1 ] || best=0
        if [ "$best" = 1 ] && [ "$j" -lt "$IDX" ]; then eq=$(sq "SELECT GTID_SUBSET('$mine','$g')"); [ "$eq" = 1 ] && best=0; fi
      done
      if [ "$best" = 1 ]; then
        log "complete outage: this member is the most advanced; rebooting the cluster"
        shell "$SELF" "dba.rebootClusterFromCompleteOutage('$CLUSTER')" | tail -4
      fi
    elif [ "${meta:-0}" -gt 0 ]; then
      log "complete outage: waiting for every member to be reachable ($reach of $((N - 1)) peers)"
    fi
  done
}

switchover() {
  # Planned stop of the primary: hand the role to the lowest-index ONLINE secondary first.
  [ "$(sq "SELECT MEMBER_ROLE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")" = PRIMARY ] || return 0
  local uuid
  uuid=$(sq "SELECT MEMBER_ID FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE' AND MEMBER_ROLE='SECONDARY' ORDER BY MEMBER_HOST LIMIT 1")
  [ -n "$uuid" ] || return 0
  log "SIGTERM on the primary: switching the primary role to $uuid"
  timeout 20 mysql --socket="$SOCK" -u ha_local -e "SELECT group_replication_set_as_primary('$uuid')" >/dev/null 2>&1 \
    || log "WARN switchover did not finish; stopping anyway"
}

STOP=0 MPID="" RPID=""
trap 'STOP=1; switchover; log "stopping mysqld"; [ -n "$MPID" ] && kill -TERM "$MPID"' TERM INT
reconcile &
RPID=$!
while true; do
  pin_self
  MYSQLD_PARENT_PID=$$ mysqld --defaults-file="$CNF" &
  MPID=$!
  log "mysqld started (pid $MPID)"
  rc=0
  while kill -0 "$MPID" 2>/dev/null; do wait "$MPID"; rc=$?; done
  [ "$STOP" = 1 ] && { kill "$RPID" 2>/dev/null; log "stopped"; exit 0; }
  if [ ! -d "$D/mysql" ]; then
    log "the data directory is gone; starting over (this member will rejoin by clone)"
    kill "$RPID" 2>/dev/null
    exec /bin/bash "$0"
  fi
  if [ "$rc" = 16 ]; then log "mysqld asked for a restart (clone finished)"; else log "mysqld exited (code $rc); restarting in 5 s"; sleep 5; fi
done
