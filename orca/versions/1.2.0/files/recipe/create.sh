#!/usr/bin/env bash
# Orca recipe `create` for Control Plane sandboxes: creates the workspace's own dev sandbox (a box with
# a home volume), installs Orca in it, checks out this repository from a git bundle (unpushed commits
# included, no git token needed to send it; ORCA_CPLN_GIT_TOKEN lets agents pull and push), starts
# orca serve and prints one recipe-result JSON object.
set -euo pipefail
# shellcheck source=lib.sh
. "$(dirname "$0")/lib.sh"

cpln sandbox dev create --help >/dev/null 2>&1 || die "this cpln CLI has no dev sandboxes; update it (npm install -g @controlplane/cli)"
require_target
command -v git >/dev/null 2>&1 || die "git is not on PATH"
case "$ORCA_CPLN_DISK_GB" in ''|*[!0-9]*) die "ORCA_CPLN_DISK_GB must be a whole number of GB (10 or more)" ;; esac
case "$ORCA_CPLN_SCALE_TO_ZERO_DELAY" in ''|*[!0-9]*) die "ORCA_CPLN_SCALE_TO_ZERO_DELAY must be a whole number of seconds (30-3600)" ;; esac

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

# ─── The box ──────────────────────────────────────────────────────────────────
instance="${ORCA_VM_INSTANCE_ID:-manual-$(date +%s)-$RANDOM}"
instance_tag="$(sha256_hex "$instance" | cut -c1-32)"
box="$(box_name_for "$instance" "$repo_name")"
log "[1/4] Creating sandbox $box in $ORCA_CPLN_SANDBOX_GVC (${ORCA_CPLN_CPU} CPU, ${ORCA_CPLN_MEMORY}, ${ORCA_CPLN_DISK_GB} GB home volume)"
if ! out="$(cpln sandbox dev create --name "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" \
    --identity "$run_as" --app-port "$orca_port" --cpu "$ORCA_CPLN_CPU" --memory "$ORCA_CPLN_MEMORY" \
    --initial-capacity "$ORCA_CPLN_DISK_GB" --scale-to-zero-delay "$ORCA_CPLN_SCALE_TO_ZERO_DELAY" \
    --desc "Orca workspace for $repo_name" \
    --tag orca.controlplane.com/workspace=true --tag "orca.controlplane.com/instance=$instance_tag" \
    -o json --color=false 2>&1)"; then
  # A create whose answer timed out has often made the box anyway; an earlier try of this workspace too.
  existing="$(cpln_retry cpln workload get "$box" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" -o json --color=false 2>/dev/null \
    | jq -r --arg t "$instance_tag" 'select(.tags["orca.controlplane.com/instance"] == $t) | .name' 2>/dev/null || true)"
  if [ "$existing" = "$box" ]; then
    log "      this workspace already has sandbox $box (an earlier try made it); using it"
  else
    printf '%s\n' "$out" >&2
    die "could not create sandbox $box in $ORCA_CPLN_SANDBOX_GVC (org $ORCA_CPLN_ORG)"
  fi
fi
ok=0
cleanup() { [ "$ok" = 1 ] || { log "create failed; deleting sandbox $box"; delete_box || true; }; }
trap cleanup EXIT
wait_ready 600 || die "sandbox $box did not become ready within 10 minutes"

log "[2/4] Sending $repo_ref ($(git -C "$repo_dir" rev-parse --short HEAD)) from this computer"
[ -z "$(git -C "$repo_dir" status --porcelain --untracked-files=no 2>/dev/null)" ] \
  || log "      uncommitted changes stay on this computer; commit them to have them in the workspace"
tmp="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/orca-cpln.XXXXXX")"
trap 'rm -rf "$tmp"; cleanup' EXIT
{ git -C "$repo_dir" for-each-ref --format='%(refname)' refs/heads refs/remotes/origin refs/tags | grep -v '^refs/remotes/origin/HEAD$'; echo HEAD; } \
  | git -C "$repo_dir" bundle create "$tmp/repo.bundle" --stdin 2>/dev/null || die "could not bundle $repo_dir"
