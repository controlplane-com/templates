# shellcheck shell=bash
# Orca per-workspace recipe for Control Plane sandboxes (orca template 1.2.0): shared helpers.
#
# Orca runs every phase on your computer, from the repository's root, with your own `cpln` login.
# Each workspace gets its own Control Plane dev sandbox: a box with a home volume that keeps the
# repository, Orca and the agents' logins until the workspace is deleted. The box runs its own
# `orca-ide serve`, and Orca pairs with it through the box's endpoint.
# Every phase keeps stdout for its one JSON result; progress and errors go to stderr.
#
# Needs on this computer: bash, git, jq and cpln CLI 3.20.0 or later (for `cpln sandbox dev`).

log() { printf '[controlplane] %s\n' "$*" >&2; }
# fd 3 keeps the phase's own stderr, so a note logged inside $(... 2>&1) still reaches Orca's output.
exec 3>&2
die() { printf '[controlplane] error: %s\n' "$*" >&2; exit 1; }

# The folder of these scripts when they run from a repository (scripts/orca-cpln/); empty when the
# Control Plane Orca plugin runs them inline.
recipe_dir=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  recipe_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# Settings are optional: with none, the recipe finds the org, sandbox GVC and the orca template's
# workspace identity itself (see require_target). A variable already set in Orca's environment wins over
# a settings file. The file, KEY=value lines of which only ORCA_CPLN_* keys are read, is the first that
# exists of ORCA_CPLN_ENV_FILE, cpln.env beside the scripts, and ~/.config/orca-cpln/cpln.env. Its path
# is kept in settings_file. ORCA_CPLN_GIT_TOKEN (optional) is a Git token create hands to each workspace,
# so agents can pull and push: a GitHub fine-grained token with Contents read/write on the repositories.
settings_file=""
load_settings() {
  local f="" c line key value preset
  if [ -n "${ORCA_CPLN_ENV_FILE:-}" ]; then
    [ -r "$ORCA_CPLN_ENV_FILE" ] || die "ORCA_CPLN_ENV_FILE is set, but $ORCA_CPLN_ENV_FILE cannot be read"
    f="$ORCA_CPLN_ENV_FILE"
  else
    for c in ${recipe_dir:+"$recipe_dir/cpln.env"} "${XDG_CONFIG_HOME:-$HOME/.config}/orca-cpln/cpln.env"; do
      if [ -r "$c" ]; then f="$c"; break; fi
    done
  fi
  [ -n "$f" ] || return 0
  settings_file="$f"
  # Orca's environment wins over the file; within the file a later line wins, so an appended line
  # (a new token) takes effect, and an empty value keeps the default.
  preset=" $(env | sed -n 's/^\(ORCA_CPLN_[A-Z0-9_]*\)=.*/\1/p' | tr '\n' ' ') "
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"; value="${line#*=}"
    key="${key//[[:space:]]/}"
    [[ "$key" =~ ^ORCA_CPLN_[A-Z0-9_]+$ ]] || continue
    value="${value%%[[:space:]]#*}"                 # an inline comment
    value="${value%"${value##*[![:space:]]}"}"      # trailing spaces
    value="${value%\"}"; value="${value#\"}"; value="${value%\'}"; value="${value#\'}"
    case "$preset" in *" $key "*) continue ;; esac
    [ -n "$value" ] && export "$key=$value"
  done < "$f"
}
load_settings
ORCA_CPLN_ORG="${ORCA_CPLN_ORG:-}"
ORCA_CPLN_SANDBOX_GVC="${ORCA_CPLN_SANDBOX_GVC:-}"
ORCA_CPLN_IDENTITY="${ORCA_CPLN_IDENTITY:-}"
ORCA_CPLN_CPU="${ORCA_CPLN_CPU:-}"
ORCA_CPLN_MEMORY="${ORCA_CPLN_MEMORY:-}"
ORCA_CPLN_DISK_GB="${ORCA_CPLN_DISK_GB:-}"
ORCA_CPLN_ORCA_VERSION="${ORCA_CPLN_ORCA_VERSION:-}"
ORCA_CPLN_PROFILE="${ORCA_CPLN_PROFILE:-}"
ORCA_CPLN_GIT_TOKEN="${ORCA_CPLN_GIT_TOKEN:-}"
# The cpln profile every phase uses: ORCA_CPLN_PROFILE, else CPLN_PROFILE from Orca's environment,
# else the CLI's default profile.
if [ -n "$ORCA_CPLN_PROFILE" ]; then export CPLN_PROFILE="$ORCA_CPLN_PROFILE"; fi

command -v cpln >/dev/null 2>&1 || die "the cpln CLI is not on PATH (npm install -g @controlplane/cli, then cpln login)"
command -v jq >/dev/null 2>&1 || die "jq is not on PATH; the recipe uses it to read and write JSON"

# profile_org: the org of the cpln profile in use (CPLN_PROFILE, else the CLI's default profile).
profile_org() {
  local name="${CPLN_PROFILE:-}"
  if [ -z "$name" ]; then
    # The default profile is the row marked * in the DEFAULT column of `cpln profile get`.
    name="$(cpln profile get -o text --color=false 2>/dev/null \
      | awk -F'|' 'NR > 2 { gsub(/ /, "", $2); gsub(/ /, "", $4); if ($4 == "*") { print $2; exit } }')"
  fi
  [ -n "$name" ] || return 0
  cpln profile get "$name" -o json --color=false 2>/dev/null | jq -r 'if type == "array" then .[0] else . end | .context.org // empty'
}

# The tag the orca template puts on its workspace identity, and the tags beside it that size each box.
defaults_tag=orca.controlplane.com/workspace-defaults

# require_target: the org, the sandbox GVC, the identity the boxes run as and their size. Each one not
# set in the environment or a settings file is found: the org from the cpln profile, the sandbox GVC from
# the org, and the identity (with the size in its tags) as the only one in that GVC the orca template
# tagged for its workspaces.
require_target() {
  local out names count tags
  if [ -z "$ORCA_CPLN_ORG" ]; then
    ORCA_CPLN_ORG="$(profile_org)"
    [ -n "$ORCA_CPLN_ORG" ] || die "could not tell the org from your cpln profile; set ORCA_CPLN_PROFILE or ORCA_CPLN_ORG in ~/.config/orca-cpln/cpln.env"
  fi
  if [ -z "$ORCA_CPLN_SANDBOX_GVC" ]; then
    out="$(cpln_rest get "/org/$ORCA_CPLN_ORG/gvc/-sandbox" 2>&1)" \
      || die "could not read the sandbox GVC of org $ORCA_CPLN_ORG (is cpln logged in to it, and are sandboxes enabled?): $out"
    ORCA_CPLN_SANDBOX_GVC="$(printf '%s' "$out" | jq -r '.name // empty')"
    [ -n "$ORCA_CPLN_SANDBOX_GVC" ] || die "org $ORCA_CPLN_ORG returned no sandbox GVC"
  fi
  out="$(cpln_retry cpln identity query --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" \
      --tag "$defaults_tag=true" -o json --color=false 2>&1)" \
    || die "could not list the identities in GVC $ORCA_CPLN_SANDBOX_GVC of org $ORCA_CPLN_ORG: $out"
  if [ -n "$ORCA_CPLN_IDENTITY" ]; then
    tags="$(printf '%s' "$out" | jq -c --arg n "$ORCA_CPLN_IDENTITY" '[.items[]? | select(.name == $n)] | first | .tags // {}')"
  else
    names="$(printf '%s' "$out" | jq -r '[.items[]?.name] | sort | .[]')"
    count="$(printf '%s' "$names" | grep -c . || true)"
    case "$count" in
      1) ORCA_CPLN_IDENTITY="$names" ;;
      0)
        # An orca 1.1.0 release has a worker instead of the identity.
        if cpln_retry cpln workload query --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" \
            --tag orca.controlplane.com/workspace-worker=true -o json --color=false 2>/dev/null | jq -e '.items | length > 0' >/dev/null 2>&1; then
          die "the orca release in GVC $ORCA_CPLN_SANDBOX_GVC is 1.1.0; this plugin needs orca 1.2.0 or later: upgrade the release (README, \"Upgrading from 1.1.0\")"
        fi
        die "no orca workspace identity in GVC $ORCA_CPLN_SANDBOX_GVC of org $ORCA_CPLN_ORG: install the orca template (1.2.0 or later) with workspaceSandbox.enabled=true, or set ORCA_CPLN_ORG / ORCA_CPLN_PROFILE for the right org" ;;
      *) die "several orca workspace identities in GVC $ORCA_CPLN_SANDBOX_GVC ($(printf '%s' "$names" | tr '\n' ' ')); pick one with ORCA_CPLN_IDENTITY in ~/.config/orca-cpln/cpln.env" ;;
    esac
    tags="$(printf '%s' "$out" | jq -c --arg n "$ORCA_CPLN_IDENTITY" '[.items[]? | select(.name == $n)] | first | .tags // {}')"
  fi
  # The boxes run as the identity the template names in run-as (workspaceSandbox.identity), else this one.
  run_as="$(printf '%s' "$tags" | jq -r '.["orca.controlplane.com/run-as"] // empty')"
  run_as="${run_as:-$ORCA_CPLN_IDENTITY}"
  ORCA_CPLN_CPU="${ORCA_CPLN_CPU:-$(printf '%s' "$tags" | jq -r '.["orca.controlplane.com/cpu"] // "2"')}"
  ORCA_CPLN_MEMORY="${ORCA_CPLN_MEMORY:-$(printf '%s' "$tags" | jq -r '.["orca.controlplane.com/memory"] // "4Gi"')}"
  ORCA_CPLN_DISK_GB="${ORCA_CPLN_DISK_GB:-$(printf '%s' "$tags" | jq -r '.["orca.controlplane.com/disk-gb"] // "10"')}"
  log "workspaces run as identity $run_as in GVC $ORCA_CPLN_SANDBOX_GVC of org $ORCA_CPLN_ORG"
}

