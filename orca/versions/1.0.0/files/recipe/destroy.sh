#!/usr/bin/env bash
# Orca recipe `destroy` for Control Plane sandboxes: deletes the workspace's session and everything in
# it. Succeeds when the session is already gone; fails on any other error (an expired cpln login never
# counts as deleted).
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
payload="$(cat)"
session="$(payload_get "$payload" '.recipeResult.userData.session')"
if [ -n "$session" ]; then
  delete_session "$session"
else
  # create never returned a result (it failed, timed out or Orca quit): find the session by the
  # instance id create stored in its metadata.
  instance="$(payload_get "$payload" '.instanceId')"; instance="${instance:-${ORCA_VM_INSTANCE_ID:-}}"
  [ -n "$instance" ] || die "the lifecycle payload has neither a session nor an instance id"
  list="$(cpln_rest get "$(sessions_path)?metadata.instance=$instance")" || die "could not list the sessions on worker $ORCA_CPLN_WORKER"
  names="$(printf '%s' "$list" | jq -r --arg i "$instance" '(.sessions // .items // (if type == "array" then . else [] end))[] | select((.metadata.instance // "") == $i) | .name')"
  if [ -z "$names" ]; then log "no session belongs to this workspace; nothing to delete"; fi
  for s in $names; do delete_session "$s"; done
fi
printf '{"ok":true}\n'
