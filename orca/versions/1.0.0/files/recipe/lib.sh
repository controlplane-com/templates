# shellcheck shell=bash
# Orca per-workspace recipe for Control Plane sandboxes (orca template 1.0.0): shared helpers.
#
# Orca runs every phase on your computer, from the repository's root, with your own `cpln` login.
# Each workspace gets one session on the worker sandbox the orca template created; the session runs
# its own `orca-ide serve`, and Orca pairs with it through the session's public preview URL.
# Every phase keeps stdout for its one JSON result; progress and errors go to stderr.
#
# Needs on this computer: bash, git, jq and cpln CLI 3.20.0 or later (for `cpln cp --session`).

log() { printf '[controlplane] %s\n' "$*" >&2; }
die() { printf '[controlplane] error: %s\n' "$*" >&2; exit 1; }

recipe_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Settings: cpln.env beside the scripts (KEY=value lines); a variable already set in Orca's
# environment wins. Only ORCA_CPLN_* keys are read.
load_settings() {
  local f="${ORCA_CPLN_ENV_FILE:-$recipe_dir/cpln.env}" line key value
  [ -r "$f" ] || die "no settings file at $f: copy cpln.env.example to cpln.env and fill it in"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) continue ;; esac
    key="${line%%=*}"; value="${line#*=}"
    key="${key//[[:space:]]/}"
    case "$key" in ORCA_CPLN_[A-Z0-9_]*) ;; *) continue ;; esac
    value="${value%%[[:space:]]#*}"                 # an inline comment
    value="${value%"${value##*[![:space:]]}"}"      # trailing spaces
    value="${value%\"}"; value="${value#\"}"; value="${value%\'}"; value="${value#\'}"
    if [ -z "${!key+set}" ]; then export "$key=$value"; fi
  done < "$f"
}
load_settings

ORCA_CPLN_ORG="${ORCA_CPLN_ORG:-}"
ORCA_CPLN_SANDBOX_GVC="${ORCA_CPLN_SANDBOX_GVC:-}"
ORCA_CPLN_WORKER="${ORCA_CPLN_WORKER:-}"
ORCA_CPLN_RUNTIME="${ORCA_CPLN_RUNTIME:-runsc}"
ORCA_CPLN_IMAGE="${ORCA_CPLN_IMAGE:-node:24.24.0-bookworm-slim}"
ORCA_CPLN_APT_PACKAGES="${ORCA_CPLN_APT_PACKAGES-git curl ca-certificates procps}"
ORCA_CPLN_MEMORY_MB="${ORCA_CPLN_MEMORY_MB:-3072}"
ORCA_CPLN_TIMEOUT_HOURS="${ORCA_CPLN_TIMEOUT_HOURS:-168}"
ORCA_CPLN_ORCA_VERSION="${ORCA_CPLN_ORCA_VERSION:-}"
ORCA_CPLN_PROFILE="${ORCA_CPLN_PROFILE:-}"
# The cpln profile every phase uses: ORCA_CPLN_PROFILE, else CPLN_PROFILE from Orca's environment,
# else the CLI's default profile.
if [ -n "$ORCA_CPLN_PROFILE" ]; then export CPLN_PROFILE="$ORCA_CPLN_PROFILE"; fi

command -v cpln >/dev/null 2>&1 || die "the cpln CLI is not on PATH (npm install -g @controlplane/cli, then cpln login)"
command -v jq >/dev/null 2>&1 || die "jq is not on PATH; the recipe uses it to read and write JSON"

# require_target: the org, sandbox GVC and worker from cpln.env must be set.
require_target() {
  [ -n "$ORCA_CPLN_ORG" ] || die "set ORCA_CPLN_ORG in cpln.env"
  [ -n "$ORCA_CPLN_SANDBOX_GVC" ] || die "set ORCA_CPLN_SANDBOX_GVC in cpln.env"
  [ -n "$ORCA_CPLN_WORKER" ] || die "set ORCA_CPLN_WORKER in cpln.env"
}

