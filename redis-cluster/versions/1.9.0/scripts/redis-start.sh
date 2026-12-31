#!/bin/bash

set -e
# No pathname expansion: $AUTH_PARAMS carries the password unquoted, so a * ? or [ in it
# must never be matched against files.
set -f

cp /usr/local/etc/redis/redis-default.conf /usr/local/etc/redis/redis.conf

# Password from a secret (redis.auth.fromSecret): the chart renders no requirepass into
# redis-default.conf, so it is written here, at start, from the secret-backed env var into
# the container-local copy. An inline redis.password is already in the copied config and is
# left alone. A config value is one unquoted token, so reject what would split or quote it.
if [ -n "$REDIS_PASSWORD" ] && ! grep -q '^requirepass ' /usr/local/etc/redis/redis.conf; then
    case "$REDIS_PASSWORD" in
        *[[:space:]]*|*\"*|*\'*)
            echo "FATAL: the Redis password must not contain spaces, line breaks or quotes" >&2
            exit 1
            ;;
    esac
    # redis-default.conf ends without a newline, so start on a fresh line.
    printf '\nrequirepass %s\nmasterauth %s\n' "$REDIS_PASSWORD" "$REDIS_PASSWORD" >> /usr/local/etc/redis/redis.conf
fi

# Find which member of the Stateful Set this pod is running
# e.g. "redis-cluster-0" -> "0"
PET_ORDINAL=$(echo "$POD_NAME" | rev | cut -d'-' -f 1 | rev)
WORKLOAD_NAME=$(echo $CPLN_WORKLOAD | sed 's|.*/workload/\([^/]*\)$|\1|')
NODE_LIST=""

echo "" >> /usr/local/etc/redis/redis.conf
# Redis 7.2.14+ requires cluster-announce-ip to be a real IP; announce the pod IP
# for the cluster bus and the stable replica DNS name for client redirects
MY_IP=$(hostname -i | awk '{print $1}')
echo "cluster-announce-ip $MY_IP" >> /usr/local/etc/redis/redis.conf
echo "cluster-announce-hostname $WORKLOAD_NAME-$PET_ORDINAL.$WORKLOAD_NAME" >> /usr/local/etc/redis/redis.conf
echo "cluster-preferred-endpoint-type hostname" >> /usr/local/etc/redis/redis.conf
# Redis 8.12 refuses to start a cluster node without TLS on the cluster bus unless
# `cluster-bus-port-protected-mode no` is set (FATAL CONFIG FILE ERROR). The bus has never
# been authenticated without TLS; the workload firewall (internalAccess) is what limits who
# reaches it. Servers that do not know the directive (Redis 7.x, Valkey) refuse it as a bad
# directive, so it is written only when the binary carries it.
if grep -qF cluster-bus-port-protected-mode "$(command -v redis-server)"; then
    echo "cluster-bus-port-protected-mode no" >> /usr/local/etc/redis/redis.conf
fi
# The server logs to the container's stdout (redis.conf has no `logfile`), so its own
# errors -- a bad directive, an unreadable AOF/RDB -- reach `cpln logs`. 1.8.2 and older sent
# them to /dev/null, so a node that could not start left no log line at all.
redis-server /usr/local/etc/redis/redis.conf &
REDIS_PID=$!
# The workload runs this script as PID 1 (`command: /bin/bash`, see workload.yaml), so the platform's
# SIGTERM lands here: pass it to the server, wait for its clean shutdown (AOF flushed), and
# EXIT. 1.8.2 and older ran under a `/bin/sh -c` parent that, as PID 1, ignored SIGTERM, so
# every stop waited out the 90 s grace period and ended in SIGKILL -- the ~2 min per node
# during which a restarting node's name stopped resolving while the cluster still saw it up.
# The `exit` matters as much: without it a trap that fires inside a loop returns into the loop.
trap 'echo "[redis-start] SIGTERM: stopping redis-server"; kill -TERM $REDIS_PID 2>/dev/null; wait $REDIS_PID; exit $?' TERM INT

# Auth parameters if password is set
AUTH_PARAMS=""
if [ ! -z "$REDIS_PASSWORD" ]; then
    AUTH_PARAMS="--no-auth-warning -a $REDIS_PASSWORD"
fi

# Wait for the server to answer, and exit with ITS status if it dies first, so the container
# restarts and the reason (the server's own lines just above) is the last thing in the log.
# `|| true` keeps `set -e` from killing the script silently on a refused ping.
while true; do
    response=$(redis-cli $AUTH_PARAMS -p "$CUSTOM_REDIS_PORT" ping 2>&1) || true
    if [[ "$response" == *"PONG"* ]]; then
        echo "Redis node is HEALTHY"
        break
    fi
    if ! kill -0 "$REDIS_PID" 2>/dev/null; then
        rc=0
        wait "$REDIS_PID" || rc=$?
        echo "[redis-start] FATAL: redis-server exited with status $rc before accepting connections; its error is in the lines above" >&2
        exit $(( rc == 0 ? 1 : rc ))
    fi
    echo "Waiting for Redis node to become healthy (${response:-no reply})"
    sleep 1
