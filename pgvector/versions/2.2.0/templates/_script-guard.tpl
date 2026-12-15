{{/*
Major-version guard: the container's start script. It runs BEFORE
docker-entrypoint.sh touches PGDATA. When the data directory was created by a
different PostgreSQL major than the image runs, PostgreSQL is not started and
nothing on the volume is changed: the script writes the refusal to
/tmp/pg-major-guard (which the readiness probe reports) and repeats it in the
logs every 30 s until the container is stopped. An empty data directory, or a
matching major, goes straight to the image's own entrypoint.

With majorUpgrade.enabled the container runs the pgautoupgrade image instead,
and the guard lets OLDER data through: that image's entrypoint converts it to
its own major in place (pg_upgrade --link) and then serves it. Newer data is
still refused. The extension's packages for both majors are installed first.

Rendered inline through pgvector.inlineScript, which doubles every `$`, because
the platform expands $(VAR) and collapses $$ in container args.
*/}}
{{- define "pgvector.guardScript" -}}
set -u
G=/tmp/pg-major-guard
rm -f "$G"
server_major=$(postgres -V 2>/dev/null | sed -nE 's/^postgres \(PostgreSQL\) ([0-9]+).*/\1/p')
[ -n "$server_major" ] || server_major="${PG_MAJOR:-}"
{{- if not .Values.majorUpgrade.enabled }}
if [ -f "$PGDATA/upgrade_in_progress.lock" ]; then
  {
    echo "[pg-guard] HOLDING: an in-place major upgrade (majorUpgrade.enabled) has not finished on this volume, and PostgreSQL has not been started."
    echo "[pg-guard] If the upgrade stopped part-way, put the original files back as in \"If the upgrade is interrupted\" ({{ .Values.upgradeHint.readme | replace "\"" "\\\"" }}); this server starts by itself once the lock file is gone."
  } > "$G"
  trap 'exit 0' TERM INT
  n=0
  while [ -f "$PGDATA/upgrade_in_progress.lock" ]; do
    [ $((n % 6)) -eq 0 ] && cat "$G" >&2
    n=$((n + 1)); sleep 5 & wait $!
  done
  trap - TERM INT
  rm -f "$G"
  echo "[pg-guard] The upgrade lock is gone; starting."
fi
{{- end }}
if [ -z "$server_major" ]; then
  echo "[pg-guard] WARNING: could not read the server's major version; skipping the data-directory check." >&2
elif [ -s "$PGDATA/PG_VERSION" ]; then
  data_major=$(tr -dc '0-9' < "$PGDATA/PG_VERSION")
  {{- if .Values.majorUpgrade.enabled }}
  if [ -n "$data_major" ] && [ "$data_major" -lt "$server_major" ]; then
    echo "[pg-upgrade] majorUpgrade is on: converting this PostgreSQL ${data_major} data directory to PostgreSQL ${server_major} in place."
  elif [ -n "$data_major" ] && [ "$data_major" != "$server_major" ]; then
  {{- else }}
  if [ -n "$data_major" ] && [ "$data_major" != "$server_major" ]; then
  {{- end }}
    {
      echo "[pg-guard] REFUSING TO START: the data directory was created by PostgreSQL ${data_major}, but this image (${CPLN_IMAGE:-unknown}) runs PostgreSQL ${server_major}."
      echo "[pg-guard] PostgreSQL has NOT been started and nothing on the volume was changed. Your data is intact."
      echo "[pg-guard] FIX: run your upgrade again with the image pinned to PostgreSQL ${data_major}:"
      echo "[pg-guard]   cpln helm upgrade {{ .Release.Name }} <chart> --gvc {{ .Values.global.cpln.gvc }} -f <your values> --set {{ .Values.upgradeHint.imageKey | replace "\"" "\\\"" }}=pgvector/pgvector:0.8.7-pg${data_major}"
      echo "[pg-guard]   (console: {{ .Values.upgradeHint.consoleField | replace "\"" "\\\"" }} = pgvector/pgvector:0.8.7-pg${data_major})"
      echo "[pg-guard] Keep {{ .Values.upgradeHint.imageKey | replace "\"" "\\\"" }}: pgvector/pgvector:0.8.7-pg${data_major} in your values for every later upgrade."
      echo "[pg-guard] To move this data to PostgreSQL ${server_major}: {{ .Values.upgradeHint.moveHow | replace "\"" "\\\"" }} ({{ .Values.upgradeHint.readme | replace "\"" "\\\"" }})."
    } > "$G"
    trap 'exit 0' TERM INT
    while :; do cat "$G" >&2; sleep 30 & wait $!; done
  fi
fi
{{- if .Values.majorUpgrade.enabled }}
{{ include "pgvector.script.majorUpgrade" . }}
{{ include "pgvector.script.extensions" . }}
{{- end }}
exec docker-entrypoint.sh postgres
{{- end -}}

{{/*
Runs only with majorUpgrade.enabled, right before the pgautoupgrade entrypoint.
That entrypoint marks a running upgrade with $PGDATA/upgrade_in_progress.lock
and, while the file exists, refuses to start at all. The readiness probe passes
while it exists, so the platform's startup kill cannot interrupt an upgrade. If
something else does (an OOM kill, a node loss), the lock is cleared here only
when the conversion had finished: PG_VERSION already names the new major and
the old/ and new/ working directories are gone. Any other leftover state is
held with the recovery steps, because the original data is then in $PGDATA/old.
*/}}
{{- define "pgvector.script.majorUpgrade" -}}
L="$PGDATA/upgrade_in_progress.lock"
if [ -f "$L" ]; then
  now_major=$(tr -dc '0-9' < "$PGDATA/PG_VERSION" 2>/dev/null || true)
  if [ "$now_major" = "$server_major" ] && [ ! -e "$PGDATA/old" ] && [ ! -e "$PGDATA/new" ]; then
    echo "[pg-upgrade] An earlier upgrade was interrupted after its data was converted to PostgreSQL ${server_major}; clearing its lock and starting."
    rm -f "$L"
  else
    {
      echo "[pg-upgrade] HOLDING: an earlier in-place upgrade was interrupted before it finished, and PostgreSQL has not been started."
      echo "[pg-upgrade] The original data is in ${PGDATA}/old. Turn majorUpgrade.enabled off first, then follow \"If the upgrade is interrupted\" ({{ .Values.upgradeHint.readme | replace "\"" "\\\"" }})."
    } > "$G"
    trap 'exit 0' TERM INT
    while :; do cat "$G" >&2; sleep 30 & wait $!; done
  fi
fi
# No reindex after the conversion: the indexes keep the collation of the OS they
# were built on, and the release returns to that image when the upgrade is off.
export PGAUTO_REINDEX=no
{{- end -}}

{{/*
An inline container script: every `$` doubled, JSON-quoted for a YAML scalar.
*/}}
{{- define "pgvector.inlineScript" -}}
{{- . | replace "$" "$$" | toJson -}}
{{- end -}}
