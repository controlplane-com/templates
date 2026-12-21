#!/usr/bin/env bash
# Orca recipe `destroy` for Control Plane sandboxes: deletes the workspace's dev sandbox and its home
# volume. "Not found" counts as already deleted only for the box create recorded; any other error fails,
# so an expired cpln login never counts as deleted.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
payload="$(cat)"
use_recorded "$payload"
if [ "$recorded" = 1 ]; then
  delete_box
  printf '{"ok":true}\n'; exit 0
fi
session="$(payload_get "$payload" '.recipeResult.userData.session')"
worker="$(payload_get "$payload" '.recipeResult.userData.worker')"
if [ -n "$session" ] && [ -n "$worker" ]; then
  # A workspace orca 1.1.0 made: a session on the release's worker.
  ORCA_CPLN_ORG="$(payload_get "$payload" '.recipeResult.userData.org')"
  ORCA_CPLN_SANDBOX_GVC="$(payload_get "$payload" '.recipeResult.userData.gvc')"
  path="/org/$ORCA_CPLN_ORG/gvc/$ORCA_CPLN_SANDBOX_GVC/workload/$worker/-sessions/$session"
  if out="$(cpln_rest delete "$path" 2>&1)" || not_found "$out"; then log "deleted session $session"; printf '{"ok":true}\n'; exit 0; fi
  printf '%s\n' "$out" >&2; die "could not delete session $session; delete it by hand: cpln rest delete $path"
fi
# create never returned a result (it failed, timed out or Orca quit): find the box by the instance tag
# create put on it.
instance="$(payload_get "$payload" '.instanceId')"; instance="${instance:-${ORCA_VM_INSTANCE_ID:-}}"
[ -n "$instance" ] || die "the lifecycle payload has neither a recorded sandbox nor an instance id"
[ -n "$ORCA_CPLN_ORG" ] || ORCA_CPLN_ORG="$(profile_org)"
[ -n "$ORCA_CPLN_ORG" ] || die "could not tell the org from your cpln profile; set ORCA_CPLN_ORG in ~/.config/orca-cpln/cpln.env"
if [ -z "$ORCA_CPLN_SANDBOX_GVC" ]; then
  ORCA_CPLN_SANDBOX_GVC="$(cpln_rest get "/org/$ORCA_CPLN_ORG/gvc/-sandbox" | jq -r '.name // empty')" || true
  [ -n "$ORCA_CPLN_SANDBOX_GVC" ] || die "could not read the sandbox GVC of org $ORCA_CPLN_ORG"
fi
list="$(cpln_retry cpln workload query --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" \
  --tag "orca.controlplane.com/instance=$(sha256_hex "$instance" | cut -c1-32)" -o json --color=false)" \
  || die "could not list the sandboxes in $ORCA_CPLN_SANDBOX_GVC"
names="$(printf '%s' "$list" | jq -r '.items[]?.name')"
[ -n "$names" ] || log "no sandbox in $ORCA_CPLN_SANDBOX_GVC belongs to this workspace; nothing to delete"
for box in $names; do delete_box; done
printf '{"ok":true}\n'
