{{/*
Start script, inline in the container args (it holds no credential). It runs as root, prepares the
home volume, installs the pinned Orca server (checksum verified) and the agent CLIs into it, then
runs `orca-ide serve` as uid 1000 (the image's node user): Claude Code refuses to skip permissions
as root, and a filesystemGroupId would put group bits back on ~/.ssh and the agents' credential
directories on every mount.
*/}}
{{- define "orca.script.start" -}}
set -eu
log() { echo "orca-chart: $*"; }
die() { echo "orca-chart: error: $*" >&2; exit 1; }
H=/home/orca
SRV="$H/.orca-server"
UPATH="$H/.npm-global/bin:$SRV/current/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

for c in git curl tar sha256sum setpriv npm getent su; do
  command -v "$c" >/dev/null 2>&1 || die "$c not found in the image; use a full Debian-based Node image such as node:24.24.0-bookworm (not -slim or -alpine)"
done
[ "$(uname -m)" = x86_64 ] || die "the chart installs the linux-x64 Orca server, and this machine is $(uname -m)"
U="$(getent passwd 1000 | cut -d: -f1)"
[ -n "$U" ] || die "the image has no user with uid 1000 (the node user of the official Node images)"
# Give uid 1000 the volume as its home, so `su - $U` in a connected shell is the server's own user,
# with its agent logins, git credentials and repositories.
sed -i "s#^\($U:[^:]*:1000:[^:]*:[^:]*:\)[^:]*:#\1$H:#" /etc/passwd

# The volume mounts root-owned: hand it to uid 1000, recursively only on the first start.
chown 1000:1000 "$H"
if [ ! -f "$H/.orca-chart-owned" ]; then
  chown -R 1000:1000 "$H"
  touch "$H/.orca-chart-owned"
fi

# A new container cannot have a live Orca holding this profile, so a lock left by the previous
# container is stale; Orca would otherwise refuse to start on a lock from another boot.
rm -f "$H/.config/orca/orcad.lock" "$H"/.config/orca/daemon/daemon-v*.pid 2>/dev/null || true

# The Orca server, unpacked once per version into the volume; a changed orca.sha256 re-verifies.
DEST="$SRV/$ORCA_CHART_VERSION"
if [ ! -x "$DEST/bin/orca-ide" ] || [ "$(cat "$DEST/.chart-sha256" 2>/dev/null || true)" != "$ORCA_CHART_SHA256" ]; then
  url="https://github.com/stablyai/orca/releases/download/v$ORCA_CHART_VERSION/orca-server-linux-x64.tar.gz"
  log "installing the Orca server $ORCA_CHART_VERSION from $url"
  tmp="$(mktemp -d)"
  curl -fsSL --retry 5 --retry-delay 3 -o "$tmp/orca-server.tar.gz" "$url" || die "could not download $url; check orca.version"
  if ! echo "$ORCA_CHART_SHA256  $tmp/orca-server.tar.gz" | sha256sum --check --quiet --strict >/dev/null 2>&1; then
    rm -rf "$tmp"
    die "checksum mismatch for $url: orca.sha256 must be the x64 line of that release's orca-server-sha256sums.txt. Nothing was installed; the server already on the volume is untouched."
  fi
  mkdir -p "$SRV"
  rm -rf "$DEST.partial"
  mkdir -p "$DEST.partial"
  tar -xzf "$tmp/orca-server.tar.gz" -C "$DEST.partial" --strip-components=1
  echo "$ORCA_CHART_SHA256" > "$DEST.partial/.chart-sha256"
  rm -rf "$DEST"
  mv "$DEST.partial" "$DEST"
  rm -rf "$tmp"
  chown -R 1000:1000 "$SRV"
