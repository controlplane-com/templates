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

mkdir -p "$RUN" "$BASE" "$BASE/tmp"
chown mysql:mysql "$RUN" "$BASE" "$BASE/tmp"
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

# True when any reachable peer already has cluster metadata (the restore ran before and only
# this member's volume is new): a restore must never replace a running cluster's data.
peer_has_cluster() {
  local j r
  for j in $(seq 1 $((N - 1))); do
    r=$(mysql --defaults-extra-file="$ROOTCNF" -h "$(fq "$j")" -P3306 --connect-timeout=3 -N -B \
          -e "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='mysql_innodb_cluster_metadata'" 2>/dev/null)
    [ "${r:-0}" -gt 0 ] && return 0
  done
  return 1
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
  do_restore=false
  if [ "${MYSQL_HA_RESTORE:-false}" = "true" ] && [ "$IDX" = 0 ] && [ ! -f "$BASE/restore.done" ]; then
    if peer_has_cluster; then
      log "restore: skipped; another member already holds this cluster, so this member joins it by clone (set backup.restore.enabled: false once a restore is done)"
    else
      do_restore=true
    fi
  fi
  if [ "$do_restore" = true ]; then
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
# sort files of big queries and ALTER TABLE rebuilds go on the volume, not the container's small disk
tmpdir=$BASE/tmp
# 1 GiB of redo: the 100 MB default stalls write-heavy loads on checkpoints
innodb_redo_log_capacity=1G
# zstd-compressed transactions in binlogs, Group Replication traffic and shipped binlogs
binlog_transaction_compression=ON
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
  # Bounded: an AdminAPI call that hangs must not stall the reconciler (it retries next round).
  timeout 600 mysqlsh --defaults-file="$ROOTCNF" --js --no-wizard -h "$1" -P 3306 -e "$2" 2>&1 | grep -v -E '^$|LC_ALL'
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

# ── Volume: grow this member's volume before a clone, and warn before it fills ──
GIB=1073741824
vol_bytes() { df -B1 --output="$1" "$BASE" | tail -1 | tr -d ' '; }   # size | avail | used
expand_volume() { # $1 = new capacity in GiB; the identity holds exec.expandVolume on this volume set only
  local code
  code=$(curl -s -m 30 -o /tmp/mysql-ha-expand.out -w '%{http_code}' -X POST \
    "${CPLN_ENDPOINT:-http://api.cpln.io}/org/${CPLN_ORG}/gvc/${CPLN_GVC}/volumeset/${VOLUMESET}/-command" \
    -H "Authorization: ${CPLN_TOKEN}" -H 'Content-Type: application/json' \
    -d "{\"type\":\"expandVolume\",\"spec\":{\"location\":\"$LOC\",\"volumeIndex\":$IDX,\"newStorageCapacity\":$1}}")
  [ "${code:0:1}" = 2 ] && return 0
  log "WARN volume expansion to $1 GiB was refused (HTTP $code): $(head -c 300 /tmp/mysql-ha-expand.out)"; return 1
}
# A new volume starts at volumeset.capacity, so a member that joins by clone after the data has
# grown past it would run out of space mid-clone (autoscaling reacts too slowly for a clone).
# Returns 1 while the volume is too small: the join waits for it to be grown.
EXPAND_AT=0
clone_space_ok() { # $1 = donor
  local need avail size target now max=${VOLUME_MAX_GIB:-0}
  need=$(rq "$1" "SELECT COALESCE(SUM(FILE_SIZE),0) + @@innodb_redo_log_capacity FROM information_schema.INNODB_TABLESPACES")
  [ -n "$need" ] || return 0
  need=$(( need + need / 4 + GIB ))   # 25 % and 1 GiB of headroom
  avail=$(vol_bytes avail); size=$(vol_bytes size)
  [ "$avail" -ge "$need" ] && return 0
  target=$(( (size - avail + need + GIB - 1) / GIB + 1 ))   # +1 GiB for file system overhead
  now=$(date +%s)
  [ $((now - EXPAND_AT)) -lt 600 ] && return 1   # an expansion is in progress
  EXPAND_AT=$now
  if [ "$max" = 0 ]; then
    log "ERROR this member needs about $((target)) GiB to join by clone and its volume has $((avail / GIB)) GiB free; volume autoscaling is off: expand it with cpln volumeset expand $VOLUMESET --location $LOC --volume-index $IDX --new-size $target (README, Important Notes)"
    return 1
  fi
  if [ "$target" -gt "$max" ]; then
    log "WARN this member needs about $target GiB to join by clone; growing its volume to volumeset.autoscaling.maxCapacity ($max GiB) only"
    target=$max
  fi
  if [ $(( (size + GIB - 1) / GIB )) -ge "$target" ]; then
    log "ERROR this member needs more than volumeset.autoscaling.maxCapacity ($max GiB) to join by clone: raise it (README, Important Notes)"
    return 1
  fi
  log "growing this member's volume to $target GiB before joining by clone ($((avail / GIB)) GiB free, about $((need / GIB)) GiB needed)"
  expand_volume "$target"
  return 1
}
DISK_AT=0
disk_check() {
  local now size used pct cap max=${VOLUME_MAX_GIB:-0}
  now=$(date +%s); [ $((now - DISK_AT)) -ge 600 ] || return 0
  size=$(vol_bytes size); used=$(vol_bytes used); [ -n "$size" ] && [ "$size" -gt 0 ] || return 0
  pct=$((used * 100 / size)); cap=$((size * 105 / 100 / GIB))   # the file system is a few % smaller than the volume
  if [ "$pct" -ge 95 ]; then
    DISK_AT=$now; log "ERROR volume ${pct}% full ($((used / GIB)) of $((size / GIB)) GiB): a full disk stops this member, and every member holds the same data (README, Important Notes)"
  elif [ "$pct" -ge 80 ] && { [ "$max" = 0 ] || [ "$cap" -ge "$max" ]; }; then
    DISK_AT=$now; log "WARN volume ${pct}% full ($((used / GIB)) of $((size / GIB)) GiB) and autoscaling cannot grow it further: raise volumeset.autoscaling.maxCapacity (README, Important Notes)"
  fi
}

reconcile() {
  local last_add=0 retry=20 reach_since=0 outage_since=0 outage_last_log=0
  while true; do
    sleep 5
    pin_self
    sq "SELECT 1" >/dev/null || continue
    rm -f /tmp/mysql-ha-starting
    disk_check
    local st role meta
    st=$(sq "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")
    role=$(sq "SELECT MEMBER_ROLE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")
    meta=$(sq "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='mysql_innodb_cluster_metadata'")
    echo "${st:-NONE} ${role:-} meta=${meta:-?}" > /tmp/mysql-ha-state
    case "$st" in
      ONLINE)
        rm -f /tmp/mysql-ha-ready-anyway
        reach_since=0
        outage_since=0
        if [ "$role" = PRIMARY ]; then
          # A scale-down leaves members with index >= replicas: prune them now, not at the next 10-minute pass.
          sq "SELECT address FROM mysql_innodb_cluster_metadata.instances" \
            | grep -oE '^replica-[0-9]+' | cut -d- -f2 | awk -v n="$N" '$1 >= n {f=1} END {exit !f}' && rm -f /tmp/mysql-ha-hk
          housekeeping
        fi
        continue ;;
      RECOVERING) touch /tmp/mysql-ha-ready-anyway; continue ;;
    esac
    # Not in a group: a not-ready replica is unreachable, so stay "ready" while the group forms.
    touch /tmp/mysql-ha-ready-anyway
    # The group connects back to this member through its own address, which works only once the
    # platform sees this replica as ready (above); peers learn that some seconds later. So a join
    # waits 30 s from the moment mysqld answers here ($SELF is pinned to this pod in /etc/hosts):
    # a join the group cannot complete stalls writes until it times out.
    if rq "$SELF" "SELECT 1" >/dev/null; then [ "$reach_since" = 0 ] && reach_since=$(date +%s); else reach_since=0; fi
    if [ "$(sq "SELECT COUNT(*) FROM performance_schema.clone_status WHERE STATE='In Progress'")" = 1 ]; then continue; fi
    local prim="" reach=0 peers_meta=0 lower_pending=0 j h r p
    for j in $(seq 0 $((N - 1))); do
      [ "$j" = "$IDX" ] && continue
      h=$(fq "$j")
      r=$(rq "$h" "SELECT COUNT(*) FROM information_schema.schemata WHERE schema_name='mysql_innodb_cluster_metadata'") || continue
      [ -n "$r" ] || continue
      reach=$((reach + 1)); [ "$r" -gt 0 ] && peers_meta=$((peers_meta + 1))
      # New members join one at a time, lowest index first: AdminAPI refuses concurrent addInstance.
      if [ "$j" -lt "$IDX" ] && [ "$(rq "$h" "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")" != ONLINE ]; then
        lower_pending=1
      fi
      p=$(rq "$h" "SELECT MEMBER_HOST FROM performance_schema.replication_group_members WHERE MEMBER_ROLE='PRIMARY' AND MEMBER_STATE='ONLINE'")
      [ -n "$p" ] && prim=$p
    done
    if [ -n "$prim" ]; then
      [ "$reach_since" != 0 ] && [ $(($(date +%s) - reach_since)) -ge 30 ] || continue
      [ $(($(date +%s) - last_add)) -lt "$retry" ] && continue
      last_add=$(date +%s)
      local inmeta metauuid myuuid out
      inmeta=$(rq "$prim" "SELECT COUNT(*) FROM mysql_innodb_cluster_metadata.instances WHERE address='${SELF}:3306'")
      [ -n "$inmeta" ] || continue   # the primary did not answer (it may be stopping): never guess
      metauuid=$(rq "$prim" "SELECT mysql_server_uuid FROM mysql_innodb_cluster_metadata.instances WHERE address='${SELF}:3306'")
      myuuid=$(sq "SELECT @@server_uuid")
      # Either UUID missing means a server did not answer: never remove a registration on a guess.
      if [ "${inmeta:-0}" -gt 0 ] && [ -n "$metauuid" ] && [ -n "$myuuid" ] && [ "$metauuid" != "$myuuid" ]; then
        # This member came back with a new data directory (lost volume): replace its old registration.
        log "this member's data directory is new: removing its old registration and joining by clone via $prim"
        shell "$prim" "dba.getCluster().removeInstance($(inst "$SELF"),{force:true})" | tail -2
        inmeta=0
      fi
      retry=120
      if [ "${inmeta:-0}" -gt 0 ]; then
        retry=20
        log "rejoining the cluster via $prim"
        shell "$prim" "dba.getCluster().rejoinInstance($(inst "$SELF"))" | tail -3
      elif [ "$lower_pending" = 1 ]; then
        last_add=0; continue
      else
        clone_space_ok "$prim" || { last_add=0; continue; }
        log "joining the cluster by clone via $prim"
        out=$(shell "$prim" "dba.getCluster().addInstance($(inst "$SELF"),{recoveryMethod:'clone',recoveryProgress:0})")
        printf '%s\n' "$out" | tail -5
        # Another member's join still holds the cluster lock (its clone restart): try again shortly.
        if printf '%s' "$out" | grep -q 'MYSQLSH 51500'; then retry=10; log "another member is still joining; retrying in 10 s"; fi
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
      local now; now=$(date +%s)
      [ "$outage_since" = 0 ] && outage_since=$now
      if [ $((now - outage_last_log)) -ge 60 ]; then
        outage_last_log=$now
        if [ $((now - outage_since)) -ge 600 ]; then
          log "ERROR complete outage: only $reach of $((N - 1)) peers reachable for $(( (now - outage_since) / 60 )) min; the cluster restarts automatically once every member is back (README, Important Notes: recovering from a complete outage)"
        else
          log "complete outage: waiting for every member to be reachable ($reach of $((N - 1)) peers)"
        fi
      fi
      continue
    fi
    outage_since=0
  done
}

