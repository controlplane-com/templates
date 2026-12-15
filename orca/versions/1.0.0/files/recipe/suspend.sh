#!/usr/bin/env bash
# Orca recipe `suspend` for Control Plane sandboxes: stops orca serve in the workspace's session, so
# the session goes idle and the worker sleeps once every workspace on it is idle. The session, its
# files and the pairing identity stay.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
payload="$(cat)"
session="$(payload_get "$payload" '.recipeResult.userData.session')"
[ -n "$session" ] || die "no recipeResult.userData.session in the lifecycle payload"
use_recorded "$payload"
rc=0; session_json "$session" > /dev/null || rc=$?
[ "$rc" != 3 ] || die "session $session no longer exists (it expired or was deleted); delete this workspace in Orca"
[ "$rc" = 0 ] || exit 1
run_remote "$session" "1000:1000" 25 "$remote_stop" >&2 || die "could not stop orca serve in session $session"
log "stopped orca serve in session $session; the worker sleeps once every workspace on it is idle"
printf '{"ok":true}\n'
