#!/usr/bin/env bash
# Orca recipe `resume` for Control Plane sandboxes: starts the workspace's dev sandbox again, starts
# orca serve in it and prints fresh recipe JSON. It also brings back a box that restarted on its own.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
payload="$(cat)"
project_root="$(payload_get "$payload" '.recipeResult.projectRoot')"
[ -n "$project_root" ] || die "no recipeResult.projectRoot in the lifecycle payload"
use_recorded "$payload"
[ "$recorded" = 1 ] || die "this workspace has no recorded sandbox (orca 1.1.0 made it, or its create failed); delete it in Orca and create a new one"
rc=0; current="$(box_json)" || rc=$?
[ "$rc" != 3 ] || die "sandbox $box no longer exists; delete this workspace in Orca and create a new one"
[ "$rc" = 0 ] || exit 1
if [ "$(printf '%s' "$current" | jq -r '.spec.defaultOptions.suspend // false')" = true ]; then
  out="$(cpln sandbox dev start "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" 2>&1)" || { printf '%s\n' "$out" >&2; die "could not start sandbox $box"; }
  log "started sandbox $box"
fi
wait_ready 600 || die "sandbox $box did not become ready within 10 minutes"
start_serve "$project_root" "$(payload_get "$payload" '.recipeResult.userData.pairingAddress')"