# use_recorded <payload>: suspend, resume and destroy act on the org, GVC and box that create recorded
# in userData, so a later edit of cpln.env cannot point them at another box. recorded=1 marks the
# recorded path: only there does "not found" mean the box is gone.
recorded=0; box=""
use_recorded() {
  local org gvc b
  org="$(payload_get "$1" '.recipeResult.userData.org')"
  gvc="$(payload_get "$1" '.recipeResult.userData.gvc')"
  b="$(payload_get "$1" '.recipeResult.userData.box')"
  if [ -n "$org" ] && [ -n "$gvc" ] && [ -n "$b" ]; then
    ORCA_CPLN_ORG="$org"; ORCA_CPLN_SANDBOX_GVC="$gvc"; box="$b"; recorded=1
  fi
}

# Orca's server listens on 6768 in the box, as the box's user devuser (uid 1000).
orca_port=6768
remote_home=/home/devuser
remote_path="$remote_home/.local/bin:$remote_home/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# The Orca release the orca template pins, and the checksums of the releases this recipe knows.
default_orca_version=1.4.310
known_sha256() {
  case "$1" in
    1.4.310) echo 3625836afe41d7b28acff6ef5610261963e7de4613a8aeec3dba2ed6f87668ff ;;
  esac
}

# cpln_rest <verb> <path> [args...]: the API answer on stdout; non-zero with the CLI's error on stderr.
cpln_rest() {
  local verb="$1" path="$2"; shift 2
  if [ "$verb" = get ]; then
    cpln_retry cpln rest "$verb" "$path" -o json --color=false "$@"
  else
    cpln rest "$verb" "$path" -o json --color=false "$@"
  fi
}

