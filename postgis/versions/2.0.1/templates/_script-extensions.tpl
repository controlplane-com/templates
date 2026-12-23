{{/*
PostGIS packages for the in-place upgrade (majorUpgrade.enabled), run by the
guard right before the pgautoupgrade entrypoint. That image carries PostgreSQL
but no PostGIS, and pg_upgrade loads the PostGIS libraries on both sides: the
new major's packages (with their GEOS/PROJ/GDAL dependencies) are installed
from the PostgreSQL apt repository, and the old major's are unpacked into that
major's /usr/local-pgNN tree, where they use the same system libraries. Both
are pinned to the PostGIS series of `image` (postgis/postgis:19-3.7 → 3.7),
the server the release returns to when the upgrade is turned off. A failure
holds before anything on the volume changes.
*/}}
{{- define "postgis.script.extensions" -}}
V={{ include "postgis.imageExtVersion" . }}
pkg_ver() { apt-cache madison "$1" 2>/dev/null | awk -v v="$V" '$3 ~ ("^" v "[.]") {print $3; exit}'; }
ext_fail() {
  {
    echo "[pg-upgrade] HOLDING: could not install PostGIS ${V} for the upgrade ($1). PostgreSQL has not been started and nothing on the volume was changed."
    echo "[pg-upgrade] The server needs outbound HTTPS to apt.postgresql.org and deb.debian.org. Last lines of the install log:"
    tail -n 5 /tmp/pg-ext.log
  } > "$G"
  trap 'exit 0' TERM INT
  while :; do cat "$G" >&2; sleep 30 & wait $!; done
}
echo "[pg-upgrade] installing PostGIS ${V} for PostgreSQL ${server_major}${data_major:+ and ${data_major}}"
apt-get update -qq > /tmp/pg-ext.log 2>&1 || ext_fail "apt-get update"
n=$(pkg_ver "postgresql-${server_major}-postgis-3")
[ -n "$n" ] || ext_fail "no package postgresql-${server_major}-postgis-3 ${V}"
apt-get install -y -qq --no-install-recommends "postgresql-${server_major}-postgis-3=${n}" "postgresql-${server_major}-postgis-3-scripts=${n}" >> /tmp/pg-ext.log 2>&1 || ext_fail "installing postgresql-${server_major}-postgis-3"
if [ -n "${data_major:-}" ] && [ "$data_major" -lt "$server_major" ]; then
  o=$(pkg_ver "postgresql-${data_major}-postgis-3")
  [ -n "$o" ] || ext_fail "no package postgresql-${data_major}-postgis-3 ${V}"
  old_cfg="/usr/local-pg${data_major}/bin/pg_config"
  [ -x "$old_cfg" ] || ext_fail "this image has no PostgreSQL ${data_major}"
  rm -rf /tmp/pg-ext-old && mkdir -p /tmp/pg-ext-old && cd /tmp/pg-ext-old \
    && apt-get download -qq "postgresql-${data_major}-postgis-3=${o}" "postgresql-${data_major}-postgis-3-scripts=${o}" >> /tmp/pg-ext.log 2>&1 \
    && dpkg-deb -x ./postgresql-${data_major}-postgis-3_*.deb x \
    && dpkg-deb -x ./postgresql-${data_major}-postgis-3-scripts_*.deb x \
    && cp -a x/usr/lib/postgresql/${data_major}/lib/. "$("$old_cfg" --pkglibdir)/" \
    && cp -a x/usr/share/postgresql/${data_major}/extension/. "$("$old_cfg" --sharedir)/extension/" \
    || ext_fail "unpacking postgresql-${data_major}-postgis-3"
  cd /
fi
echo "[pg-upgrade] PostGIS ${V} ready"
{{- end -}}

{{/*
The PostGIS series of `image` (postgis/postgis:19-3.7 → 3.7).
postgis.validateMajorUpgrade refuses an image without one while the upgrade is on.
*/}}
{{- define "postgis.imageExtVersion" -}}
{{- regexFind "[0-9]+\\.[0-9]+" (regexFind "-[0-9]+\\.[0-9]+" (.Values.image | default "" | toString | splitList ":" | last)) -}}
{{- end -}}
