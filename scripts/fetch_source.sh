#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Fetch and extract the pruned Chromium core archive.
#
# The archive is ~430 MiB compressed and expands to ~1.8 GiB. It is extracted
# straight from the HTTP stream, so no intermediate tarball is ever written.
#
#   scripts/fetch_source.sh [--dir <dest>] [--url <url>] [--force]
#                           [--strip-components N] [--keep-partial]
#
# The archive's top level is `webgtk_core/chromium/`, so two path components
# are stripped by default and the tree lands directly in <dest>.
#
# Extraction goes to <dest>.partial first and is renamed into place only after
# the tree is verified, so an interrupted run never leaves a half tree that
# looks usable.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
ARCHIVE_URL="${CHRONION_ARCHIVE_URL:-https://huggingface.co/datasets/M5-Dev/webgtk-chromium-diet/resolve/main/webgtk_core_draft.tar.gz}"
STRIP="${CHRONION_STRIP_COMPONENTS:-2}"
FORCE=0
KEEP_PARTIAL=0

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --url) ARCHIVE_URL="$2"; shift 2 ;;
    --strip-components) STRIP="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --keep-partial) KEEP_PARTIAL=1; shift ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

EXPECTED_VERSION="143.0.7499.0"

if [ -f "$SRC/DEPS" ] && [ "$FORCE" = 0 ]; then
  log "source tree already present"
  info "$SRC"
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar  >/dev/null 2>&1 || die "tar is required"

PARTIAL="${SRC}.partial"
log "streaming $ARCHIVE_URL"
info "destination: $SRC (strip $STRIP leading path components)"

rm -rf "$PARTIAL"
mkdir -p "$PARTIAL"

START="$(date +%s)"
set +e
curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 30 \
     --speed-time 120 --speed-limit 1024 \
     "$ARCHIVE_URL" \
  | tar -xz -C "$PARTIAL" --strip-components="$STRIP" --no-same-owner
STATUS=("${PIPESTATUS[@]}")
set -e

if [ "${STATUS[0]}" != 0 ]; then
  [ "$KEEP_PARTIAL" = 1 ] || rm -rf "$PARTIAL"
  die "download failed (curl exit ${STATUS[0]}); check the URL or network"
fi
if [ "${STATUS[1]}" != 0 ]; then
  [ "$KEEP_PARTIAL" = 1 ] || rm -rf "$PARTIAL"
  die "extraction failed (tar exit ${STATUS[1]}); archive layout changed?"
fi

# ---------------------------------------------------------------------------
# Verify before promoting
# ---------------------------------------------------------------------------
[ -f "$PARTIAL/DEPS" ] \
  || die "extracted tree has no DEPS: the archive layout changed (try --strip-components 1)"

VERSION="unknown"
if [ -f "$PARTIAL/chrome/VERSION" ]; then
  VERSION="$(awk -F= '/^(MAJOR|MINOR|BUILD|PATCH)=/{printf "%s%s", sep, $2; sep="."}' \
             "$PARTIAL/chrome/VERSION")"
fi
info "chromium version: $VERSION"
if [ "$VERSION" != "$EXPECTED_VERSION" ]; then
  printf '    warning: expected %s, continuing with %s\n' \
    "$EXPECTED_VERSION" "$VERSION" >&2
fi

[ -f "$PARTIAL/third_party/blink/renderer/webgtk/BUILD.gn" ] \
  || printf '    warning: //third_party/blink/renderer/webgtk is missing\n' >&2

rm -rf "$SRC"
mv "$PARTIAL" "$SRC"

ELAPSED=$(( $(date +%s) - START ))
log "done"
info "tree:  $SRC"
info "size:  $(du -sh "$SRC" | cut -f1)"
info "time:  ${ELAPSED}s"
info "next:  scripts/setup_env.sh"