# transient <cli output>: the API timed out or the connection failed, so a read is worth repeating.
transient() {
  case "$1" in *ECONNABORTED*|*ECONNRESET*|*ETIMEDOUT*|*"timeout of"*|*"socket hang up"*|*" 502"*|*" 503"*|*" 504"*|*" 507"*|*"exceeded request buffer"*) return 0 ;; esac
  return 1
}

# cpln_retry <command...>: runs a read-only cpln command, up to 3 tries when the API times out.
cpln_retry() {
  local out err errf try=1
  errf="$(mktemp "${TMPDIR:-/tmp}/orca-cpln-err.XXXXXX")"
  while :; do
    if out="$("$@" 2>"$errf")"; then rm -f "$errf"; printf '%s' "$out"; return 0; fi
    err="$(cat "$errf")"; [ -n "$err" ] || err="$out"   # the error is on stderr; stdout only on success
    if [ "$try" -ge 3 ] || ! transient "$err"; then rm -f "$errf"; printf '%s\n' "$err" >&2; return 1; fi
    log "the Control Plane API timed out; trying again ($try of 2)" 2>&3
    try=$((try + 1)); sleep 3
  done
}

# not_found <cli output>: the API answered that the resource does not exist.
not_found() { case "$1" in *404*|*"not found"*|*"Not Found"*|*"NotFound"*) return 0 ;; esac; return 1; }

