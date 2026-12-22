#!/bin/bash
# mysql-highly-available retention cleanup (cron). Deletes verified full backups older than KEEP_DAYS,
# always keeping the newest verified one, then the binlogs no kept backup needs. Unverified backups
# (no manifest, or an empty one) are never touched. DRY_RUN=true only logs what it would delete.
set -u
log() { echo "[mysql-ha-cleanup] $(date -u '+%Y-%m-%dT%H:%M:%SZ') $*"; }

B=$BACKUP_BUCKET
P=${BACKUP_PREFIX%/}
export HOME=/tmp AWS_DEFAULT_REGION=$AWS_REGION
if [ -n "${ASSUME_ROLE_ARN:-}" ]; then
  mkdir -p /tmp/aws
  printf '[default]\nregion = %s\n\n[profile target]\nrole_arn = %s\ncredential_source = Ec2InstanceMetadata\nrole_session_name = mysql-ha-cleanup-%s\nregion = %s\n' \
    "$AWS_REGION" "$ASSUME_ROLE_ARN" "${MYSQL_HA_RELEASE:-release}" "$AWS_REGION" > /tmp/aws/config
  export AWS_CONFIG_FILE=/tmp/aws/config AWS_PROFILE=target
fi

ts_epoch() { date -u -d "${1:0:8} ${1:9:2}:${1:11:2}:${1:13:2}" +%s; }
s3_keys() { # "Key<TAB>LastModified<TAB>Size" lines
  aws s3api list-objects-v2 --bucket "$B" --prefix "$1" --query 'Contents[].[Key,LastModified,Size]' --output text \
    | grep -v '^None$' | sort
}
# Deletions are collected, then removed 1000 keys per request (one request per object is far too
# slow for a day of binlogs from every member).
: > /tmp/delete.list
del() {
  if [ "$DRY_RUN" = "true" ]; then log "WOULD DELETE s3://$B/$1"; else echo "$1" >> /tmp/delete.list; fi
}
flush_deletes() {
  [ -s /tmp/delete.list ] || return 0
  split -l 1000 /tmp/delete.list /tmp/delete.part.
  local f n out
  for f in /tmp/delete.part.*; do
    n=$(wc -l < "$f"); out=""
    if jq -R '{Key: .}' "$f" | jq -s '{Objects: ., Quiet: true}' > /tmp/delete.json \
       && out=$(aws s3api delete-objects --bucket "$B" --delete file:///tmp/delete.json --output json) \
       && [ "$(echo "${out:-{\}}" | jq '.Errors // [] | length')" = 0 ]; then
      log "deleted $n object(s)"
    else
      log "ERROR deleting a batch of $n object(s): $(echo "${out:-}" | jq -c '.Errors[0]' 2>/dev/null)"; rc=1
    fi
  done
  rm -f /tmp/delete.part.* /tmp/delete.json
}

now=$(date +%s)
keep_from=$((now - KEEP_DAYS * 86400))
listing=$(s3_keys "$P/") || { log "ERROR cannot list s3://$B/$P/"; exit 1; }
# A backup is verified when its manifest exists and is not empty (the manifest is written last).
verified=$(echo "$listing" | awk '$3 > 0 {print $1}' | grep '/full/.*/manifest.json$')
locs=$(echo "$verified" | sed "s#^$P/##; s#/full/.*##" | sort -u)
[ -n "$locs" ] || { log "ERROR no verified backup under s3://$B/$P/; deleting nothing"; exit 1; }
rc=0
for loc in $locs; do
  names=$(echo "$verified" | grep "^$P/$loc/full/.*/manifest.json$" | sed 's#/manifest.json$##; s#.*/##' | sort)
  newest=$(echo "$names" | tail -1)
  if [ $((now - $(ts_epoch "$newest"))) -gt $((MAX_AGE_HOURS * 3600)) ]; then
    log "ERROR newest verified backup in $loc ($newest) is older than ${MAX_AGE_HOURS}h; deleting nothing there"
    rc=1; continue
  fi
  oldest_kept=$newest
  for n in $names; do
    if [ "$n" != "$newest" ] && [ "$(ts_epoch "$n")" -lt "$keep_from" ]; then
      for k in $(echo "$listing" | awk '{print $1}' | grep "^$P/$loc/full/$n/"); do del "$k"; done
    elif [ "$(ts_epoch "$n")" -lt "$(ts_epoch "$oldest_kept")" ]; then
      oldest_kept=$n
    fi
  done
  # Binlogs uploaded before the oldest kept backup (less the restore's one-hour margin) are not needed.
  cut=$(( $(ts_epoch "$oldest_kept") - 3600 ))
  echo "$listing" | grep "^$P/$loc/binlogs/" | while read -r k lm _; do
    [ "$(date -u -d "$lm" +%s)" -lt "$cut" ] && del "$k"
  done
  log "$loc: keeping backups from $oldest_kept on (newest $newest)"
done
flush_deletes
exit $rc