# use_recorded <payload>: suspend, resume and destroy act on the org, GVC and worker that create recorded
# in userData, so a later edit of cpln.env cannot point them at another worker. Only when the payload
# has none (create never returned) do they fall back to cpln.env. recorded=1 marks the recorded path:
# only there does "not found" mean the session is gone.
recorded=0
use_recorded() {
  local org gvc worker
  org="$(payload_get "$1" '.recipeResult.userData.org')"
  gvc="$(payload_get "$1" '.recipeResult.userData.gvc')"
  worker="$(payload_get "$1" '.recipeResult.userData.worker')"
  if [ -n "$org" ] && [ -n "$gvc" ] && [ -n "$worker" ]; then
    ORCA_CPLN_ORG="$org"; ORCA_CPLN_SANDBOX_GVC="$gvc"; ORCA_CPLN_WORKER="$worker"; recorded=1
  else
    require_target; recorded=0
  fi
}

# The session's port and user: orca-ide serve listens on 6768 as the image's uid 1000 (node).
orca_port=6768
remote_home=/home/node
remote_path="$remote_home/.local/bin:$remote_home/.npm-global/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# The Orca release the orca template pins, and the checksums of the releases this recipe knows.
default_orca_version=1.4.310
known_sha256() {
  case "$1" in
    1.4.310) echo 3625836afe41d7b28acff6ef5610261963e7de4613a8aeec3dba2ed6f87668ff ;;
  esac
}

sessions_path() {
  printf '/org/%s/gvc/%s/workload/%s/-sessions' "$ORCA_CPLN_ORG" "$ORCA_CPLN_SANDBOX_GVC" "$ORCA_CPLN_WORKER"
}

# cpln_rest <verb> <path> [args...]: the API answer on stdout; non-zero with the CLI's error on stderr.
# The profile is ORCA_CPLN_PROFILE from cpln.env, else CPLN_PROFILE, else the CLI's default.
cpln_rest() {
  local verb="$1" path="$2"; shift 2
  cpln rest "$verb" "$path" -o json --color=false "$@"
}

# not_found <cli output>: the API answered that the resource does not exist.
not_found() { case "$1" in *404*|*"not found"*|*"Not Found"*|*"NotFound"*) return 0 ;; esac; return 1; }

# sanitize <text>: lowercase letters, digits and dashes.
sanitize() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | sed -E 's/-+/-/g; s/^-//; s/-$//'; }

sha256_hex() {
  if command -v sha256sum >/dev/null 2>&1; then printf '%s' "$1" | sha256sum | cut -c1-64
  else printf '%s' "$1" | shasum -a 256 | cut -c1-64; fi
}

# session_base_for <instance id>: the name create asks for (the platform appends -<8 hex>).
session_base_for() { printf 'orca-%s' "$(sha256_hex "$1" | cut -c1-12)"; }

# run_remote <session> <user> <wait seconds> <script> [env json]: run a short shell script in the
# session; its stdout on stdout, its stderr on stderr, its exit code as the return code (125 when the
# API call itself failed). Each call stays well under the CLI's 30 s request timeout.
run_remote() {
  local s="$1" user="$2" wait="$3" script="$4" envs="${5:-}" out rc
  [ -n "$envs" ] || envs='{}'
  out="$(jq -n --arg u "$user" --arg sc "$script" --argjson w "$wait" --argjson e "$envs" \
      '{cmd: "/bin/sh", args: ["-c", $sc], user: $u, wait: $w, envs: $e}' \
    | cpln_rest post "$(sessions_path)/$s/-processes" --file -)" || { printf '%s\n' "$out" >&2; return 125; }
  printf '%s' "$out" | jq -r '.stderr // empty' >&2
  printf '%s' "$out" | jq -j '.stdout // empty'
  rc="$(printf '%s' "$out" | jq -r '.exitCode // 125')"
  case "$rc" in ''|*[!0-9]*) rc=125 ;; esac
  return "$rc"
}