# sanitize <text>: lowercase letters, digits and dashes.
sanitize() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-//; s/-$//'; }

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$1" | sha256sum | cut -c1-64
  else printf '%s' "$1" | shasum -a 256 | cut -c1-64; fi
}

# box_name_for <instance id> <repository name>: orca-<repository>-<10 hex of the instance id>.
box_name_for() {
  local repo
  repo="$(sanitize "$2" | cut -c1-24 | sed -E 's/-+$//')"
  printf 'orca-%s%s' "${repo:+$repo-}" "$(sha256_hex "$1" | cut -c1-10)"
}

# box_json: prints the box and returns 0; returns 3 when it is gone (recorded path only); returns 1 on
# any other error, so an expired login never reads as "gone". Call it as `json="$(box_json)" || rc=$?`.
box_json() {
  local out
  if out="$(cpln_retry cpln workload get "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" -o json --color=false 2>&1)"; then
    printf '%s' "$out"; return 0
  fi
  if [ "$recorded" = 1 ] && not_found "$out"; then return 3; fi
  printf '%s\n' "$out" >&2
  log "could not read sandbox $box in $ORCA_CPLN_SANDBOX_GVC (is the cpln CLI logged in to $ORCA_CPLN_ORG?)"
  return 1
}

# wait_ready <seconds>: until the box's deployment is ready and the box has stayed up for 15 s.
wait_ready() {
  local limit="$1" start ready boot seen=""
  start="$(date +%s)"
  while :; do
    # A stopped box still reports ready, with a "deactivated" message: wait for ready without one, then
    # for the dev container to take commands. A just-started box can be replaced once more by the
    # platform, so the box must keep the same boot id across a 15 s wait before it is used.
    ready="$(cpln workload get-deployments "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" -o json --color=false 2>/dev/null \
      | jq -r '[.items[]? | .status.ready == true and ((.status.message // "") | test("deactivated") | not)] | (length > 0 and all)' 2>/dev/null || true)"
    boot=""
    if [ "$ready" = true ]; then boot="$(box_boot)"; fi
    if [ -n "$boot" ] && [ "$boot" = "$seen" ]; then return 0; fi
    if [ -n "$boot" ]; then seen="$boot"; sleep 15; continue; fi
    seen=""
    [ $(( $(date +%s) - start )) -lt "$limit" ] || return 1
    sleep 5
  done
}

# pairing_address: wss:// form of the box's endpoint, which serves the box's app port (Orca's) at its root.
pairing_address() {
  local url
  url="$(box_json | jq -r '.status.canonicalEndpoint // .status.endpoint // empty' 2>/dev/null || true)"
  case "$url" in https://*) printf 'wss://%s/' "$(printf '%s' "${url#https://}" | sed -E 's#/+$##')" ;; *) return 1 ;; esac
}

# box_exec <script> [env json]: runs a bash script in the box as root, sent on stdin; the box's output
# (its stdout and stderr together) on stdout and the script's exit code as the return code. A failed
# command adds one CLI line to the output, so callers that read data only read it from scripts that succeed.
box_exec() {
  local script="$1" envs="${2:-}" exports errf rc=0
  [ -n "$envs" ] || envs='{}'
  exports="$(printf '%s' "$envs" | jq -r 'to_entries[] | "export \(.key)=\(.value | @sh)"')"
  errf="$(mktemp "${TMPDIR:-/tmp}/orca-cpln-exec.XXXXXX")"
  printf '%s\n%s\n' "$exports" "$script" \
    | cpln workload exec "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" --replica "$box-0" \
        --container dev --quiet -i -- bash -s 2>"$errf" || rc=$?
  if [ "$rc" != 0 ]; then grep -v '^Defaulting to ' "$errf" >&2 || true; fi
  rm -f "$errf"
  return "$rc"
}