done

# Construct NODE_LIST
for (( i=0; i<CUSTOM_NUM_NODES; i++ )); do
    NODE_LIST+="$WORKLOAD_NAME-$i.$WORKLOAD_NAME:$CUSTOM_REDIS_PORT "
done

# Trim the trailing space
NODE_LIST=$(echo $NODE_LIST | sed 's/ $//')

# Cluster init. Only a node that has never been part of a cluster has anything to wait for:
# a restarted node reloads nodes.conf and rejoins over the cluster bus by itself (peer IPs,
# not DNS names), and only node 0 ever runs `--cluster create`. 1.8.2 and older sent EVERY
# node whose cluster_state was not yet `ok` (common right after a restart) into the peer-ping
# loop below; nodes other than 0 never left it, so their script never reached `wait` and a
# SIGTERM was serviced only between loop iterations.
known_nodes=$(redis-cli $AUTH_PARAMS -p "$CUSTOM_REDIS_PORT" cluster info | grep "cluster_known_nodes" | cut -d':' -f2 | tr -d '\r') || true
cluster_status=$(redis-cli $AUTH_PARAMS -p "$CUSTOM_REDIS_PORT" cluster info | grep "cluster_state" | cut -d':' -f2 | tr -d '\r') || true

if [[ "$cluster_status" == "ok" ]]; then
    echo "Redis cluster is HEALTHY"
    cluster_status=$(redis-cli $AUTH_PARAMS -p "$CUSTOM_REDIS_PORT" cluster info)
    echo "$cluster_status"
elif [[ "${known_nodes:-1}" -gt 1 ]]; then
    echo "[redis-start] node knows ${known_nodes} cluster nodes (cluster_state ${cluster_status:-unknown}); rejoining over the cluster bus"
elif [[ $PET_ORDINAL != 0 ]]; then
    echo "[redis-start] new node; node 0 creates the cluster once all ${CUSTOM_NUM_NODES} nodes answer"
else
    while true; do
        all_nodes_healthy=true
        for (( i=0; i<CUSTOM_NUM_NODES; i++ )); do
            # Attempt to ping the current Redis node
            response=$(redis-cli $AUTH_PARAMS -h "$WORKLOAD_NAME-$i.$WORKLOAD_NAME" -p $CUSTOM_REDIS_PORT ping 2>&1) || true
            # Check if the response is "PONG"
            if [[ "$response" == *"PONG"* ]]; then
                echo "Node $i is HEALTHY. Received PONG."
            else
                echo "Node $i did not respond with PONG. Restarting check from the first node..."
                all_nodes_healthy=false
                break
            fi
        done

        # This is node 0 of a new cluster: once all nodes answer, create it.
        if [[ "$all_nodes_healthy" == true ]]; then
            cluster_status=$(redis-cli $AUTH_PARAMS -p "$CUSTOM_REDIS_PORT" cluster info | grep "cluster_state" | cut -d':' -f2 | tr -d '\r') || true
            if [ "$cluster_status" = "ok" ]; then
                echo "All nodes are healthy and cluster status is OK."
                break
            else
                echo "Creating Cluster"
                # `--cluster create` RE-RESOLVES every peer hostname, and a name
                # that answered the ping loop moments earlier can briefly stop
                # resolving ("Invalid IP address or hostname specified"). Under
                # `set -e` that killed the container, so one transient DNS blip
                # cost a full restart -- measured at 7 restarts and ~20 minutes to
                # converge on a default install, with cluster_state:fail visible
                # throughout. Retry in-process instead.
                #
                # Bounded, and still exits non-zero when exhausted: a real
                # misconfiguration must stay loud. Only the transient case is
                # absorbed. `if` is deliberate -- `cmd && break` would make the
                # && list's non-zero status trip `set -e` on a failed attempt.
                create_attempts=0
                cluster_created=false
                while [ "$create_attempts" -lt 12 ]; do
                    if [ ! -z "$REDIS_PASSWORD" ]; then
                        if redis-cli $AUTH_PARAMS -p "$CUSTOM_REDIS_PORT" --cluster create $NODE_LIST --cluster-replicas 1 --cluster-yes; then
                            cluster_created=true
                            break
                        fi
                    else
                        if redis-cli -p "$CUSTOM_REDIS_PORT" --cluster create $NODE_LIST --cluster-replicas 1 --cluster-yes; then
                            cluster_created=true
                            break
                        fi
                    fi
                    create_attempts=$((create_attempts + 1))
                    echo "cluster create failed (attempt $create_attempts/12) - retrying in 5s"
                    sleep 5
                done
                if [ "$cluster_created" != true ]; then
                    echo "FATAL: cluster create did not succeed after 12 attempts" >&2
                    exit 1
                fi
                break
            fi   
        fi

        # Short delay before restarting loop
        sleep 5
    done
fi

# Exit with the server's status, so a crashed server restarts the container.
rc=0
wait "$REDIS_PID" || rc=$?
echo "[redis-start] redis-server exited with status $rc" >&2
exit $rc
