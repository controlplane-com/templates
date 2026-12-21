#!/usr/bin/env bash
# Orca recipe `resume` for Control Plane sandboxes: wakes the worker, starts orca serve in the
# workspace's session again, extends the session's deadline and prints fresh recipe JSON.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
payload="$(cat)"
session="$(payload_get "$payload" '.recipeResult.userData.session')"
project_root="$(payload_get "$payload" '.recipeResult.projectRoot')"
[ -n "$session" ] && [ -n "$project_root" ] || die "no recipeResult.userData.session or projectRoot in the lifecycle payload"
use_recorded "$payload"
rc=0; current="$(session_json "$session")" || rc=$?
[ "$rc" != 3 ] || die "session $session no longer exists (it expired or was deleted); delete this workspace in Orca and create a new one"
[ "$rc" = 0 ] || exit 1
pairing_address="$(pairing_address_for "$current")" || die "session $session has no preview URL for port $orca_port"
case "$ORCA_CPLN_TIMEOUT_HOURS" in ''|*[!0-9]*) die "ORCA_CPLN_TIMEOUT_HOURS must be a whole number of hours" ;; esac
if [ "$ORCA_CPLN_TIMEOUT_HOURS" -gt 0 ] && [ "$ORCA_CPLN_TIMEOUT_HOURS" -le 168 ]; then
  jq -n --argjson t "$(( ORCA_CPLN_TIMEOUT_HOURS * 3600 ))" '{timeoutSeconds: $t}' \
    | cpln_rest patch "$(sessions_path)/$session" --file - >/dev/null \
    || log "could not extend the deadline of session $session; it keeps its old one"
fi
# A serve that is still running (resume after a failed suspend) is stopped first: one server per profile.
run_remote "$session" "1000:1000" 25 "$remote_stop" >&2 || die "could not stop the running orca serve in session $session"
serve_env="$(jq -n --arg root "$project_root" --arg addr "$pairing_address" '{PROJECT_ROOT: $root, PAIRING_ADDRESS: $addr}')"
run_step "$session" "1000:1000" serve 180 "$remote_serve" "$serve_env"
recipe_json="$(run_remote "$session" "1000:1000" 10 'cat "$HOME/.orca-recipe.json"')" || die "could not read the recipe JSON from session $session"
emit_result "$recipe_json" "$session"