# The prelude of every script that runs as devuser: runuser keeps root's environment, so set the user's.
as_user="export HOME=$remote_home USER=devuser LOGNAME=devuser PATH=$remote_path NPM_CONFIG_PREFIX=$remote_home/.npm-global; cd \$HOME"

# box_boot: the boot id of the box's VM; empty when the box takes no commands. It changes when the
# platform replaces the box, which it can do once more shortly after a start.
box_boot() {
  local b
  b="$(box_exec 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null | head -n 1 || true)"
  case "$b" in *-*-*-*-*) printf '%s' "$b" ;; esac
}

# run_step <name> <timeout seconds> <script> [env json]: run a long script as devuser, detached in the
# box, and poll until it ends; dumps the end of its log on failure. Returns 75 when the box was replaced
# (or stopped taking commands) under it, so the caller can wait and run it again.
run_step() {
  local name="$1" limit="$2" script="$3" envs="${4:-}" start rc boot0
  [ -n "$envs" ] || envs='{}'
  local launch='set -eu
d=/tmp/orca-recipe; mkdir -p "$d"; chmod 1777 "$d"
f="$d/$STEP_NAME.sh"; rm -f "$d/$STEP_NAME.rc"
printf "%s\n%s\n%s\n" "$AS_USER" "$STEP_EXPORTS" "$STEP_SCRIPT" > "$f"; chmod 644 "$f"
setsid -f sh -c "runuser -u devuser -- bash $f > $d/$STEP_NAME.log 2>&1; echo \$? > $d/$STEP_NAME.rc" < /dev/null > /dev/null 2>&1'
  local step_env
  step_env="$(jq -n --arg sc "$script" --arg n "$name" --arg u "$as_user" \
    --arg ex "$(printf '%s' "$envs" | jq -r 'to_entries[] | "export \(.key)=\(.value | @sh)"')" \
    '{STEP_SCRIPT: $sc, STEP_NAME: $n, AS_USER: $u, STEP_EXPORTS: $ex}')"
  boot0="$(box_boot)"
  [ -n "$boot0" ] && box_exec "$launch" "$step_env" >/dev/null 2>&1 || return 75
  start="$(date +%s)"
  while :; do
    sleep 5
    rc="$(box_exec "cat /tmp/orca-recipe/$name.rc 2>/dev/null || true" 2>/dev/null || true)"
    rc="${rc//[[:space:]]/}"
    case "$rc" in
      ''|*[!0-9]*) [ "$(box_boot)" = "$boot0" ] || return 75 ;;
      *) break ;;
    esac
    if [ $(( $(date +%s) - start )) -ge "$limit" ]; then
      log "step $name did not finish within ${limit}s; its log:"
      box_exec "tail -n 40 /tmp/orca-recipe/$name.log" >&2 || true
      return 1
    fi
  done
  if [ "$rc" != 0 ]; then
    log "step $name failed (exit $rc); its log:"
    box_exec "tail -n 40 /tmp/orca-recipe/$name.log" >&2 || true
    return 1
  fi
}