# run_step <session> <user> <name> <timeout seconds> <script> [env json]: run a long script detached in
# the session and poll until it ends; dumps the end of its log on failure.
run_step() {
  local s="$1" user="$2" name="$3" limit="$4" script="$5" envs="${6:-}" start rc
  [ -n "$envs" ] || envs='{}'
  local launch='mkdir -p /tmp/orca-recipe 2>/dev/null; chmod 1777 /tmp/orca-recipe 2>/dev/null
d=/tmp/orca-recipe; printf "%s\n" "$STEP_SCRIPT" > "$d/$STEP_NAME.sh"; rm -f "$d/$STEP_NAME.rc"
runner="env -u STEP_SCRIPT -u STEP_NAME sh $d/$STEP_NAME.sh > $d/$STEP_NAME.log 2>&1; echo \$? > $d/$STEP_NAME.rc"
if command -v setsid >/dev/null 2>&1; then setsid -f sh -c "$runner" < /dev/null > /dev/null 2>&1
else nohup sh -c "$runner" < /dev/null > /dev/null 2>&1 & fi'
  envs="$(printf '%s' "$envs" | jq -c --arg sc "$script" --arg n "$name" '. + {STEP_SCRIPT: $sc, STEP_NAME: $n}')"
  run_remote "$s" "$user" 10 "$launch" "$envs" >/dev/null || { log "could not start step $name"; return 1; }
  start="$(date +%s)"
  while :; do
    sleep 5
    rc="$(run_remote "$s" "$user" 10 "cat /tmp/orca-recipe/$name.rc 2>/dev/null || true" 2>/dev/null || true)"
    rc="${rc//[[:space:]]/}"
    [ -z "$rc" ] || break
    if [ $(( $(date +%s) - start )) -ge "$limit" ]; then
      log "step $name did not finish within ${limit}s; its log:"
      run_remote "$s" "$user" 10 "tail -n 40 /tmp/orca-recipe/$name.log" >&2 || true
      return 1
    fi
  done
  if [ "$rc" != 0 ]; then
    log "step $name failed (exit $rc); its log:"
    run_remote "$s" "$user" 10 "tail -n 40 /tmp/orca-recipe/$name.log" >&2 || true
    return 1
  fi
}

