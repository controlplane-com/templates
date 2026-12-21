#!/usr/bin/env bash
# Orca recipe `create` for Control Plane sandboxes: opens a session on the worker, installs Orca
# and the agent CLIs in it, checks out this repository from a git bundle (unpushed commits included,
# no git token needed to send it; ORCA_CPLN_GIT_TOKEN lets agents pull and push), starts orca serve and prints one recipe-result JSON object.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

require_target
command -v git >/dev/null 2>&1 || die "git is not on PATH"
cp_help="$(cpln cp --help 2>&1 || true)"
case "$cp_help" in *--session*) ;; *) die "this cpln CLI cannot copy files into a sandbox session; update it (npm install -g @controlplane/cli)" ;; esac
case "$ORCA_CPLN_RUNTIME" in runsc|runc) ;; *) die "ORCA_CPLN_RUNTIME must be runsc or runc, not $ORCA_CPLN_RUNTIME" ;; esac
case "$ORCA_CPLN_MEMORY_MB" in ''|*[!0-9]*) die "ORCA_CPLN_MEMORY_MB must be a whole number of MB" ;; esac
case "$ORCA_CPLN_TIMEOUT_HOURS" in ''|*[!0-9]*) die "ORCA_CPLN_TIMEOUT_HOURS must be a whole number of hours (0 = no deadline)" ;; esac
[ "$ORCA_CPLN_TIMEOUT_HOURS" -le 168 ] || die "ORCA_CPLN_TIMEOUT_HOURS may be at most 168 (7 days)"

# ─── The repository ───────────────────────────────────────────────────────────
repo_dir="${ORCA_REPO_PATH:-$PWD}"
git -C "$repo_dir" rev-parse --verify --quiet HEAD >/dev/null || die "$repo_dir is not a git repository with at least one commit"
[ "$(git -C "$repo_dir" rev-parse --is-shallow-repository)" != true ] || die "$repo_dir is a shallow clone; run git fetch --unshallow first"
repo_ref="$(git -C "$repo_dir" symbolic-ref --quiet HEAD 2>/dev/null || true)"; repo_ref="${repo_ref#refs/heads/}"
[ -n "$repo_ref" ] || repo_ref="$(git -C "$repo_dir" rev-parse HEAD)"
# origin as HTTPS without credentials in the URL; ORCA_CPLN_GIT_TOKEN, when set, is the credential.
repo_url="$(git -C "$repo_dir" remote get-url origin 2>/dev/null || true)"
repo_url="$(printf '%s' "$repo_url" | sed -E 's#^(https?://)[^/@]+@#\1#')"
case "$repo_url" in
  https://*|http://*) ;;
  git@*:*) repo_url="${repo_url#git@}"; repo_url="https://${repo_url/://}" ;;
  ssh://git@*) repo_url="https://${repo_url#ssh://git@}" ;;
  *) repo_url="" ;;
esac
repo_host="$(printf '%s' "$repo_url" | sed -E 's#^https?://([^/]+).*#\1#')"
if [ -n "$ORCA_CPLN_GIT_TOKEN" ]; then
  case "$ORCA_CPLN_GIT_TOKEN" in *[!A-Za-z0-9_-]*) die "ORCA_CPLN_GIT_TOKEN has characters a Git token does not (letters, digits, _ and - only)" ;; esac
  [ -n "$repo_url" ] || die "ORCA_CPLN_GIT_TOKEN is set, but origin is not an HTTPS or SSH remote it can be used with"
  if [ -n "$settings_file" ]; then
    mode="$(stat -c '%a' "$settings_file" 2>/dev/null || stat -f '%Lp' "$settings_file" 2>/dev/null || true)"
    case "$mode" in *00|'') ;; *) log "warning: $settings_file holds ORCA_CPLN_GIT_TOKEN and other users can read it; run chmod 600 $settings_file" ;; esac
  fi
fi
repo_name="$(basename "$(git -C "$repo_dir" rev-parse --show-toplevel)")"
project_root="$remote_home/work/$(sanitize "$repo_name")"

# ─── The Orca version: ORCA_CPLN_ORCA_VERSION, else this computer's Orca, else the template's pin ──
orca_version="${ORCA_CPLN_ORCA_VERSION:-${ORCA_VERSION:-}}"
if [ -z "$orca_version" ] && [ "$(uname -s)" = Darwin ]; then
  for app in /Applications/Orca.app "$HOME/Applications/Orca.app"; do
    [ -f "$app/Contents/Info.plist" ] || continue
    orca_version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null \
      | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+$' || true)"
    [ -z "$orca_version" ] || break
  done
