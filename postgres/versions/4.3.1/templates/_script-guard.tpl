{{/*
Major-version boot guard for the postgres container. It runs BEFORE
docker-entrypoint.sh touches PGDATA: when the data directory was created by a
different PostgreSQL major than the image runs, it does not start PostgreSQL and
does not change the volume. It writes the fix to /tmp/pg-major-guard and repeats
it on stderr every 30 s (the readiness probe also prints it and fails). An empty
data directory, a matching major, or a server major it cannot read all pass
straight to the stock entrypoint, so PostgreSQL stays PID 1.

With majorUpgrade.enabled the container runs the pgautoupgrade image instead,
and the guard lets OLDER data through: that image's entrypoint converts it to
its own major in place (pg_upgrade --link) and then serves it. Newer data is
still refused. See "pg.script.majorUpgrade" below.

Rendered into the container args through "pg.inlineArg", which doubles every `$`
(container args expand $(VAR) and collapse $$).
*/}}
{{- define "pg.script.guard" -}}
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
      echo "[pg-guard]   cpln helm upgrade {{ .Release.Name }} <chart> --gvc {{ .Values.global.cpln.gvc }} -f <your values> --set {{ .Values.upgradeHint.imageKey | replace "\"" "\\\"" }}={{ .Values.upgradeHint.pinImage | replace "{major}" "${data_major}" | replace "\"" "\\\"" }}"
      echo "[pg-guard]   (console: {{ .Values.upgradeHint.consoleField | replace "\"" "\\\"" }} = {{ .Values.upgradeHint.pinImage | replace "{major}" "${data_major}" | replace "\"" "\\\"" }})"
      echo "[pg-guard] Keep {{ .Values.upgradeHint.imageKey | replace "\"" "\\\"" }}: {{ .Values.upgradeHint.pinImage | replace "{major}" "${data_major}" | replace "\"" "\\\"" }} in your values for every later upgrade."
      echo "[pg-guard] To move this data to PostgreSQL ${server_major}: {{ .Values.upgradeHint.moveHow | replace "\"" "\\\"" }} ({{ .Values.upgradeHint.readme | replace "\"" "\\\"" }})."
    } > "$G"
    trap 'exit 0' TERM INT
    while :; do cat "$G" >&2; sleep 30 & wait $!; done
  fi
fi
{{- if .Values.majorUpgrade.enabled }}
{{ include "pg.script.majorUpgrade" . }}
{{- if include "pg.isPgvectorImage" . }}
{{ include "pg.script.pgvector" . }}
{{- end }}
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
{{- define "pg.script.majorUpgrade" -}}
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
# Skip the post-upgrade reindex: the data keeps its original collation versions,
# and the server it moves to next runs on the same OS release.
export PGAUTO_REINDEX=no
{{- end -}}

{{/*
A script as ONE container arg: every `$` doubled, then JSON-quoted (a valid YAML
double-quoted scalar). Proven live on the PostgreSQL 19 spike.
*/}}
{{- define "pg.inlineArg" -}}
{{- . | replace "$" "$$" | toJson -}}
{{- end -}}
