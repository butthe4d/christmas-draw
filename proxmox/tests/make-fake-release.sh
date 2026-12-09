#!/usr/bin/env bash
# make-fake-release.sh TAG OUTDIR [broken]
# Builds a christmas-draw release for the test harness in the layout the lib
# reads through file:// URLs:
#   OUTDIR/download/TAG/christmas-draw_linux_<arch>, OUTDIR/download/TAG/SHA256SUMS
#   OUTDIR/raw/TAG/config.example.yaml, OUTDIR/raw/TAG/proxmox/...
# "broken" makes a binary that answers `version` but exits 1 on anything else
# (an update to it must be rolled back). It does not touch OUTDIR/api: the
# tests choose which tag is "latest".
set -euo pipefail
tag="$1" out="$2" kind="${3:-good}"
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
arch="${CDR_TEST_ARCH:-amd64}"
dl="$out/download/$tag"
mkdir -p "$dl" "$out/raw/$tag"
if [[ "$kind" == broken ]]; then
  printf '#!/bin/sh\n[ "$1" = version ] && { echo %s; exit 0; }\necho "broken build" >&2\nexit 1\n' "$tag" >"$dl/christmas-draw_linux_$arch"
  chmod 755 "$dl/christmas-draw_linux_$arch"
else
  (cd "$repo" && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -trimpath \
    -ldflags "-s -w -X main.version=$tag" -o "$dl/christmas-draw_linux_$arch" ./cmd/christmas-draw)
fi
(cd "$dl" && sha256sum "christmas-draw_linux_$arch" >SHA256SUMS)
cp "$repo/config.example.yaml" "$out/raw/$tag/config.example.yaml"
cp -r "$repo/proxmox" "$out/raw/$tag/proxmox"
