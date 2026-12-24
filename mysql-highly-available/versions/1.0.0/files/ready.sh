#!/bin/bash
# Readiness: ONLINE in the group, or "ready anyway" while the group forms, a member joins or a restore runs
# (a not-ready replica is unreachable, and peers must reach it to form or recover the group).
if [ -f /tmp/mysql-ha-guard ]; then head -n 3 /tmp/mysql-ha-guard; exit 1; fi
[ -f /tmp/mysql-ha-ready-anyway ] && exit 0
[ -f /tmp/mysql-ha-restoring ] && exit 0
s=$(mysql --socket=/var/run/mysqld/mysqld.sock -u ha_local -N -B -e "SELECT MEMBER_STATE FROM performance_schema.replication_group_members WHERE MEMBER_ID=@@server_uuid" 2>/dev/null)
[ "$s" = ONLINE ]
