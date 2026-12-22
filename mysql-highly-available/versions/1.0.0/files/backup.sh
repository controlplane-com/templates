#!/bin/bash
# mysql-highly-available backup container: XtraBackup full backups and continuous binlog shipping
# to Amazon S3, and the download, prepare and replay steps of a point-in-time restore.
# Runs as the image's own user; it reads the data directory through the shared mysql group.
set -u

log() { echo "[mysql-ha-backup] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

LOC=${CPLN_LOCATION##*/}
BASE=/var/lib/mysql-ha
D=$BASE/data
R=$BASE/restore
STATE=$BASE/backup-state
RUN=/var/run/mysqld
SOCK=$RUN/mysqld.sock
B=$BACKUP_BUCKET
P=${BACKUP_PREFIX%/}
XBCNF=/tmp/mysql-ha-xb.cnf

cnf_str() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; printf '"%s"' "$s"; }
umask 077
{
  printf '[client]\nuser=root\npassword=%s\n' "$(cnf_str "$MYSQL_ROOT_PASSWORD")"
  printf '[xtrabackup]\nuser=root\npassword=%s\n' "$(cnf_str "$MYSQL_ROOT_PASSWORD")"
} > "$XBCNF"
umask 027

# The image user's home is not writable; the AWS CLI caches assumed-role credentials there.
export HOME=/tmp AWS_DEFAULT_REGION=$AWS_REGION
if [ -n "${ASSUME_ROLE_ARN:-}" ]; then
  # Cross-account: the AWS CLI assumes the role with the workload identity's credentials
  # from the instance metadata endpoint, and refreshes them itself.
  mkdir -p /tmp/aws
  cat > /tmp/aws/config <<EOF
[default]
region = $AWS_REGION

[profile target]
role_arn = $ASSUME_ROLE_ARN
credential_source = Ec2InstanceMetadata
role_session_name = mysql-ha-${MYSQL_HA_RELEASE:-backup}
region = $AWS_REGION
EOF
  export AWS_CONFIG_FILE=/tmp/aws/config AWS_PROFILE=target
fi

q() { mysql --defaults-extra-file="$XBCNF" --socket="${2:-$SOCK}" -N -B -e "$1" 2>/dev/null; }
ts_epoch() { date -u -d "${1:0:8} ${1:9:2}:${1:11:2}:${1:13:2}" +%s; }
iso_epoch() { date -u -d "$1" +%s; }
s3_keys() { # $1 = prefix → "Key<TAB>LastModified" lines, sorted by key
  aws s3api list-objects-v2 --bucket "$B" --prefix "$1" --query 'Contents[].[Key,LastModified]' --output text 2>/dev/null \
    | grep -v '^None$' | sort
}

prev_gtids() { # the Previous_gtids of a binlog file, as one GTID set ("" when empty)
  mysqlbinlog "$1" 2>/dev/null | awk '/Previous-GTIDs/{p=1;next} p&&/^# at /{exit} p{sub(/^# ?/,"");printf "%s",$0}' \
    | sed 's/\[empty\]//'
}

# ── Point-in-time restore (replica-0 of a new release, driven by the mysql container) ──
fail_restore() { log "ERROR restore: $*"; echo "$*" > "$R/failed"; }

restore_prepare() {
  local src=${RESTORE_FROM_PREFIX%/} loc locs target=0 name="" mkey mf start end best_end=-1
  [ -n "${RESTORE_TARGET_TIME:-}" ] && target=$(date -u -d "$RESTORE_TARGET_TIME" +%s)
  locs=$(aws s3api list-objects-v2 --bucket "$B" --prefix "$src/" --delimiter / --query 'CommonPrefixes[].Prefix' --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$' | sed "s#^$src/##; s#/\$##")
  if echo "$locs" | grep -qx "$LOC"; then loc=$LOC
  elif [ "$(echo "$locs" | grep -c .)" = 1 ]; then loc=$locs
  else fail_restore "no backups for location $LOC under s3://$B/$src/ (found: $(echo $locs))"; return 1; fi
  echo "$loc" > "$R/source-location"
  for mkey in $(s3_keys "$src/$loc/full/" | awk '{print $1}' | grep '/manifest.json$'); do
    mf=$(aws s3 cp "s3://$B/$mkey" - 2>/dev/null) || continue
    local n e
    n=$(echo "$mf" | jq -r .name); e=$(echo "$mf" | jq -r '.["end"]')
    [[ "$e" =~ ^[0-9]+$ ]] || continue   # an incomplete manifest is not a verified backup
    if [ "${RESTORE_BACKUP_NAME:-LATEST}" != LATEST ]; then
      [ "$n" = "$RESTORE_BACKUP_NAME" ] && { name=$n; echo "$mf" > "$R/manifest.json"; }
    elif { [ "$target" = 0 ] || [ "$e" -le "$target" ]; } && [ "$e" -gt "$best_end" ]; then
      best_end=$e; name=$n; echo "$mf" > "$R/manifest.json"
    fi
  done
  [ -n "$name" ] || { fail_restore "no verified full backup under s3://$B/$src/$loc/full/ matches backupName=${RESTORE_BACKUP_NAME:-LATEST} targetTime=${RESTORE_TARGET_TIME:-}"; return 1; }
  log "restore: full backup $name from s3://$B/$src/$loc/full/"
  rm -rf "$R/data"; mkdir -p "$R/data"
  aws s3 cp "s3://$B/$src/$loc/full/$name/backup.xbstream.zst" - | zstd -q -dc | xbstream -x -C "$R/data" --parallel=2
  local st=("${PIPESTATUS[@]}")
  [ "${st[*]}" = "0 0 0" ] || { fail_restore "download or extract of $name failed (status ${st[*]})"; return 1; }
  xtrabackup --prepare --target-dir="$R/data" --use-memory=256M > /tmp/xb-prepare.log 2>&1
  grep -q 'completed OK!' /tmp/xb-prepare.log || { tail -20 /tmp/xb-prepare.log; fail_restore "xtrabackup --prepare of $name failed"; return 1; }
  cp "$R/data/xtrabackup_binlog_info" "$R/binlog_info"
  chmod -R g+rwX "$R/data"
  touch "$R/prepared"
  log "restore: backup $name prepared"
}

restore_replay() {
  local src=${RESTORE_FROM_PREFIX%/} loc gtid start end target=0 rsock=$RUN/restore.sock
  loc=$(cat "$R/source-location")
  start=$(jq -r .start "$R/manifest.json"); end=$(jq -r '.["end"]' "$R/manifest.json")
  [ -n "${RESTORE_TARGET_TIME:-}" ] && target=$(date -u -d "$RESTORE_TARGET_TIME" +%s)
  gtid=$(cut -f3- "$R/binlog_info" | tr -d '\n ')
  log "restore: backup GTID set $gtid"
  q "RESET BINARY LOGS AND GTIDS" "$rsock" >/dev/null; q "SET GLOBAL gtid_purged='$gtid'" "$rsock" >/dev/null
  [ "$(q "SELECT GTID_SUBSET('$gtid', @@gtid_executed) AND GTID_SUBSET(@@gtid_executed, '$gtid')" "$rsock")" = 1 ] \
    || { fail_restore "cannot set gtid_purged on the restored server"; return 1; }
  # Pick ONE binlog stream: the freshest member stream that starts at or before the backup's end
  # and has not already shown a gap (streams with a gap are remembered across retries).
  local stream="" stream_last=0 u first last seen=0
  touch "$R/bad-streams"
  for u in $(aws s3api list-objects-v2 --bucket "$B" --prefix "$src/$loc/binlogs/" --delimiter / --query 'CommonPrefixes[].Prefix' --output text 2>/dev/null | tr '\t' '\n' | grep -v '^None$'); do
    seen=$((seen + 1))
    grep -qxF "$u" "$R/bad-streams" && continue
    first=$(s3_keys "$u" | head -1 | awk '{print $1}'); first=${first##*/}; first=${first%%-*}
    last=$(s3_keys "$u" | awk '{print $2}' | sort | tail -1)
    [ -n "$first" ] && [ -n "$last" ] || continue
    last=$(iso_epoch "$last")
    if [ "$first" -le "$end" ] && [ "$last" -gt "$stream_last" ]; then stream=$u; stream_last=$last; fi
  done
  if [ -z "$stream" ]; then
    # Binlogs exist but none is usable: never come up silently missing transactions.
    if [ "$target" != 0 ] || [ "$seen" -gt 0 ]; then fail_restore "no gap-free binlog stream under s3://$B/$src/$loc/binlogs/ covers the backup"; return 1; fi
    log "WARN restore: no binlogs were shipped; the restore stops at the full backup"
    touch "$R/replayed"; return 0
  fi
  if [ "$target" != 0 ] && [ "$stream_last" -lt "$target" ]; then
    fail_restore "binlogs under ${stream%/} end at $(date -u -d "@$stream_last" '+%F %T'), before targetTime; choose an earlier targetTime"; return 1
  fi
  log "restore: replaying binlogs from ${stream%/}"
  rm -rf "$R/binlogs"; mkdir -p "$R/binlogs"
  local files=() key lm fe f prev stop=()
  [ "$target" != 0 ] && stop=(--stop-datetime="$RESTORE_TARGET_TIME")
  while read -r key lm; do
    f=${key##*/}; fe=${f%%-*}
    [ "$(iso_epoch "$lm")" -ge $((start - 3600)) ] || continue
    [ "$target" != 0 ] && [ "$fe" -gt "$target" ] && continue
    aws s3 cp "s3://$B/$key" - 2>/dev/null | zstd -q -dc > "$R/binlogs/${f%.zst}" || { fail_restore "download of $key failed"; return 1; }
    files+=("$R/binlogs/${f%.zst}")
  done < <(s3_keys "$stream")
  # Replay file by file. Before each file, everything it says came before it (its Previous_gtids)
  # must already be applied; otherwise transactions are missing between the backup and this file.
  for f in "${files[@]}"; do
    prev=$(prev_gtids "$f")
    if [ "$(q "SELECT GTID_SUBSET('$prev', @@gtid_executed)" "$rsock")" != 1 ]; then
      echo "$stream" >> "$R/bad-streams"
      fail_restore "binlog gap before ${f##*/} in ${stream%/}: missing $(q "SELECT GTID_SUBTRACT('$prev', @@gtid_executed)" "$rsock" | tr -d '\n '); retrying with another stream"
      return 1
    fi
    TZ=UTC mysqlbinlog "${stop[@]}" "$f" | mysql --defaults-extra-file="$XBCNF" --socket="$rsock"
    local st=("${PIPESTATUS[@]}")
    [ "${st[*]}" = "0 0" ] || { fail_restore "binlog replay of ${f##*/} failed (status ${st[*]})"; return 1; }
  done
  log "restore: replayed ${#files[@]} binlog file(s); GTID set now $(q "SELECT @@gtid_executed" "$rsock" | tr -d '\n ')"
  rm -rf "$R/binlogs"
  touch "$R/replayed"
}

# ── Binlog shipping (every ONLINE member ships its own closed binlogs) ──
LAST_FLUSH=0 FLUSHED_AT=""
ship_binlogs() {
  local uuid now cur list f epoch key
  uuid=$(q "SELECT @@server_uuid")
  now=$(date +%s)
  cur=$(q "SHOW BINARY LOG STATUS" | awk '{print $1":"$2}')
  if [ $((now - LAST_FLUSH)) -ge "$BINLOG_FLUSH_SECONDS" ]; then
    if [ -n "$cur" ] && [ "$cur" != "$FLUSHED_AT" ]; then
      q "FLUSH BINARY LOGS" >/dev/null
      cur=$(q "SHOW BINARY LOG STATUS" | awk '{print $1":"$2}')
    fi
    FLUSHED_AT=$cur LAST_FLUSH=$now
  fi
  list=$(q "SHOW BINARY LOGS" | awk '{print $1}')
  touch "$STATE/shipped.list"
  for f in $(echo "$list" | sed '$d'); do
    [ -r "$D/$f" ] || { [ -e "$D/$f" ] && log "ERROR cannot read $D/$f (check the volume's group permissions)"; continue; }
    epoch=$(od -An -tu4 -j4 -N4 "$D/$f" | tr -d ' ')
    key="$P/$LOC/binlogs/$uuid/$epoch-$f.zst"
    grep -qx "$uuid/$epoch-$f" "$STATE/shipped.list" && continue
    if zstd -q -c "$D/$f" | aws s3 cp - "s3://$B/$key" --only-show-errors; then
      echo "$uuid/$epoch-$f" >> "$STATE/shipped.list"
      log "shipped binlog $f ($key)"
    else
      log "ERROR upload of binlog $f to s3://$B/$key failed"
      return
    fi
  done
  # A closed binlog still unshipped after 24 h is heading for a gap (local binlogs expire after 3 days).
  for f in $(echo "$list" | sed '$d'); do
    [ -e "$D/$f" ] || continue
    grep -q -- "-$f\$" "$STATE/shipped.list" && continue
    [ $((now - $(stat -c %Y "$D/$f"))) -gt 86400 ] && log "ERROR binlog $f not shipped for more than 24 h"
  done
  tail -n 5000 "$STATE/shipped.list" > "$STATE/shipped.tmp" && cat "$STATE/shipped.tmp" > "$STATE/shipped.list"
}

# ── Full backups (one designated member: the lowest ONLINE secondary, else a lone primary) ──
NEXT_CHECK=0
full_backup_if_due() {
  local now me first newest role
  now=$(date +%s)
  [ "$now" -ge "$NEXT_CHECK" ] || return 0
  NEXT_CHECK=$((now + 60))
  me=$(q "SELECT @@report_host")
  first=$(q "SELECT MEMBER_HOST FROM performance_schema.replication_group_members WHERE MEMBER_STATE='ONLINE' AND MEMBER_ROLE='SECONDARY' ORDER BY MEMBER_HOST LIMIT 1")
  role=$(q "SELECT MEMBER_ROLE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")
  if [ -n "$first" ]; then [ "$first" = "$me" ] || return 0; else [ "$role" = PRIMARY ] || return 0; fi
  newest=$(s3_keys "$P/$LOC/full/" | awk '{print $1}' | grep '/manifest.json$' | tail -1)
  if [ -n "$newest" ]; then
    newest=${newest%/manifest.json}; newest=${newest##*/}
    [ $((now - $(ts_epoch "$newest"))) -ge "$BACKUP_INTERVAL_SECONDS" ] || return 0
  fi
  local name start bytes key
  name=$(date -u +%Y%m%dT%H%M%SZ); start=$(date +%s)
  bytes=$(du -sb "$D" | cut -f1)
  key="$P/$LOC/full/$name"
  log "full backup $name starting ($bytes bytes of data)"
  rm -rf /tmp/xb /tmp/xbmeta; mkdir -p /tmp/xb /tmp/xbmeta
  xtrabackup --defaults-file="$XBCNF" --backup --stream=xbstream --socket="$SOCK" --datadir="$D" \
      --target-dir=/tmp/xb --extra-lsndir=/tmp/xbmeta --parallel=2 2>/tmp/xb.log \
    | zstd -q -T2 -c | aws s3 cp - "s3://$B/$key/backup.xbstream.zst" --expected-size "$bytes" --only-show-errors
  local st=("${PIPESTATUS[@]}")
  if [ "${st[*]}" != "0 0 0" ] || ! grep -q 'completed OK!' /tmp/xb.log; then
    tail -20 /tmp/xb.log
    log "ERROR full backup $name failed (status ${st[*]}); no manifest written"
    return 1
  fi
  local manifest
  manifest=$(jq -n --arg name "$name" --argjson start "$start" --argjson finish "$(date +%s)" \
        --arg uuid "$(q "SELECT @@server_uuid")" --arg host "$me" --arg server "$(q "SELECT VERSION()")" \
        --arg xb "$(xtrabackup --version 2>&1 | grep -o 'version [0-9.-]*' | head -1 | awk '{print $2}')" \
        --argjson bytes "$bytes" --arg binlog "$(grep '^binlog_pos' /tmp/xbmeta/xtrabackup_info | cut -d= -f2- | sed 's/^ //')" \
        '{"name":$name,"start":$start,"end":$finish,"server_uuid":$uuid,"member":$host,"server_version":$server,"xtrabackup_version":$xb,"data_bytes":$bytes,"binlog_pos":$binlog}')
  if [ -z "$manifest" ] || ! printf '%s\n' "$manifest" | aws s3 cp - "s3://$B/$key/manifest.json" --only-show-errors; then
    log "ERROR full backup $name: writing manifest.json failed; the backup is not counted"
    return 1
  fi
  log "full backup $name verified (s3://$B/$key/)"
}

log "started: bucket $B, prefix $P/$LOC, full backup every ${BACKUP_INTERVAL_SECONDS}s, binlogs every ${BINLOG_FLUSH_SECONDS}s"
while true; do
  if [ -f "$R/request" ] && [ ! -f "$R/prepared" ] && [ ! -f "$R/failed" ]; then restore_prepare
  elif [ -f "$R/server-up" ] && [ ! -f "$R/replayed" ] && [ ! -f "$R/failed" ]; then restore_replay
  elif [ "$(q "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid")" = ONLINE ]; then
    ship_binlogs
    full_backup_if_due
  fi
  sleep 10
done