inbox=/tmp/orca-recipe-in
box_exec "rm -rf $inbox; mkdir -p $inbox; chmod 700 $inbox" >/dev/null || die "could not prepare sandbox $box for the repository"
# copy_in <file> <name>: copies a file into the box (as root), up to 3 tries when the proxy refuses it
# for a passing reason; the copy overwrites, so a retry is safe.
copy_in() {
  local out try=1
  while :; do
    if out="$(cpln cp "$1" "$box:$inbox/$2" --org "$ORCA_CPLN_ORG" --gvc "$ORCA_CPLN_SANDBOX_GVC" 2>&1)"; then return 0; fi
    if [ "$try" -ge 3 ] || ! transient "$out"; then printf '%s\n' "$out" >&2; return 1; fi
    log "the sandbox refused the upload for a passing reason; trying again ($try of 2)"
    try=$((try + 1)); sleep 5
  done
}
copy_in "$tmp/repo.bundle" repo.bundle || die "could not copy the repository into sandbox $box"
if [ -n "$ORCA_CPLN_GIT_TOKEN" ]; then
  # The token travels as a file (never in an argument, the environment of a box process or the log).
  (umask 077; printf 'https://x-access-token:%s@%s\n' "$ORCA_CPLN_GIT_TOKEN" "$repo_host" > "$tmp/git-credentials")
  copy_in "$tmp/git-credentials" git-credentials 2>/dev/null || die "could not copy the Git credential into sandbox $box"
fi
rm -rf "$tmp"
# Hand the files to devuser, readable by it alone.
box_exec "chown -R devuser:devuser $inbox; chmod 600 $inbox/*" >/dev/null || die "could not hand the repository to the sandbox's user"

log "[3/4] Installing Orca $orca_version, checking out into $project_root"
install_env="$(jq -n --arg v "$orca_version" --arg sum "$orca_sha256" \
  --arg bundle "$inbox/repo.bundle" --arg root "$project_root" --arg ref "$repo_ref" --arg url "$repo_url" \
  --arg gname "$(git -C "$repo_dir" config user.name 2>/dev/null || true)" --arg gmail "$(git -C "$repo_dir" config user.email 2>/dev/null || true)" \
  --arg cred "$inbox/git-credentials" \
  '{ORCA_VERSION: $v, ORCA_SHA256: $sum, BUNDLE: $bundle, CREDENTIALS: $cred, PROJECT_ROOT: $root, REPO_REF: $ref, REPO_URL: $url, GIT_USER_NAME: $gname, GIT_USER_EMAIL: $gmail}')"
run_step install 1200 'set -eu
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
# The dev sandbox image ships Claude Code and Codex; install them only where an image does not.
missing=""
command -v claude >/dev/null 2>&1 || missing="$missing @anthropic-ai/claude-code"
command -v codex >/dev/null 2>&1 || missing="$missing @openai/codex"
if [ -n "$missing" ]; then npm install -g --no-fund --no-audit --loglevel=error $missing; fi
rm -rf "$PROJECT_ROOT"
git init -q --initial-branch=orca-recipe-unborn "$PROJECT_ROOT"
cd "$PROJECT_ROOT"
git fetch -q --update-head-ok "$BUNDLE" "refs/heads/*:refs/heads/*" "refs/remotes/origin/*:refs/remotes/origin/*" "refs/tags/*:refs/tags/*"
if git show-ref --verify --quiet "refs/heads/$REPO_REF"; then git switch -q "$REPO_REF"; else git checkout -q --detach "$REPO_REF"; fi
rm -f "$BUNDLE"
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
"' "$install_env" || die "could not install Orca in sandbox $box"

if [ -z "$ORCA_CPLN_GIT_TOKEN" ]; then
  log "      pushes from this workspace need ORCA_CPLN_GIT_TOKEN in ~/.config/orca-cpln/cpln.env (a GitHub fine-grained token with Contents read/write on this repo)"
else
  case "$(box_exec "cat $remote_home/.orca-recipe-git 2>/dev/null || true" 2>/dev/null || true)" in
    read-ok*) log "      Git credential from ORCA_CPLN_GIT_TOKEN installed; $repo_host accepted it for reading origin" ;;
    refused*) log "      warning: $repo_host refused ORCA_CPLN_GIT_TOKEN for origin; check that the token covers this repository and has not expired" ;;
    *) log "      warning: could not confirm the Git credential in the sandbox" ;;
  esac
fi

log "[4/4] Starting Orca in the sandbox"
result="$(start_serve "$project_root")"
ok=1
log "Ready: sandbox $box. Sign the agents in once in this workspace: open a terminal in it in Orca and run orca-ide account add --agent claude (or codex)."
printf '%s\n' "$result"
