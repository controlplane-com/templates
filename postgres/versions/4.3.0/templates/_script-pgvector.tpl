{{/*
pgvector packages for the in-place upgrade (majorUpgrade.enabled) when `image`
is a pgvector/pgvector image (a parent chart running pgvector on this chart),
run by the guard right before the pgautoupgrade entrypoint. That image carries PostgreSQL
but no pgvector, and pg_upgrade loads vector.so on both sides: the new major's
package is installed from the PostgreSQL apt repository, and the old major's is
unpacked into that major's /usr/local-pgNN tree. Both are pinned to the pgvector
version of `image`, the server the release returns to when the upgrade is
turned off, so the converted catalog never names a newer extension than that
server has. A failure holds before anything on the volume changes.
*/}}
{{- define "pg.script.pgvector" -}}
V={{ include "pg.pgvectorVersion" . }}
pkg_ver() { apt-cache madison "$1" 2>/dev/null | awk -v v="$V" '$3 ~ ("^" v "-") {print $3; exit}'; }
ext_fail() {
  {
    echo "[pg-upgrade] HOLDING: could not install pgvector ${V} for the upgrade ($1). PostgreSQL has not been started and nothing on the volume was changed."
    echo "[pg-upgrade] The server needs outbound HTTPS to apt.postgresql.org and deb.debian.org. Last lines of the install log:"
    tail -n 5 /tmp/pg-ext.log
  } > "$G"
  trap 'exit 0' TERM INT
  while :; do cat "$G" >&2; sleep 30 & wait $!; done
}
echo "[pg-upgrade] installing pgvector ${V} for PostgreSQL ${server_major}${data_major:+ and ${data_major}}"
apt-get update -qq > /tmp/pg-ext.log 2>&1 || ext_fail "apt-get update"
n=$(pkg_ver "postgresql-${server_major}-pgvector")
[ -n "$n" ] || ext_fail "no package postgresql-${server_major}-pgvector ${V}"
apt-get install -y -qq --no-install-recommends "postgresql-${server_major}-pgvector=${n}" >> /tmp/pg-ext.log 2>&1 || ext_fail "installing postgresql-${server_major}-pgvector"
if [ -n "${data_major:-}" ] && [ "$data_major" -lt "$server_major" ]; then
  o=$(pkg_ver "postgresql-${data_major}-pgvector")
  [ -n "$o" ] || ext_fail "no package postgresql-${data_major}-pgvector ${V}"
  old_cfg="/usr/local-pg${data_major}/bin/pg_config"
  [ -x "$old_cfg" ] || ext_fail "this image has no PostgreSQL ${data_major}"
  rm -rf /tmp/pg-ext-old && mkdir -p /tmp/pg-ext-old && cd /tmp/pg-ext-old \
    && apt-get download -qq "postgresql-${data_major}-pgvector=${o}" >> /tmp/pg-ext.log 2>&1 \
    && dpkg-deb -x ./*.deb x \
    && cp x/usr/lib/postgresql/${data_major}/lib/vector.so "$("$old_cfg" --pkglibdir)/" \
    && cp x/usr/share/postgresql/${data_major}/extension/vector* "$("$old_cfg" --sharedir)/extension/" \
    || ext_fail "unpacking postgresql-${data_major}-pgvector"
  cd /
fi
echo "[pg-upgrade] pgvector ${V} ready"
{{- end -}}

{{/*
pgvector/pgvector images only: true when `image` is one (any registry prefix).
*/}}
{{- define "pg.isPgvectorImage" -}}
{{- if regexMatch "(^|/)pgvector/pgvector(:|@|$)" (.Values.image | default "" | toString) -}}true{{- end -}}
{{- end -}}

{{/*
The pgvector version of a pgvector `image` (pgvector/pgvector:0.8.7-pg19 → 0.8.7).
pg.validateMajorUpgrade refuses a pgvector image without one while the upgrade is on.
*/}}
{{- define "pg.pgvectorVersion" -}}
{{- regexFind "^[0-9]+\\.[0-9]+\\.[0-9]+" (.Values.image | default "" | toString | splitList ":" | last) -}}
{{- end -}}
