#!/bin/sh
# Build from the pinned public images, then run entirely on loopback.
set -eu
cd "$(dirname "$0")"
tag="qscs-review:4.3.69-$(date +%s)-$$"
docker build --platform linux/amd64 -t "$tag" .
trap 'docker image rm "$tag" >/dev/null' EXIT
docker run --rm --platform linux/amd64 --network none --read-only \
  --cap-drop ALL --security-opt no-new-privileges \
  --tmpfs /tmp:rw,nosuid,nodev,noexec,mode=1777,size=2g \
  --tmpfs /limited:rw,nosuid,nodev,noexec,mode=1777,size=64m \
  "$tag" "$@"
