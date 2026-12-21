#!/usr/bin/env bash
# Orca recipe `suspend` for Control Plane sandboxes: stops the workspace's dev sandbox. Its home volume
# (the repository, Orca and the agents' logins) stays; a stopped box costs nothing but the volume.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"
payload="$(cat)"
use_recorded "$payload"
[ "$recorded" = 1 ] || die "this workspace has no recorded sandbox (orca 1.1.0 made it, or its create failed); delete it in Orca and create a new one"
rc=0; box_json > /dev/null || rc=$?
[ "$rc" != 3 ] || die "sandbox $box no longer exists; delete this workspace in Orca"
[ "$rc" = 0 ] || exit 1
out="$(cpln sandbox dev stop "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" 2>&1)" || { printf '%s\n' "$out" >&2; die "could not stop sandbox $box"; }
log "stopped sandbox $box; its home volume is kept"
printf '{"ok":true}\n'