wait_for_peers() {
  # Planned stop: give members that are still rejoining (an earlier step of the same rollout)
  # up to 90 s to come back ONLINE, so a rolling restart never takes two members out at once.
  # A rejoin takes about 45 s after the new pod starts (the 30 s settle plus the join), and the
  # platform may stop the next member before that, e.g. when a second rollout follows the first.
  # 90 s + switchover (20 s) + shutdown fit in terminationGracePeriodSeconds (150).
  local i total online
  for i in $(seq 1 45); do
    total=$(sq "SELECT address FROM mysql_innodb_cluster_metadata.instances" | grep -oE '^replica-[0-9]+' \
      | cut -d- -f2 | awk -v n="$N" '$1 < n' | wc -l)   # members a scale-down removes do not count
    online=$(sq "SELECT COUNT(*) FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE'")
    [ -n "$total" ] && [ -n "$online" ] && [ "$online" -ge "$total" ] && return 0
    [ "$(sq "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")" = ONLINE ] || return 0
    [ "$i" = 1 ] && log "SIGTERM: waiting up to 90 s for $((total - online)) member(s) to come back ONLINE"
    sleep 2
  done
  log "WARN stopping while $((total - online)) member(s) are not ONLINE"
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
trap 'STOP=1; wait_for_peers; switchover; log "stopping mysqld"; [ -n "$MPID" ] && kill -TERM "$MPID"' TERM INT
reconcile &
RPID=$!
while true; do
  pin_self
  # Never start Group Replication on boot: AdminAPI persists it ON, but a member that joins before
  # the platform sees it as ready is unreachable to the group and stalls writes until the join times
  # out. The reconciler rejoins once this member is reachable.
  [ -f "$D/mysqld-auto.cnf" ] && sed -i -E 's/("group_replication_start_on_boot": *\{"Value": *)"ON"/\1"OFF"/' "$D/mysqld-auto.cnf" && chown mysql:mysql "$D/mysqld-auto.cnf"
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