# Remote script (as devuser): stop orca serve and its terminal daemon by the PIDs in their own lock files.
remote_stop='D="${XDG_CONFIG_HOME:-$HOME/.config}/orca"
[ -d "$D" ] || D="$HOME/.config/orca"
node -e "
const fs = require(\"node:fs\"), p = require(\"node:path\"), d = process.argv[1];
const files = [p.join(d, \"orcad.lock\")];
try { for (const f of fs.readdirSync(p.join(d, \"daemon\"))) if (/^daemon-v.*\\.pid$/.test(f)) files.push(p.join(d, \"daemon\", f)); } catch (e) {}
// The home volume outlives the box: a lock or PID file from before a restart names a PID that is gone or
// now belongs to something else. Signal only an Orca process; delete a file whose process is not one.
const orca = pid => { try { return /orca/.test(fs.readFileSync(\"/proc/\" + pid + \"/cmdline\", \"utf8\")); } catch (e) { return false; } };
for (const f of files) { try { const j = JSON.parse(fs.readFileSync(f, \"utf8\")); if (j.pid && orca(j.pid)) process.kill(j.pid, \"SIGTERM\"); else fs.unlinkSync(f); } catch (e) {} }
" "$D"
for _ in $(seq 1 50); do
  [ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:6768/" 2>/dev/null)" = 000 ] && exit 0
  sleep 0.2
done
pkill -TERM -u "$(id -u)" -f orcad 2>/dev/null || true
sleep 1
[ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:6768/" 2>/dev/null)" = 000 ] || { echo "orca serve is still listening on 6768" >&2; exit 1; }'

# Remote script (as devuser): start orca serve for the workspace and keep its recipe JSON. Needs
# PROJECT_ROOT and PAIRING_ADDRESS. orca-ide serve --recipe-json prints the JSON, leaves the server
# running and returns. Workspace terminals inherit serve's environment, so the step's own variables are
# dropped before it starts.
remote_serve='set -eu
out="$HOME/.orca-recipe.json"
rm -f "$out" "$out.tmp"
env -u PROJECT_ROOT -u PAIRING_ADDRESS orca-ide serve --bind 0.0.0.0 --port 6768 --project-root "$PROJECT_ROOT" --pairing-address "$PAIRING_ADDRESS" --recipe-json > "$out.tmp" 2> "$HOME/.orca-serve.log" \
  || { tail -n 40 "$HOME/.orca-serve.log" >&2; exit 1; }
node -e "const r = JSON.parse(require(\"node:fs\").readFileSync(process.argv[1], \"utf8\")); if (!r.pairingCode) throw new Error(\"no pairingCode\")" "$out.tmp" \
  || { echo "orca serve printed no recipe JSON" >&2; tail -n 40 "$HOME/.orca-serve.log" >&2; exit 1; }
mv "$out.tmp" "$out"'

# start_serve <project root> [pairing address]: (re)starts orca serve in the box and prints the recipe
# result. The address (the box's endpoint, which never changes) is read from the API when not given.
# step <name> <timeout seconds> <script> [env json]: run_step, run again (up to 4 times) on a box the
# platform replaced, after it is ready again; fails on any other failure.
step() {
  local try=1 rc
  while :; do
    rc=0; run_step "$@" || rc=$?
    [ "$rc" = 75 ] || return "$rc"
    [ "$try" -lt 4 ] || { log "sandbox $box kept restarting"; return 1; }
    log "      sandbox $box restarted; waiting for it and running step $1 again"
    wait_ready 600 || return 1
    try=$((try + 1))
  done
}

start_serve() {
  local addr="${2:-}" json
  [ -n "$addr" ] || addr="$(pairing_address)" || die "sandbox $box has no endpoint yet"
  step stop 60 "$remote_stop" || die "could not stop the running orca serve in sandbox $box"
  step serve 180 "$remote_serve" "$(jq -n --arg root "$1" --arg addr "$addr" '{PROJECT_ROOT: $root, PAIRING_ADDRESS: $addr}')" \
    || die "could not start orca serve in sandbox $box"
  json="$(box_exec "cat $remote_home/.orca-recipe.json")" || die "could not read the recipe JSON from sandbox $box"
  printf '%s' "$json" | jq -c --arg org "$ORCA_CPLN_ORG" --arg gvc "$ORCA_CPLN_SANDBOX_GVC" --arg box "$box" --arg addr "$addr" \
    '. + {schemaVersion: 1, userData: ((.userData // {}) + {provider: "controlplane", kind: "dev", org: $org, gvc: $gvc, box: $box, pairingAddress: $addr})}' \
    || die "orca serve printed no usable recipe JSON"
}

# payload_get <payload> <jq path>: a string from the lifecycle payload Orca sends on stdin.
payload_get() { printf '%s' "$1" | jq -r "$2 // empty" 2>/dev/null || true; }

# delete_box: succeeds when the box (and its home volume) is deleted, or already gone on the recorded
# path; fails otherwise.
delete_box() {
  local out
  if out="$(cpln sandbox dev delete "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" 2>&1)"; then log "deleted sandbox $box and its home volume"; return 0; fi
  if [ "$recorded" = 1 ] && not_found "$out"; then log "sandbox $box is already gone"; return 0; fi
  printf '%s\n' "$out" >&2
  log "could not delete sandbox $box; delete it by hand: cpln sandbox dev delete $box --org $ORCA_CPLN_ORG --gvc $ORCA_CPLN_SANDBOX_GVC"
  return 1
}
