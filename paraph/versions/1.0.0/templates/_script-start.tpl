{{/*
Container start script. It holds no credential, so it goes inline in the
container args (through paraph.inlineScript) instead of a mounted secret.

1. Restore hand-off. `paraph restore` only writes into an empty database, and
   the live one is never empty, so a portable backup is restored into
   /data/restore while Paraph runs and swapped in here, before Paraph opens the
   database. The user marks a staged restore with /data/restore/READY. The swap
   is two phases, each recorded in a marker file (MOVING-OUT, then MOVING-IN),
   so a start that is interrupted half-way resumes instead of mixing the two
   data sets. The replaced data is kept in /data/replaced-{epoch}.
2. /data is a volume mount, which hides the attachments directory the image
   ships, so it is created here.
3. Public address. Paraph opens documents only from the address in
   PARAPH__APP__PUBLIC_URL. The chart sets it for a custom domain and for a
   private install; otherwise it is the workload's own canonical endpoint,
   which is known only at run time. CPLN_GLOBAL_ENDPOINT is already a full
   https:// URL.
*/}}
{{- define "paraph.script.start" -}}
set -eu
R=/data/restore
if [ -f "$R/READY" ]; then
  if [ -s "$R/paraph.db" ]; then
    echo "/data/replaced-$(date +%s)" > "$R/moving-out.tmp"
    mv "$R/moving-out.tmp" "$R/MOVING-OUT"
    rm -f "$R/READY"
  else
    mv "$R/READY" "$R/READY.rejected"
    echo "paraph-start: restore skipped, $R/paraph.db is missing or empty; the current data is unchanged" >&2
  fi
fi
if [ -f "$R/MOVING-OUT" ]; then
  old=$(cat "$R/MOVING-OUT")
  mkdir -p "$old"
  for n in paraph.db paraph.db-wal paraph.db-shm attachments; do
    if [ -e "/data/$n" ] && [ ! -e "$old/$n" ]; then mv "/data/$n" "$old/$n"; fi
  done
  mv "$R/MOVING-OUT" "$R/MOVING-IN"
fi
if [ -f "$R/MOVING-IN" ]; then
  for n in paraph.db paraph.db-wal paraph.db-shm attachments; do
    if [ -e "$R/$n" ]; then mv "$R/$n" "/data/$n"; fi
  done
  echo "paraph-start: restored the staged backup; the previous data is in $(cat "$R/MOVING-IN")"
  rm -f "$R/MOVING-IN"
fi
mkdir -p /data/attachments
if [ -z "${PARAPH__APP__PUBLIC_URL:-}" ]; then
  PARAPH__APP__PUBLIC_URL="${CPLN_GLOBAL_ENDPOINT%/}"
  export PARAPH__APP__PUBLIC_URL
fi
exec /usr/local/bin/paraph serve
{{- end }}