fi
ln -sfn "$DEST" "$SRV/current"
chown -h 1000:1000 "$SRV/current"
# Releases from earlier orca.version values are no longer used.
for d in "$SRV"/*; do
  case "$d" in "$DEST"|"$SRV/current") ;; *) rm -rf "$d" ;; esac
done

# `orca` and `orca-ide` for shells and `cpln workload exec`: they act on the uid-1000 runtime.
cat > /usr/local/bin/orca <<'ORCA_WRAPPER'
#!/bin/sh
export HOME=/home/orca NPM_CONFIG_PREFIX=/home/orca/.npm-global
export PATH="/home/orca/.npm-global/bin:/home/orca/.orca-server/current/bin:$PATH"
if [ "$(id -u)" = 0 ]; then
  exec setpriv --reuid=1000 --regid=1000 --clear-groups /home/orca/.orca-server/current/bin/orca-ide "$@"
fi
exec /home/orca/.orca-server/current/bin/orca-ide "$@"
ORCA_WRAPPER
chmod 755 /usr/local/bin/orca
ln -sf /usr/local/bin/orca /usr/local/bin/orca-ide
# Login shells: uid 1000 gets its agent CLIs first; root gets them appended only, so nothing on the
# volume (writable by uid 1000) can shadow a system command for root.
cat > /etc/profile.d/orca.sh <<'ORCA_PROFILE'
export NPM_CONFIG_PREFIX=/home/orca/.npm-global
if [ "$(id -u)" = 0 ]; then
  export PATH="$PATH:/home/orca/.npm-global/bin:/home/orca/.orca-server/current/bin"
else
  export PATH="/home/orca/.npm-global/bin:/home/orca/.orca-server/current/bin:$PATH"
fi
ORCA_PROFILE

as_user() {
  setpriv --reuid=1000 --regid=1000 --clear-groups \
    env HOME="$H" USER="$U" LOGNAME="$U" SHELL=/bin/bash PATH="$UPATH" NPM_CONFIG_PREFIX="$H/.npm-global" "$@"
}
log "$(as_user "$SRV/current/bin/orca-ide" --version 2>&1 | head -n 1)"

# Agent CLIs (orca.agents), installed once into the volume; they keep themselves up to date after.
for a in $ORCA_CHART_AGENTS; do
  case "$a" in
    claude) pkg=@anthropic-ai/claude-code ;;
    codex) pkg=@openai/codex ;;
    *) continue ;;
  esac
  if [ -x "$H/.npm-global/bin/$a" ]; then
    log "$a is installed"
  else
    log "installing $a ($pkg)"
    (cd "$H" && as_user npm install -g --no-fund --no-audit --loglevel=error "$pkg") \
      || log "warning: could not install $a; the next start tries again"
  fi
done

{{- if .Values.cplnMcp.enabled }}

# The Control Plane MCP server, listed once on the first start so this host's Settings > MCP servers
# offers Sign in for it (the credential is the id Orca stores that login under; nobody is signed in).
# The list is never rewritten after, so a user's edits, removals and login stay.
MCP="$H/.config/orca/mcp-servers/.orca/bot-tools.json"
if [ ! -e "$MCP" ]; then
  id="$(cat /proc/sys/kernel/random/uuid)"
  cred="$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 16)"
  as_user sh -c 'umask 077 && mkdir -p "${1%/*}" && printf "%s\n" "$2" > "$1"' sh "$MCP" \
    "{\"servers\":[{\"id\":\"$id\",\"name\":\"cpln\",\"url\":\"https://mcp.cpln.io/mcp?toolsets=full\",\"transport\":\"http\",\"credential\":\"$cred\"}]}" \
    && log "listed the Control Plane MCP server; sign in under Settings > MCP servers with this server selected" \
    || log "warning: could not list the Control Plane MCP server; the next start tries again"
fi
{{- end }}

W="${CPLN_WORKLOAD##*/}"
{{- if .Values.publicAccess.enabled }}
log "pairing: once the replica is ready, create a link with: cpln workload exec $W --gvc $CPLN_GVC -- orca pair --address wss://${CPLN_GLOBAL_ENDPOINT#https://}"
{{- else }}
log "pairing: once the replica is ready, run cpln port-forward $W 6768:6768 --gvc $CPLN_GVC on your computer, then create a link with: cpln workload exec $W --gvc $CPLN_GVC -- orca pair --address ws://127.0.0.1:6768"
{{- end }}
log "starting orca-ide serve on port 6768"

cd "$H"
# --supervise: this container is the service manager. --force: a supervisor that gave up after
# repeated failures would otherwise refuse every later start, so the container could never recover.
exec setpriv --reuid=1000 --regid=1000 --clear-groups \
  env HOME="$H" USER="$U" LOGNAME="$U" SHELL=/bin/bash PATH="$UPATH" NPM_CONFIG_PREFIX="$H/.npm-global" \
  "$SRV/current/bin/orca-ide" serve --supervise --no-pairing --force --bind 0.0.0.0 --port 6768{{ if .Values.publicAccess.enabled }} --allow-public{{ end }}
{{- end }}
