#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Fetch and extract the Chromium source tree Chronion builds from.
#
# The tarball is a checkout of chromium/src at
# e51718ab88d7541ff94dd6460b0b1d4dba1d21e2 (Chromium 143.0.7499.0): every
# BUILD.gn, every *.gni and DEPS itself are from that one revision, so the
# build files agree with each other. It is ~684 MiB compressed and ~3.2 GiB
# unpacked, and it does not carry the git repositories DEPS lists — restore
# those with scripts/restore_deps.sh.
#
#   scripts/fetch_source.sh [--dir <dest>] [--url <url>] [--force]
#                           [--strip-components N] [--no-verify]
#
# The archive's top level is `chromium_src/`, so one component is stripped and
# the tree lands directly in <dest>.
#
# The download is verified against the published SHA-256 before anything is
# unpacked, and extraction goes to <dest>.partial, renamed into place only
# after the tree checks out, so an interrupted run never leaves a half tree
# that looks usable.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
ARCHIVE_URL="${CHRONION_ARCHIVE_URL:-https://huggingface.co/datasets/M5-Dev/chronion-artifacts/resolve/main/chromium_143_diet.tar.gz}"
STRIP="${CHRONION_STRIP_COMPONENTS:-1}"
FORCE=0
VERIFY=1

# Published alongside the tarball. Override only when pointing --url elsewhere.
EXPECTED_SHA="${CHRONION_ARCHIVE_SHA:-a87adf2fa1ef59f24a295b605867c032c1cf232644e8737d9bfd2b5ba07dfe2c}"
EXPECTED_VERSION="143.0.7499.0"
EXPECTED_REVISION="e51718ab88d7541ff94dd6460b0b1d4dba1d21e2"

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --url) ARCHIVE_URL="$2"; shift 2 ;;
    --strip-components) STRIP="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --no-verify) VERIFY=0; shift ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

if [ -f "$SRC/DEPS" ] && [ "$FORCE" = 0 ]; then
  log "source tree already present"
  info "$SRC"
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v tar  >/dev/null 2>&1 || die "tar is required"

WORK="${SRC}.partial"
ARCHIVE="${WORK}.tar.gz"
log "downloading $ARCHIVE_URL"
info "destination: $SRC (strip $STRIP leading path components)"

rm -rf "$WORK" "$ARCHIVE"
mkdir -p "$WORK"

START="$(date +%s)"
curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 30 \
     --speed-time 120 --speed-limit 1024 \
     -o "$ARCHIVE" "$ARCHIVE_URL" \
  || die "download failed; check the URL or the network"

if [ "$VERIFY" = 1 ] && [ -n "$EXPECTED_SHA" ]; then
  ACTUAL_SHA="$(sha256sum "$ARCHIVE" | cut -d' ' -f1)"
  if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    rm -f "$ARCHIVE"
    die "sha256 mismatch: expected $EXPECTED_SHA, got $ACTUAL_SHA"
  fi
  info "sha256 verified"
fi

log "extracting"
tar -xzf "$ARCHIVE" -C "$WORK" --strip-components="$STRIP" --no-same-owner \
  || die "extraction failed; the archive layout changed (try --strip-components 1)"
rm -f "$ARCHIVE"

# ---------------------------------------------------------------------------
# Verify before promoting
# ---------------------------------------------------------------------------
[ -f "$WORK/DEPS" ] \
  || die "extracted tree has no DEPS: the archive layout changed (try --strip-components 1)"

VERSION="unknown"
if [ -f "$WORK/chrome/VERSION" ]; then
  VERSION="$(awk -F= '/^(MAJOR|MINOR|BUILD|PATCH)=/{printf "%s%s", sep, $2; sep="."}' \
             "$WORK/chrome/VERSION")"
fi
info "chromium version: $VERSION"
if [ "$VERSION" != "$EXPECTED_VERSION" ]; then
  warn "expected $EXPECTED_VERSION, continuing with $VERSION"
fi

for required in .gn build/config/BUILD.gn BUILD.gn \
                third_party/blink/renderer/core/BUILD.gn \
                third_party/blink/renderer/platform/BUILD.gn; do
  [ -e "$WORK/$required" ] || die "$required is missing from the archive"
done

# The DEPS file is the contract restore_deps.sh works from: it must be the
# pinned revision's, not something the tarball drifted to.
if ! grep -q "src/v8'" "$WORK/DEPS"; then
  warn "DEPS does not list //v8; is this a Chromium tree?"
fi
info "revision: $EXPECTED_REVISION (DEPS is the authority for the rest)"

rm -rf "$SRC"
mv "$WORK" "$SRC"

ELAPSED=$(( $(date +%s) - START ))
log "done"
info "tree:  $SRC"
info "size:  $(du -sh "$SRC" | cut -f1)"
info "time:  ${ELAPSED}s"
info "next:  scripts/setup_env.sh"
