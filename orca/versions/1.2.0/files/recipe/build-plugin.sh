#!/usr/bin/env bash
# Builds the Control Plane Orca plugin (../../plugin) from the recipe scripts in this folder: each
# phase becomes one `bash -c` command with lib.sh inlined, so the plugin needs no files on disk and
# no copy in your repository. Run it after changing any script here;
# `build-plugin.sh --check` fails when the plugin is stale.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$here/../../plugin/recipes/controlplane.json"
check=0; [ "${1:-}" = --check ] && check=1   # --check: fail when the committed plugin differs from the scripts
version="$(sed -n 's/^version: *//p' "$here/../../Chart.yaml" | tr -d '"')"

# phase_command <phase>: the phase script with lib.sh in place of its `. lib.sh` line, without
# comment and blank lines (Orca caps each command at 32 KiB), as one single-quoted bash -c command
# (POSIX sh runs it; each ' becomes '\'').
phase_command() {
  local body
  body="$(awk -v lib="$here/lib.sh" '
    NR == 1 && /^#!/ { next }
    /^\. "\$\(dirname "\$0"\)\/lib\.sh"$/ { while ((getline l < lib) > 0) print l; close(lib); next }
    { print }' "$here/$1.sh" \
    | sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d')"   # comments and blank lines cost bytes, not behaviour
  grep -q '^load_settings$' <<<"$body" || { echo "build-plugin: lib.sh was not inlined into $1.sh" >&2; exit 1; }
  printf "bash -c '%s' controlplane-%s" "$(printf '%s' "$body" | sed "s/'/'\\\\''/g")" "$1"
}

create="$(phase_command create)"; suspend="$(phase_command suspend)"
resume="$(phase_command resume)"; destroy="$(phase_command destroy)"
for c in "$create" "$suspend" "$resume" "$destroy"; do
  [ "$(printf '%s' "$c" | wc -c)" -le 32768 ] || { echo "build-plugin: a phase command is over Orca's 32 KiB limit" >&2; exit 1; }
done
jq -n --arg c "$create" --arg s "$suspend" --arg r "$resume" --arg d "$destroy" --arg v "$version" '{
  schemaVersion: 1,
  id: "controlplane",
  name: "Control Plane sandbox",
  description: ("Runs each workspace in its own Control Plane dev sandbox, with a home volume kept until the workspace is deleted (orca template " + $v + "). Uses your cpln CLI login."),
  create: $c, suspend: $s, resume: $r, destroy: $d
}' > "$out.new"
if [ "$check" = 1 ]; then
  if cmp -s "$out.new" "$out"; then rm -f "$out.new"; echo "plugin is current"; exit 0; fi
  rm -f "$out.new"; echo "build-plugin: $out is stale; run build-plugin.sh and commit it" >&2; exit 1
fi
mv "$out.new" "$out"
echo "wrote $out"
