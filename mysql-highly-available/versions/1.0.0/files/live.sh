#!/bin/bash
# Liveness: the server answers on its socket. Held, starting and restoring members pass.
[ -f /tmp/mysql-ha-guard ] && exit 0
[ -f /tmp/mysql-ha-starting ] && exit 0
[ -f /tmp/mysql-ha-restoring ] && exit 0
mysqladmin --socket=/var/run/mysqld/mysqld.sock -u ha_local ping >/dev/null 2>&1