# Remote script: stop orca serve and its terminal daemon by the PIDs in their own lock files, so the
# session goes idle and the worker can sleep. Run as uid 1000.
remote_stop='D="$HOME/.config/orca"
node -e "
const fs = require(\"node:fs\"), p = require(\"node:path\"), d = process.argv[1];
const files = [p.join(d, \"orcad.lock\")];
try { for (const f of fs.readdirSync(p.join(d, \"daemon\"))) if (/^daemon-v.*\\.pid$/.test(f)) files.push(p.join(d, \"daemon\", f)); } catch (e) {}
for (const f of files) { try { const j = JSON.parse(fs.readFileSync(f, \"utf8\")); if (j.pid) process.kill(j.pid, \"SIGTERM\"); } catch (e) {} }
" "$D"
for _ in $(seq 1 50); do
  [ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:6768/" 2>/dev/null)" = 000 ] && exit 0
  sleep 0.2
done
pkill -TERM -u "$(id -u)" -f orcad 2>/dev/null || true
sleep 1
[ "$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:6768/" 2>/dev/null)" = 000 ] || { echo "orca serve is still listening on 6768" >&2; exit 1; }'

# Remote script: start orca serve for the workspace and print its recipe JSON. Run as uid 1000 with
# PROJECT_ROOT and PAIRING_ADDRESS in the environment. orca-ide serve --recipe-json prints the JSON,
# leaves the server running and returns. Workspace terminals inherit serve's environment, so the step's
# own variables are dropped before it starts.
remote_serve='set -eu
out="$HOME/.orca-recipe.json"
rm -f "$out" "$out.tmp"
env -u PROJECT_ROOT -u PAIRING_ADDRESS orca-ide serve --bind 0.0.0.0 --port 6768 --project-root "$PROJECT_ROOT" --pairing-address "$PAIRING_ADDRESS" --recipe-json > "$out.tmp" 2> "$HOME/.orca-serve.log" \
  || { tail -n 40 "$HOME/.orca-serve.log" >&2; exit 1; }
node -e "const r = JSON.parse(require(\"node:fs\").readFileSync(process.argv[1], \"utf8\")); if (!r.pairingCode) throw new Error(\"no pairingCode\")" "$out.tmp" \
  || { echo "orca serve printed no recipe JSON" >&2; tail -n 40 "$HOME/.orca-serve.log" >&2; exit 1; }
mv "$out.tmp" "$out"'

# emit_result <recipe json> <session>: add userData and print the one result object.
emit_result() {
  printf '%s' "$1" | jq -c --arg org "$ORCA_CPLN_ORG" --arg gvc "$ORCA_CPLN_SANDBOX_GVC" \
    --arg worker "$ORCA_CPLN_WORKER" --arg session "$2" \
    '. + {schemaVersion: 1, userData: ((.userData // {}) + {provider: "controlplane", org: $org, gvc: $gvc, worker: $worker, session: $session})}'
}

# payload_get <payload> <jq path>: a string from the lifecycle payload Orca sends on stdin.
payload_get() { printf '%s' "$1" | jq -r "$2 // empty" 2>/dev/null || true; }

# session_json <session>: prints the session and returns 0; returns 3 when it is gone (recorded path
# only); returns 1 on any other error, so an expired login or a wrong worker never reads as "gone".
# Call it as `json="$(session_json S)" || rc=$?`: it never exits, so it works in a command substitution.
session_json() {
  local out
  if out="$(cpln_rest get "$(sessions_path)/$1" 2>&1)"; then
    # A deleted or expired session is still returned for a while, with its endReason set.
    if [ -n "$(printf '%s' "$out" | jq -r '.endReason // .status.endReason // empty' 2>/dev/null)" ]; then return 3; fi
    printf '%s' "$out"; return 0
  fi
  if [ "$recorded" = 1 ] && not_found "$out"; then return 3; fi
  printf '%s\n' "$out" >&2
  log "could not read session $1 on worker $ORCA_CPLN_WORKER in $ORCA_CPLN_SANDBOX_GVC (is the cpln CLI logged in to $ORCA_CPLN_ORG?)"
  return 1
}

# pairing_address_for <session json>: wss:// form of the session's preview URL for port 6768.
pairing_address_for() {
  local url
  # While the worker is asleep the stored record holds `preview` as a plain string with no URLs, so
  # fall back to the worker endpoint: https://<worker endpoint>/_s/<session>/<port>/.
  url="$(printf '%s' "$1" | jq -r --arg p "$orca_port" '
    if (.preview | type) == "object" and (.preview.urls[$p] // .preview.base // "") != "" then
      (.preview.urls[$p] // (.preview.base + $p + "/"))
    elif (.endpoint // "") != "" and (.name // "") != "" then
      ((.endpoint | sub("/+$"; "") | if startswith("https://") then . else "https://" + sub("^[a-z]+://"; "") end) + "/_s/" + .name + "/" + $p + "/")
    else "" end')"
  case "$url" in https://*) printf 'wss://%s' "${url#https://}" ;; *) return 1 ;; esac
}

# delete_session <session>: succeeds when the session is deleted, or already gone on the recorded path;
# fails otherwise.
delete_session() {
  local out
  if out="$(cpln_rest delete "$(sessions_path)/$1" 2>&1)"; then log "deleted session $1"; return 0; fi
  if [ "$recorded" = 1 ] && not_found "$out"; then log "session $1 is already gone"; return 0; fi
  printf '%s\n' "$out" >&2
  log "could not delete session $1; delete it by hand: cpln rest delete $(sessions_path)/$1"
  return 1
}