fi
if [ -z "$orca_version" ]; then
  for cli in orca-ide orca; do
    command -v "$cli" >/dev/null 2>&1 || continue
    orca_version="$("$cli" --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true)"
    [ -z "$orca_version" ] || break
  done
fi
orca_version="${orca_version#v}"; orca_version="${orca_version:-$default_orca_version}"
[[ "$orca_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "not an Orca release number: $orca_version"
orca_sha256="$(known_sha256 "$orca_version")"

# ─── The session ──────────────────────────────────────────────────────────────
instance="${ORCA_VM_INSTANCE_ID:-manual-$(date +%s)-$RANDOM}"
body="$(jq -n --arg name "$(session_base_for "$instance")" --arg image "$ORCA_CPLN_IMAGE" \
  --arg runtime "$ORCA_CPLN_RUNTIME" --argjson mem "$ORCA_CPLN_MEMORY_MB" \
  --argjson timeout "$(( ORCA_CPLN_TIMEOUT_HOURS * 3600 ))" --argjson port "$orca_port" \
  --arg home "$remote_home" --arg path "$remote_path" --arg instance "$instance" \
  '{name: $name, image: $image, runtime: $runtime, user: "1000:1000", ports: [$port], preview: "public",
    limits: {memoryMb: $mem}, timeoutSeconds: $timeout,
    envs: {HOME: $home, PATH: $path, NPM_CONFIG_PREFIX: ($home + "/.npm-global")},
    metadata: {app: "orca", instance: $instance}}')"
log "[1/5] Opening a session on $ORCA_CPLN_WORKER ($ORCA_CPLN_SANDBOX_GVC, $ORCA_CPLN_RUNTIME, $ORCA_CPLN_IMAGE, ${ORCA_CPLN_MEMORY_MB} MB)"
# instance_session: the session this workspace already has, as the API lists it; empty when none.
# A create whose answer times out (the CLI gives up after 30 s) has often opened the session anyway.
instance_session() {
  cpln_rest get "$(sessions_path)" 2>/dev/null \
    | jq -c --arg i "$instance" '[(.sessions // .items // [])[] | select(.metadata.instance == $i and ((.endReason // .status.endReason // "") == ""))] | first // empty' 2>/dev/null || true
}
if ! created="$(printf '%s' "$body" | cpln_rest post "$(sessions_path)" --file - 2>&1)"; then
  failure="$created"; created=""
  for _ in 1 2 3 4 5 6; do
    created="$(instance_session)"
    [ -z "$created" ] || break
    sleep 5
  done
  if [ -n "$created" ]; then
    log "      this workspace already has session $(printf '%s' "$created" | jq -r .name) (an earlier try opened it); using it"
  else
    printf '%s\n' "$failure" >&2
    case "$failure" in
      *429*|*"worker is full"*) die "the worker is full (a suspended workspace still holds its slot): destroy a workspace, or raise workspaceSandbox.maxWorkspaces (and worker.memory) in the orca release" ;;
    esac
    die "could not open a session on worker $ORCA_CPLN_WORKER in $ORCA_CPLN_SANDBOX_GVC (org $ORCA_CPLN_ORG)"
  fi
fi
session="$(printf '%s' "$created" | jq -r '.name // empty')"
[ -n "$session" ] || { printf '%s\n' "$created" >&2; die "the session answer has no name"; }
ok=0
cleanup() { [ "$ok" = 1 ] || { log "create failed; deleting session $session"; delete_session "$session" || true; }; }
trap cleanup EXIT
workspace="$(printf '%s' "$created" | jq -r '.workspace // empty')"
pairing_address="$(pairing_address_for "$created")" || die "the session answer has no preview URL for port $orca_port"

log "[2/5] Installing ${ORCA_CPLN_APT_PACKAGES:-no packages}"
run_step "$session" "0:0" packages 900 'set -eu
if [ -n "$APT_PACKAGES" ]; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  # shellcheck disable=SC2086
  apt-get install -y -qq --no-install-recommends $APT_PACKAGES
fi
mkdir -p "$HOME/work" && chown 1000:1000 "$HOME/work"' \
  "$(jq -n --arg p "$ORCA_CPLN_APT_PACKAGES" '{APT_PACKAGES: $p}')"

log "[3/5] Sending $repo_ref ($(git -C "$repo_dir" rev-parse --short HEAD)) from this computer"
[ -z "$(git -C "$repo_dir" status --porcelain --untracked-files=no 2>/dev/null)" ] \
  || log "      uncommitted changes stay on this computer; commit them to have them in the workspace"
tmp="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/orca-cpln.XXXXXX")"
trap 'rm -rf "$tmp"; cleanup' EXIT
{ git -C "$repo_dir" for-each-ref --format='%(refname)' refs/heads refs/remotes/origin refs/tags | grep -v '^refs/remotes/origin/HEAD$'; echo HEAD; } \
  | git -C "$repo_dir" bundle create "$tmp/repo.bundle" --stdin 2>/dev/null || die "could not bundle $repo_dir"
cp_args=(--session "$session" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC")
# copy_in <file> <name>: copies a file into the session, up to 3 tries when the worker's proxy refuses it
# for a passing reason (a retry it could not buffer answers 507); the copy overwrites, so a retry is safe.
copy_in() {
  local out try=1
  while :; do
    if out="$(cpln cp "$1" "$ORCA_CPLN_WORKER:$2" "${cp_args[@]}" 2>&1)"; then return 0; fi
    if [ "$try" -ge 3 ] || ! transient "$out"; then printf '%s\n' "$out" >&2; return 1; fi
    log "the worker refused the upload for a passing reason; trying again ($try of 2)"
    try=$((try + 1)); sleep 5
  done
}
copy_in "$tmp/repo.bundle" orca-repo.bundle || die "could not copy the repository into session $session"
if [ -n "$ORCA_CPLN_GIT_TOKEN" ]; then
  # The token travels as a file (never in an argument, the environment of a session process or the log).
  (umask 077; printf 'https://x-access-token:%s@%s\n' "$ORCA_CPLN_GIT_TOKEN" "$repo_host" > "$tmp/git-credentials")
  copy_in "$tmp/git-credentials" orca-git-credentials 2>/dev/null \
    || die "could not copy the Git credential into session $session"
fi
rm -rf "$tmp"

log "[4/5] Installing Orca $orca_version, Claude Code and Codex, checking out into $project_root"
install_env="$(jq -n --arg v "$orca_version" --arg sum "$orca_sha256" \
  --arg bundle "${workspace:+$workspace/}orca-repo.bundle" --arg root "$project_root" --arg ref "$repo_ref" --arg url "$repo_url" \
  --arg gname "$(git -C "$repo_dir" config user.name 2>/dev/null || true)" --arg gmail "$(git -C "$repo_dir" config user.email 2>/dev/null || true)" \
  --arg cred "${workspace:+$workspace/}orca-git-credentials" \
  '{ORCA_VERSION: $v, ORCA_SHA256: $sum, BUNDLE: $bundle, CREDENTIALS: $cred, PROJECT_ROOT: $root, REPO_REF: $ref, REPO_URL: $url, GIT_USER_NAME: $gname, GIT_USER_EMAIL: $gmail}')"
run_step "$session" "1000:1000" install 1200 'set -eu
srv="$HOME/.orca-server"; tgz=/tmp/orca-recipe/orca-server.tar.gz
base="https://github.com/stablyai/orca/releases/download/v$ORCA_VERSION"
curl -fsSL --retry 5 --retry-delay 3 -o "$tgz" "$base/orca-server-linux-x64.tar.gz"
sum="$ORCA_SHA256"
if [ -z "$sum" ]; then
  echo "no checksum is pinned for Orca $ORCA_VERSION; checking against the release'"'"'s orca-server-sha256sums.txt"
  sum="$(curl -fsSL "$base/orca-server-sha256sums.txt" | grep -E "^[0-9a-f]{64} [ *]?([^ ]*/)?orca-server-linux-x64\.tar\.gz$" | head -n 1 | cut -c1-64)"
fi
[ -n "$sum" ] || { echo "no checksum for orca-server-linux-x64.tar.gz $ORCA_VERSION" >&2; exit 1; }
echo "$sum  $tgz" | sha256sum --check --quiet --strict || { echo "checksum mismatch for Orca $ORCA_VERSION" >&2; exit 1; }
rm -rf "$srv"; mkdir -p "$srv" "$HOME/.local/bin"
tar -xzf "$tgz" -C "$srv" --strip-components=1; rm -f "$tgz"
ln -sfn "$srv/bin/orca-ide" "$HOME/.local/bin/orca-ide"
# Login shells (workspace terminals) reset PATH from /etc/profile: put the CLIs back on it.
for rc in "$HOME/.profile" "$HOME/.bashrc"; do
  grep -q "orca-recipe PATH" "$rc" 2>/dev/null || echo "export PATH=\"\$HOME/.local/bin:\$HOME/.npm-global/bin:\$PATH\" # orca-recipe PATH" >> "$rc"
done
orca-ide --version
npm install -g --no-fund --no-audit --loglevel=error @anthropic-ai/claude-code @openai/codex
git init -q --initial-branch=orca-recipe-unborn "$PROJECT_ROOT"
cd "$PROJECT_ROOT"
git fetch -q --update-head-ok "$BUNDLE" "refs/heads/*:refs/heads/*" "refs/remotes/origin/*:refs/remotes/origin/*" "refs/tags/*:refs/tags/*"
if git show-ref --verify --quiet "refs/heads/$REPO_REF"; then git switch -q "$REPO_REF"; else git checkout -q --detach "$REPO_REF"; fi
rm -f "$BUNDLE" 2>/dev/null || true
if [ -n "$REPO_URL" ]; then
  git remote add origin "$REPO_URL"
  if git show-ref --verify --quiet "refs/remotes/origin/$REPO_REF"; then git branch -q --set-upstream-to "origin/$REPO_REF"; fi
fi
rm -f "$HOME/.orca-recipe-git"
if [ -f "$CREDENTIALS" ]; then
  install -m 600 "$CREDENTIALS" "$HOME/.git-credentials"; rm -f "$CREDENTIALS"
  git config --global credential.helper "store --file=$HOME/.git-credentials"
  if GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code origin HEAD >/dev/null 2>&1; then echo read-ok > "$HOME/.orca-recipe-git"
  else echo refused > "$HOME/.orca-recipe-git"; fi
fi
if [ -n "$GIT_USER_NAME" ]; then git config --global user.name "$GIT_USER_NAME"; fi
if [ -n "$GIT_USER_EMAIL" ]; then git config --global user.email "$GIT_USER_EMAIL"; fi
# Claude Code: skip the first-run screens and trust the project, so an agent Orca starts does not wait.
node -e "
const fs = require(\"node:fs\"), p = process.env.HOME + \"/.claude.json\", root = process.env.PROJECT_ROOT;
let c = {}; try { c = JSON.parse(fs.readFileSync(p, \"utf8\")); } catch (e) {}
c.hasCompletedOnboarding = true;
c.projects = c.projects || {};
c.projects[root] = Object.assign(c.projects[root] || {}, { hasTrustDialogAccepted: true });
fs.writeFileSync(p, JSON.stringify(c, null, 2), { mode: 0o600 });
"' "$install_env"

if [ -z "$ORCA_CPLN_GIT_TOKEN" ]; then
  log "      pushes from this workspace need ORCA_CPLN_GIT_TOKEN in ~/.config/orca-cpln/cpln.env (a GitHub fine-grained token with Contents read/write on this repo)"
else
  case "$(run_remote "$session" "1000:1000" 10 'cat "$HOME/.orca-recipe-git" 2>/dev/null || true' 2>/dev/null || true)" in
    read-ok*) log "      Git credential from ORCA_CPLN_GIT_TOKEN installed; $repo_host accepted it for reading origin" ;;
    refused*) log "      warning: $repo_host refused ORCA_CPLN_GIT_TOKEN for origin; check that the token covers this repository and has not expired" ;;
    *) log "      warning: could not confirm the Git credential in the session" ;;
  esac
fi

log "[5/5] Starting Orca in the session"
serve_env="$(jq -n --arg root "$project_root" --arg addr "$pairing_address" '{PROJECT_ROOT: $root, PAIRING_ADDRESS: $addr}')"
run_step "$session" "1000:1000" serve 180 "$remote_serve" "$serve_env"
recipe_json="$(run_remote "$session" "1000:1000" 10 'cat "$HOME/.orca-recipe.json"')" || die "could not read the recipe JSON from session $session"
result="$(emit_result "$recipe_json" "$session")" || die "orca serve printed no usable recipe JSON"
ok=1
log "Ready: session $session on $ORCA_CPLN_WORKER. Sign the agents in once in this workspace: open a terminal in it in Orca and run orca-ide account add --agent claude (or codex)."
printf '%s\n' "$result"
