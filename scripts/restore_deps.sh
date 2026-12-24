#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Restore the dependencies the prune removed, at the revisions the tree pins.
#
# The archive keeps every BUILD.gn and DEPS but ships empty `src/` directories
# for git dependencies, drops the CIPD/GCS tools, and removes a few plain
# files. GN validates `sources` lists, so a missing file aborts `gn gen` even
# when the target is never built.
#
# Every revision below is the one recorded in the archive's own DEPS, which is
# *not* the DEPS at tag 143.0.7499.0: the archive's deps were rolled after the
# tag. Using the tree's pins keeps BUILD.gn assumptions valid.
#
#   scripts/restore_deps.sh [--dir <chromium-src>] [--only a,b] [--force]
#                           [--verify] [--list]
#
#   --only     restore just the named items (see --list)
#   --force    re-download even when the sentinel file is present
#   --verify   check sentinels only; no network access
#   --mojoms-only  run only the missing-.mojom pass (used after the GN stubs)
#
# Downloads use gitiles `+archive` tarballs, which stream a single revision
# without a .git directory, and are retried before failing.
#
# item: build-files
# item: boringssl
# item: protobuf-javascript
# item: typ
# item: libdrm
# item: wayland
# item: wayland-protocols
# item: wayland-protocols-kde
# item: highway
# item: wuffs
# item: libwebp
# item: freetype
# item: fontconfig
# item: fp16
# item: dragonbox
# item: fast-float
# item: lss
# item: llvm-libclang
# item: base-headers
# item: base-test
# item: histograms-memory
# item: histograms-sql
# item: histograms-ui
# item: v8-torque-test
# item: commerce-mojom
# item: mojom-sources
# item: exo-protocol
# item: private-metrics
# item: testing-variations
# item: federated-compute
# item: metrics-tables
# item: flatbuffers
# item: protobuf
# item: search-engines-data
# item: blink-idl
# item: blink-idl-gaps
# item: tflite-schema
# item: xla-tsl-protos
# item: libphonenumber
# item: components
# item: cc

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
FORCE=0
VERIFY_ONLY=0
MOJOMS_ONLY=0
ONLY=""

# Canonical build-file snapshot: `.gn`, every BUILD.gn/*.gni, DEPS, build/,
# build_overrides/ and buildtools/ at the pinned commit. It replaces the pruned
# archive's partial set, so the graph is the upstream one before anything else
# runs and apply_patches.sh has a stable base to patch.
BUILD_FILES_URL="${CHRONION_BUILD_FILES_URL:-https://huggingface.co/datasets/M5-Dev/chronion-artifacts/resolve/main/chromium_143_build_files.tar.gz}"

CHROMIUM_GITILES="https://chromium.googlesource.com/chromium/src"
CHROMIUM_TAG="refs/tags/143.0.7499.0"
# Plain files come from the tag, matching the archive's own DEPS pins.
CHROMIUM_REF="${CHRONION_RESTORE_REF:-$CHROMIUM_TAG}"
# .mojom files are the exception. The archive's WebUI TypeScript is newer than
# the tag: ui/webui/resources/cr_components/composebox/common.ts imports
# TabAttachmentSource, DriveUploadError, ContextUploadErrorType and
# ContextUploadStatus, which searchbox.mojom and composebox_query.mojom only
# gained after 143.0.7499.0, so restoring them at the tag makes the tsc run fail
# with TS2305 for each. Read main first there and fall back to the tag.
CHROMIUM_MOJOM_REF="${CHRONION_MOJOM_REF:-refs/heads/main}"
V8_REV="06922cab003d2f42eb58ed52762da52913536771"

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --force) FORCE=1; shift ;;
    --verify) VERIFY_ONLY=1; shift ;;
    --list) sed -n 's/^# item: //p' "$0"; exit 0 ;;
    --mojoms-only) MOJOMS_ONLY=1; ONLY="mojom-sources"; shift ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$SRC/DEPS" ] || die "no Chromium tree at $SRC (run scripts/fetch_source.sh first)"

MISSING=0
RESTORED=0
PRESENT=0

selected() {
  [ -z "$ONLY" ] && return 0
  case ",$ONLY," in
    *",$1,"*) return 0 ;;
    *) return 1 ;;
  esac
}

# Run a restore step only when its item is selected. Written as a function so
# a skipped item does not leave a failing `&&` chain behind under errexit.
maybe() {
  local item="$1"
  shift
  if selected "$item"; then
    "$@"
  fi
}

download() {
  local url="$1" out="$2" want="${3:-}" attempt got code
  local tmp="$out.part"
  if [ -n "$want" ] && [ -f "$out" ] \
     && [ "$(sha256sum "$out" | cut -d' ' -f1)" = "$want" ]; then
    return 0
  fi
  for attempt in 1 2 3 4; do
    code="$(curl -sSL --retry 2 --retry-delay 2 --connect-timeout 20 --max-time 900 \
      -o "$tmp" -w '%{http_code}' "$url")" || code=000
    if [ "$code" = 200 ]; then
      if [ -n "$want" ]; then
        got="$(sha256sum "$tmp" | cut -d' ' -f1)"
        if [ "$got" != "$want" ]; then
          warn "sha256 mismatch for $url (got $got), retrying"
          rm -f "$tmp"
          sleep $((attempt * 3))
          continue
        fi
      fi
      mv "$tmp" "$out"
      return 0
    fi
    if [ "$code" = 404 ]; then
      rm -f "$tmp"
      if [ "${SOFT:-0}" = 1 ]; then
        warn "no such path upstream: $url"
        return 1
      fi
      die "404 for $url"
    fi
    warn "download attempt $attempt failed: $url (http $code)"
    sleep $((attempt * 3))
  done
  rm -f "$tmp"
  if [ "${SOFT:-0}" = 1 ]; then
    warn "could not download $url"
    return 1
  fi
  die "could not download $url"
}

# deps_archive_url <deps-relative-path>
# Print the gitiles +archive URL for the revision the tree's own DEPS pins.
# Prints nothing when the entry cannot be parsed, so callers can fall back to a
# known-good revision.
deps_archive_url() {
  python3 - "$SRC/DEPS" "$1" <<'PY'
import re
import sys

deps_path, target = sys.argv[1], sys.argv[2]
try:
    text = open(deps_path, encoding='utf-8', errors='ignore').read()
except OSError:
    sys.exit(1)

key = "'src/%s'" % target
start = text.find(key)
if start < 0:
    sys.exit(1)
end = text.find("\n  '", start + len(key))
block = text[start:end if end > 0 else start + 800]

revision = re.search(r"[0-9a-f]{40}", block)
repo = re.search(r"Var\('(?:chromium_git|chromium_url)'\)\s*\+\s*'([^']+)'", block)
if not revision or not repo:
    sys.exit(1)

path = repo.group(1)
if path.endswith('.git'):
    path = path[:-4]
print('https://chromium.googlesource.com%s/+archive/%s.tar.gz'
      % (path, revision.group(0)))
PY
}

# restore_deps_repo <item> <deps-path> <dest> <sentinel> <fallback-url>
# Like restore_repo, but takes the archive URL from the tree's DEPS when it can.
restore_deps_repo() {
  local item="$1" deps_path="$2" dest="$3" sentinel="$4" fallback="$5" url
  url="$(deps_archive_url "$deps_path" || true)"
  if [ -z "$url" ]; then
    url="$fallback"
  fi
  restore_repo "$item" "$url" "$dest" "$sentinel"
}

# restore_repo <item> <url> <dest> <sentinel> [extra tar args...]
restore_repo() {
  local item="$1" url="$2" dest="$3" sentinel="$4"
  shift 4
  local dest_abs="$SRC/$dest" tmp

  if [ -e "$dest_abs/$sentinel" ] && [ "$FORCE" = 0 ] && [ "${FORCE_ITEM:-0}" = 0 ]; then
    info "present  $item"
    PRESENT=$((PRESENT + 1))
    return 0
  fi
  if [ "$VERIFY_ONLY" = 1 ]; then
    warn "missing  $item ($dest/$sentinel)"
    MISSING=$((MISSING + 1))
    return 0
  fi

  tmp="$(mktemp -d)"
  download "$url" "$tmp/archive.tar.gz" || { rm -rf "$tmp"; return 1; }
  if ! gzip -t "$tmp/archive.tar.gz" 2>/dev/null; then
    if [ "${SOFT:-0}" = 1 ]; then
      rm -rf "$tmp"
      warn "$item: no archive at $url"
      return 1
    fi
    die "$item: response is not a gzip tarball (bad revision or URL?)"
  fi
  mkdir -p "$dest_abs"
  if [ "${OVERWRITE_SOURCES:-0}" = 1 ]; then
    # Replace the checkout's sources, headers and data with the archive's, but
    # keep the tree's BUILD.gn files: Chromium patches those to fit its own
    # build, and upstream's copy references variables it never defines.
    mkdir -p "$tmp/tree"
    tar -xzf "$tmp/archive.tar.gz" -C "$tmp/tree" "$@"
    ( cd "$tmp/tree" && find . -name BUILD.gn -type f | while IFS= read -r f; do
        if [ -e "$dest_abs/$f" ]; then rm -f "$tmp/tree/$f"; fi
      done )
    cp -rf "$tmp/tree/." "$dest_abs/"
  elif [ "${MISSING_ONLY:-0}" = 1 ]; then
    # The checkout is often newer than the archive, so only fill the gaps and
    # never replace a file the tree already has.
    mkdir -p "$tmp/tree"
    tar -xzf "$tmp/archive.tar.gz" -C "$tmp/tree" "$@"
    cp -rn "$tmp/tree/." "$dest_abs/"
  else
    tar -xzf "$tmp/archive.tar.gz" -C "$dest_abs" "$@"
  fi
  rm -rf "$tmp"
  if [ ! -e "$dest_abs/$sentinel" ]; then
    if [ "${SOFT:-0}" = 1 ]; then
      warn "$item: $dest/$sentinel is not in the archive"
      return 1
    fi
    die "$item: $dest/$sentinel is still missing after extraction"
  fi
  info "restored $item -> $dest"
  RESTORED=$((RESTORED + 1))
}

# restore_raw <item> <url> <dest-relative-path>
# gitiles returns base64 for ?format=TEXT.
restore_raw() {
  local item="$1" url="$2" dest="$3"
  local dest_abs="$SRC/$dest" tmp

  if [ -s "$dest_abs" ] && [ "$FORCE" = 0 ]; then
    info "present  $item"
    PRESENT=$((PRESENT + 1))
    return 0
  fi
  if [ "$VERIFY_ONLY" = 1 ]; then
    warn "missing  $item ($dest)"
    MISSING=$((MISSING + 1))
    return 0
  fi

  tmp="$(mktemp)"
  download "$url" "$tmp.raw"
  if ! base64 -d < "$tmp.raw" > "$tmp" 2>/dev/null; then
    die "$item: could not decode base64 from $url"
  fi
  rm -f "$tmp.raw"
  [ -s "$tmp" ] || die "$item: decoded file is empty"
  if head -c 64 "$tmp" | grep -qi '<!doctype\|<html'; then
    die "$item: server returned an HTML error page"
  fi
  mkdir -p "$(dirname "$dest_abs")"
  mv "$tmp" "$dest_abs"
  info "restored $item -> $dest"
  RESTORED=$((RESTORED + 1))
}

# restore_build_files
# Fill in the build files the prune dropped, from the canonical snapshot. The
# snapshot holds `.gn`, every `BUILD.gn`/`*.gni`, `DEPS`, `build/`,
# `build_overrides/` and `buildtools/` at the pinned commit, and it never
# carries sources, so Chronion's own layer under
# `third_party/blink/renderer/webgtk/` is untouched. Runs before
# `apply_patches.sh`, which then patches a complete graph.
restore_build_files() {
  local marker="$SRC/.chronion-build-files"

  # Off by default: the snapshot's files are newer than the archive's, and the
  # two cannot be mixed freely (see the notes in README on mojom and on the
  # directory-local .gni files). Set CHRONION_BUILD_FILES=1 to run it.
  if [ "${CHRONION_BUILD_FILES:-0}" != 1 ]; then
    info "skipped  build-files (set CHRONION_BUILD_FILES=1 to overlay)"
    return 0
  fi

  if [ -f "$marker" ] && [ "$FORCE" = 0 ] && [ "${FORCE_ITEM:-0}" = 0 ]; then
    info "present  build-files ($(cat "$marker"))"
    PRESENT=$((PRESENT + 1))
    return 0
  fi
  if [ "$VERIFY_ONLY" = 1 ]; then
    warn "missing  build-files ($marker)"
    MISSING=$((MISSING + 1))
    return 0
  fi

  [ -d "$SRC" ] || die "no Chromium tree at $SRC"
  info "streaming $BUILD_FILES_URL"

  # Additive: the archive is a hand-assembled draft whose files do not all come
  # from one revision (its //skia and build/rust are newer than its mojom.gni,
  # for example), so replacing what it kept breaks pairs that currently agree.
  # Only the build files the prune dropped are added.
  # The snapshot is small enough to land on disk, and tar's --skip-old-files
  # plus its -T handling are not worth arguing with: the copy is explicit.
  local work
  work=$(mktemp -d "$SRC/.chronion-build-files.XXXXXX")
  curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 30 \
       --speed-time 120 --speed-limit 1024 \
       -o "$work/snapshot.tar.gz" "$BUILD_FILES_URL" \
    || die "build-files overlay: download failed"
  tar -xzf "$work/snapshot.tar.gz" -C "$work" --no-same-owner \
    || die "build-files overlay: extraction failed"

  python3 - "$work" "$SRC" <<'PY'
import os
import shutil
import sys

snapshot, tree = sys.argv[1], sys.argv[2]
added = []
for dirpath, _, filenames in os.walk(snapshot):
    for name in filenames:
        source = os.path.join(dirpath, name)
        target = os.path.join(tree, os.path.relpath(source, snapshot))
        if os.path.exists(target):
            continue
        os.makedirs(os.path.dirname(target), exist_ok=True)
        shutil.copy2(source, target)
        if name == 'BUILD.gn':
            added.append(os.path.dirname(os.path.relpath(source, snapshot)))

# A BUILD.gn reads the .gni files beside it, and the prune often dropped the
# BUILD.gn while keeping a stale features.gni next door: the added
# //chrome/common/BUILD.gn wants chrome_enable_logging_by_default, which only
# the snapshot's //chrome/common/features.gni declares. So a directory that
# just gained a BUILD.gn takes the snapshot's .gni files as well. A directory
# whose BUILD.gn the archive kept keeps its own, which is what holds //cc and
# //skia together.
refreshed = 0
for directory in sorted(set(added)):
    source_dir = os.path.join(snapshot, directory)
    target_dir = os.path.join(tree, directory)
    for name in os.listdir(source_dir):
        if not name.endswith('.gni'):
            continue
        shutil.copy2(os.path.join(source_dir, name),
                     os.path.join(target_dir, name))
        refreshed += 1

print('    added %d BUILD.gn file(s), %d directory gni file(s)'
      % (len(added), refreshed))
PY
  rm -rf "$work"

  [ -f "$SRC/.gn" ] && [ -f "$SRC/build/config/BUILD.gn" ] \
    || die "build-files overlay left no .gn/build/config/BUILD.gn"
  printf '%s\n' "$BUILD_FILES_URL" > "$marker"
  info "overlaid build-files -> $SRC"
  RESTORED=$((RESTORED + 1))
}

# overlay_build_files [tar options]
# Stream the snapshot into the tree once. Nothing is written to disk before
# tar consumes the stream.
overlay_build_files() {
  local status
  set +e
  curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 30 \
       --speed-time 120 --speed-limit 1024 "$BUILD_FILES_URL" \
    | tar -xz -C "$SRC" --no-same-owner "$@"
  status=("${PIPESTATUS[@]}")
  set -e
  [ "${status[0]}" = 0 ] \
    || die "build-files overlay: download failed (curl exit ${status[0]})"
  [ "${status[1]}" = 0 ] \
    || die "build-files overlay: extraction failed (tar exit ${status[1]})"
}

# ---------------------------------------------------------------------------
# Canonical build files
# ---------------------------------------------------------------------------
log "overlaying canonical build files"
maybe build-files restore_build_files

# ---------------------------------------------------------------------------
# Git dependencies (gitiles archive, no .git)
# ---------------------------------------------------------------------------
log "restoring git dependencies"

maybe boringssl restore_repo boringssl \
  "https://boringssl.googlesource.com/boringssl/+archive/5d165bc0408b977a80247598834cddd2c99b788f.tar.gz" \
  third_party/boringssl/src include/openssl/ssl.h

maybe protobuf-javascript restore_repo protobuf-javascript \
  "https://chromium.googlesource.com/external/github.com/protocolbuffers/protobuf-javascript/+archive/e6d763860001ba1a76a63adcff5efb12b1c96024.tar.gz" \
  third_party/protobuf-javascript/src generator/js_generator.cc

# grit.pydeps lists catapult's typ package as ninja inputs. The archive keeps a
# stub BUILD.gn, so the tarball's own BUILD.gn must not overwrite it.
maybe typ restore_repo typ \
  "https://chromium.googlesource.com/catapult/+archive/0dbdb5923bae6bd73dd606b17f3975ca2c4e3f00/third_party/typ.tar.gz" \
  third_party/catapult/third_party/typ typ/__init__.py --exclude=BUILD.gn

maybe libdrm restore_repo libdrm \
  "https://chromium.googlesource.com/chromiumos/third_party/libdrm/+archive/e984d448b8b17aab853369e6c203e53719f46de1.tar.gz" \
  third_party/libdrm/src xf86drm.h

maybe wayland restore_repo wayland \
  "https://chromium.googlesource.com/external/anongit.freedesktop.org/git/wayland/wayland/+archive/87cc8a8728a923fc57938faa81ba0e74f34ecdc7.tar.gz" \
  third_party/wayland/src protocol/wayland.xml

maybe wayland-protocols restore_repo wayland-protocols \
  "https://chromium.googlesource.com/external/anongit.freedesktop.org/git/wayland/wayland-protocols/+archive/ee78491a237eaff9389a0ccf8680521d074407d3.tar.gz" \
  third_party/wayland-protocols/src stable/xdg-shell/xdg-shell.xml

# The prune drops test-only and rarely used IDL files, but the web IDL pickles
# list every interface in core/ and modules/.
for idl_dir in core modules; do
  if selected blink-idl \
     && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
          || [ "$CHRONION_LAYER" = all ]; }; then
    # "modules" has no reliably pruned sentinel, so always re-extract its IDLs;
    # the archive is a few megabytes and only *.idl members are written.
    if [ "$idl_dir" = core ]; then
      sentinel="mojo/test/mojo_interface_interceptor.idl"
      FORCE_ITEM=0
    else
      sentinel="BUILD.gn"
      FORCE_ITEM=1
    fi
    restore_repo "blink-$idl_dir-idl" \
      "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/third_party/blink/renderer/$idl_dir.tar.gz" \
      "third_party/blink/renderer/$idl_dir" "$sentinel" --wildcards '*.idl'
    FORCE_ITEM=0
  fi
done

# //third_party/tflite is pruned; blink's TFLite schema codegen needs the flatbuffer
# definitions and the checked-in generated headers.
if selected tflite-schema \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  tflite_archive="https://chromium.googlesource.com/external/github.com/tensorflow/tensorflow/+archive/cbeeef926f2460ca7f00996fa50a0aa4d8c889cb"
  restore_repo tflite-mlir-schema \
    "$tflite_archive/tensorflow/compiler/mlir/lite/schema.tar.gz" \
    third_party/tflite/src/tensorflow/compiler/mlir/lite/schema schema.fbs
  # 23 MiB, and the lite targets pull sources from across the tree.
  FORCE_ITEM=1
  restore_repo tflite-lite \
    "$tflite_archive/tensorflow/lite.tar.gz" \
    third_party/tflite/src/tensorflow/lite schema/schema_generated.h
  FORCE_ITEM=0
fi

# Any other pruned checkout the build graph names can be filled from DEPS: map
# each missing path to the longest matching DEPS entry and restore that
# checkout once. CHRONION_MISSING_LIST holds one repo-relative path per line.
# Headers the preprocessor opens but the ninja graph never lists, so the
# missing-input check cannot see them. Revisions come from DEPS.
if [ "$VERIFY_ONLY" = 0 ]; then
  # archive URL per DEPS path, resolved from the tree's own DEPS
  DEPS_MAP="$(mktemp)"
  python3 - "$SRC" <<'PY' > "$DEPS_MAP"
import os
import re
import sys

src = sys.argv[1]
deps = os.path.join(src, 'DEPS')
text = open(deps, encoding='utf-8', errors='ignore').read() if os.path.exists(deps) else ''
variables = dict(re.findall(r"^\s*'([A-Za-z0-9_]+)':\s*'([^']*)',?\s*$", text, re.M))
variables.setdefault('chromium_git', 'https://chromium.googlesource.com')
variables.setdefault('chromium_url', 'https://chromium.googlesource.com')


def archive(url, rev):
    if url.endswith('.git'):
        url = url[:-4]
    if '.googlesource.com' in url:
        return '%s/+archive/%s.tar.gz' % (url, rev)
    match = re.match(r'https://github\.com/([^/]+/[^/]+?)(?:\.git)?$', url)
    if match:
        return 'https://github.com/%s/archive/%s.tar.gz' % (match.group(1), rev)
    return ''


# Entries are either a single expression or a dict with 'url'/'condition';
# splitting on the entry indentation bounds each one exactly.
for block in re.split(r"\n  (?='src/)", text):
    match = re.match(r"'src/([^']+)':\s*", block)
    if not match:
        continue
    path, expr = match.group(1).rstrip('/'), block[match.end():]
    parts = []
    for token in re.finditer(r"Var\('([^']+)'\)|'([^']*)'", expr):
        parts.append(variables.get(token.group(1), '') if token.group(1) else token.group(2))
    joined = ''.join(parts)
    # A dict entry's expression starts with its 'url' key name.
    start = joined.find('http')
    url, _, rev = (joined[start:] if start > 0 else joined).partition('@')
    url = url.strip()
    found = re.search(r'\b([0-9a-f]{40})\b', rev)
    if not url.startswith('http') or not found:
        continue
    rev = found.group(1)
    resolved = archive(url, rev)
    if resolved:
        print('%s\t%s' % (path, resolved))
PY

  deps_archive_url() {
    [ -s "$DEPS_MAP" ] || return 0
    awk -F'\t' -v want="$1" '$1 == want { print $2; exit }' "$DEPS_MAP"
  }

  while IFS='|' read -r name url dest sentinel; do
    [ -n "$name" ] || continue
    # A pruned file the tree keeps as a placeholder is never reported missing
    # by the graph check, so the archive's copy has to replace it.
    OVERWRITE_SOURCES=1
    FORCE_ITEM=1
    # The tree's own DEPS is authoritative: the pruned archive is a fork whose
    # dependency revisions differ from the public tag's, and a checkout from
    # the wrong revision compiles against a mismatched API.
    pinned="$(deps_archive_url "$dest")"
    if [ -n "$pinned" ] && [ "$pinned" != "$url" ]; then
      info "pinned   $name -> ${pinned##*/+archive/}"
      if ! restore_repo "$name" "$pinned" "$dest" "$sentinel"; then
        warn "$name: the DEPS revision did not download; trying the fallback"
        restore_repo "$name" "$url" "$dest" "$sentinel" \
          || warn "$name restore failed"
      fi
    else
      restore_repo "$name" "$url" "$dest" "$sentinel" || warn "$name restore failed"
    fi
    FORCE_ITEM=0
    OVERWRITE_SOURCES=0
  done <<'SPECS' 
  quiche|https://quiche.googlesource.com/quiche/+archive/42cbfedd76691c19af012a3d717fca07d7b09cc9.tar.gz|net/third_party/quiche/src|quiche/common/structured_headers.h
  gemmlowp|https://chromium.googlesource.com/external/github.com/google/gemmlowp/+archive/16e8662c34917be0065110bfcd9cc27d30f52fdf.tar.gz|third_party/gemmlowp/src|fixedpoint/fixedpoint.h
  eigen3|https://chromium.googlesource.com/external/gitlab.com/libeigen/eigen/+archive/cd4f989f8f9288ab5aed1643ecb04c7be021021e.tar.gz|third_party/eigen3/src|Eigen/Core
  fp16|https://chromium.googlesource.com/external/github.com/Maratyszcza/FP16/+archive/3d2de1816307bac63c16a297e8c4dc501b4076df.tar.gz|third_party/fp16/src|include/fp16/fp16.h
  fxdiv|https://chromium.googlesource.com/external/github.com/Maratyszcza/FXdiv/+archive/63058eff77e11aa15bf531df5dd34395ec3017c8.tar.gz|third_party/fxdiv/src|include/fxdiv.h
  spirv-headers|https://chromium.googlesource.com/external/github.com/KhronosGroup/SPIRV-Headers/+archive/6bb105b6c4b3a246e1e6bb96366fe14c6dbfde83.tar.gz|third_party/spirv-headers/src|include/spirv/unified1/spirv.hpp
  webrtc|https://webrtc.googlesource.com/src/+archive/1dfd30cf31a029cd127674a11e65c54c07afaf5d.tar.gz|third_party/webrtc|rtc_base/system/rtc_export.h
  dawn|https://dawn.googlesource.com/dawn/+archive/0368e499eb97e4f6ac070749761e9949981259f5.tar.gz|third_party/dawn|include/webgpu/webgpu.h
  spirv-tools|https://chromium.googlesource.com/external/github.com/KhronosGroup/SPIRV-Tools/+archive/05b0ab1253db43c3ea29efd593f3f13dfa621ab1.tar.gz|third_party/spirv-tools/src|include/spirv-tools/libspirv.hpp
  vulkan-memory-allocator|https://chromium.googlesource.com/external/github.com/GPUOpen-LibrariesAndSDKs/VulkanMemoryAllocator/+archive/cb0597213b0fcb999caa9ed08c2f88dc45eb7d50.tar.gz|third_party/vulkan_memory_allocator|include/vk_mem_alloc.h
  libphonenumber|https://chromium.googlesource.com/external/libphonenumber/+archive/9d46308f313f2bf8dbce1dfd4f364633ca869ca7.tar.gz|third_party/libphonenumber/src|cpp/src/phonenumbers/phonenumberutil.h
SPECS
fi

if [ -n "${CHRONION_MISSING_LIST:-}" ] && [ -f "$CHRONION_MISSING_LIST" ]; then
  log "restoring checkouts named by $CHRONION_MISSING_LIST"
  roots_file="$(mktemp)"
  python3 - "$SRC" "$CHRONION_MISSING_LIST" "$CHROMIUM_GITILES" <<'PY' > "$roots_file"
import os
import re
import sys

src, listing, gitiles = sys.argv[1], sys.argv[2], sys.argv[3]
deps_path = os.path.join(src, 'DEPS')
text = open(deps_path, encoding='utf-8', errors='ignore').read() if os.path.exists(deps_path) else ''

# Variable table, so entries written as Var('libvpx_revision') resolve.
variables = dict(re.findall(r"^\s*'([A-Za-z0-9_]+)':\s*'([^']*)',?\s*$", text, re.M))
variables.setdefault('chromium_git', 'https://chromium.googlesource.com')
variables.setdefault('chromium_url', 'https://chromium.googlesource.com')

entries = []
for match in re.finditer(r"^\s*'src/([^']+)':\s*(.+?)(?=\n\s*'src/|\n\s*})", text, re.M | re.S):
    path, expr = match.group(1).rstrip('/'), match.group(2)
    parts = []
    for token in re.finditer(r"Var\('([^']+)'\)|'([^']*)'", expr):
        parts.append(variables.get(token.group(1), '') if token.group(1) else token.group(2))
    url, _, rev = ''.join(parts).partition('@')
    if url.startswith('http') and rev.strip():
        entries.append((path, url.strip(), rev.strip()))
entries.sort(key=lambda row: len(row[0]), reverse=True)

lines = [line.strip().replace('../../', '', 1) for line in open(listing, encoding='utf-8', errors='ignore')]
lines = [line for line in lines if line]

# Checkout restores first, then one path-scoped archive from the branch for
# anything the checkout mapping did not explain.
rows, seen = [], set()
unmatched = []
for rel in lines:
    for path, url, rev in entries:
        if rel == path or rel.startswith(path + '/'):
            if path not in seen:
                seen.add(path)
                rows.append((path, '%s/+archive/%s.tar.gz' % (url[:-4] if url.endswith('.git') else url, rev),
                             rel[len(path) + 1:]))
            break
    else:
        unmatched.append(rel)
for rel in unmatched:
    directory = os.path.dirname(rel)
    if directory and directory not in seen:
        seen.add(directory)
        rows.append((directory, '%s/+archive/refs/heads/main/%s.tar.gz' % (gitiles, directory),
                     os.path.basename(rel)))
sys.stderr.write('    deps entries: %d, missing paths: %d, restores: %d\n'
                 % (len(entries), len(lines), len(rows)))
for dest, url, sentinel in rows:
    print('%s\t%s\t%s' % (dest, url, sentinel))
PY


  # GN files the pruned tree keeps as placeholder stubs. A stub still lets
  # gn gen succeed, but it defines neither the targets nor the generated
  # protos the rest of the tree expects from these directories. net is left
  # stubbed on purpose: its real graph lists sources the prune removed.
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    dest="$SRC/$rel"
    tmp="$(mktemp)"
    if download "$CHROMIUM_GITILES/+/$CHROMIUM_TAG/$rel?format=TEXT" "$tmp.b64" \
       && base64 -d "$tmp.b64" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
      if cmp -s "$tmp" "$dest"; then
        info "present  $rel"
      else
        mkdir -p "$(dirname "$dest")"
        cp "$tmp" "$dest"
        info "restored $rel"
        RESTORED=$((RESTORED + 1))
      fi
    else
      warn "could not fetch $rel"
    fi
    rm -f "$tmp" "$tmp.b64"
  done <<'GNFILES'
net/third_party/quiche/BUILD.gn
GNFILES

  # The DEPS entry for material_color_utilities builds its URL from Var()
  # pieces plus a bare revision, which the generic mapper cannot read, so it
  # gets restored from the revision DEPS names.
  if [ -e "$SRC/third_party/material_color_utilities/src" ] || \
     grep -q material_color_utilities /tmp/missing.txt 2>/dev/null; then
    MISSING_ONLY=1
    FORCE_ITEM=1
    restore_repo "material_color_utilities" \
      "https://chromium.googlesource.com/external/github.com/material-foundation/material-color-utilities/+archive/13434b50dcb64a482cc91191f8cf6151d90f5465.tar.gz" \
      "third_party/material_color_utilities/src" "cpp/blend/blend.cc" \
      || warn "material_color_utilities restore failed"
    FORCE_ITEM=0
    MISSING_ONLY=0
  fi

  GAP_FAILED=0
  while IFS="$(printf '\t')" read -r gap_dest gap_url gap_sentinel; do
    [ -n "$gap_dest" ] || continue
    MISSING_ONLY=1
    FORCE_ITEM=1
    SOFT=1
    restore_repo "gap:$gap_dest" "$gap_url" "$gap_dest" "$gap_sentinel" \
      || GAP_FAILED=$((GAP_FAILED + 1))
    FORCE_ITEM=0
    SOFT=0
    MISSING_ONLY=0
  done < "$roots_file"
  rm -f "$roots_file"
  [ "$GAP_FAILED" = 0 ] || warn "$GAP_FAILED gap(s) are not in any upstream ref"
fi

# The pruned tree drops most of //components, but the engine links the content
# layer, so the browser-side components have to come back.
if selected components \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  MISSING_ONLY=1
  FORCE_ITEM=1
  restore_repo components \
    "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/components.tar.gz" \
    components autofill/core/browser/autofill_field.cc
  # Files added after the restore tag only exist on the branch.
  restore_repo components-main \
    "$CHROMIUM_GITILES/+archive/refs/heads/main/components.tar.gz" \
    components autofill/core/browser/autofill_field.cc
  FORCE_ITEM=0
  MISSING_ONLY=0
fi

# //cc test support is pruned with the rest of the test scaffolding.
if selected cc \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  MISSING_ONLY=1
  FORCE_ITEM=1
  restore_repo cc-test \
    "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/cc/test.tar.gz" \
    cc/test animation_test_common.cc
  FORCE_ITEM=0
  MISSING_ONLY=0
fi

# //third_party/libphonenumber is pruned; the metadata codegen reads its sources.
if selected libphonenumber \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_deps_repo libphonenumber third_party/libphonenumber/dist \
    third_party/libphonenumber/src cpp/src/phonenumbers/lite_metadata.cc \
    "https://chromium.googlesource.com/external/libphonenumber/+archive/9d46308f313f2bf8dbce1dfd4f364633ca869ca7.tar.gz"
fi

# tensorflow/third_party/xla is a git submodule, so the tflite checkout has no
# xla protos, but the tflite proto targets import them.
if selected xla-tsl-protos \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  xla_dest="$SRC/third_party/tflite/src/third_party/xla/xla/tsl/protobuf"
  if [ -e "$xla_dest/coordination_config.proto" ]; then
    info "present  xla-tsl-protos"
    PRESENT=$((PRESENT + 1))
  else
    mkdir -p "$xla_dest"
    for proto in bfc_memory_map coordination_config coordination_service \
                 distributed_runtime_payloads dnn error_codes histogram \
                 rpc_options status test_log; do
      download "https://raw.githubusercontent.com/openxla/xla/main/xla/tsl/protobuf/$proto.proto" \
        "$xla_dest/$proto.proto"
    done
    info "restored xla-tsl-protos -> third_party/tflite/src/third_party/xla/xla/tsl/protobuf"
    RESTORED=$((RESTORED + 1))
  fi
fi

# The archive's Chromium revision is newer than the restore tag, so some IDL
# files the tree's own gni lists name are absent from both the checkout and the
# tag archive. Fetch those individually, preferring the tree's own branch.
if selected blink-idl-gaps \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  python3 - "$SRC" "$CHROMIUM_GITILES" "refs/heads/main" "$CHROMIUM_TAG" <<'PY'
import base64
import concurrent.futures
import os
import re
import sys
import time
import urllib.error
import urllib.request

src, gitiles = sys.argv[1], sys.argv[2]
bases = [gitiles + '/+/' + ref for ref in sys.argv[3:]]
gni = ['third_party/blink/renderer/bindings/idl_in_core.gni',
       'third_party/blink/renderer/bindings/idl_in_modules.gni']
pattern = re.compile(r'"//(third_party/blink/renderer/[^"]+\.idl)"')
wanted = set()
for rel in gni:
    path = os.path.join(src, rel)
    if os.path.exists(path):
        with open(path, 'r', encoding='utf-8', errors='ignore') as handle:
            wanted.update(pattern.findall(handle.read()))
missing = sorted(rel for rel in wanted if not os.path.exists(os.path.join(src, rel)))
if not missing:
    print('    idl gaps: none')
    raise SystemExit(0)

# The restore tag and main can describe different Web IDL versions.  Loading
# both is invalid when main adds an enum/dictionary that the tag already
# declares in another file.  Do not add an upstream replacement that collides
# with an enum or interface already present in the restored tree.
ENUM_RE = re.compile(r'(?m)^\s*(?:enum|typedef\s+enum)\s+([A-Za-z_][A-Za-z0-9_]*)\b')
INTERFACE_RE = re.compile(
    r'(?m)^\s*(?:callback\s+)?(?:interface\s+(?:mixin\s+)?|dictionary\s+)'
    r'([A-Za-z_][A-Za-z0-9_]*)\b'
)


def declared_names():
    names = set()
    for rel in missing:
        dest = os.path.join(src, rel)
        if not os.path.exists(dest):
            continue
        try:
            text = open(dest, 'r', encoding='utf-8', errors='ignore').read()
        except OSError:
            continue
        names.update(ENUM_RE.findall(text))
        names.update(INTERFACE_RE.findall(text))
    for root, dirs, files in os.walk(os.path.join(src, 'third_party/blink/renderer')):
        dirs[:] = [d for d in dirs if d != 'bindings' or root.endswith('third_party/blink/renderer')]
        for name in files:
            if not name.endswith('.idl'):
                continue
            path = os.path.join(root, name)
            try:
                text = open(path, 'r', encoding='utf-8', errors='ignore').read()
            except OSError:
                continue
            names.update(ENUM_RE.findall(text))
            names.update(INTERFACE_RE.findall(text))
    return names


def fetch(rel):
    # Prefer the exact restore tag.  Main is only a fallback for files introduced
    # after the tag and must not replace tag-era declarations.
    tag_bases = [b for b in bases if '/refs/tags/' in b]
    main_bases = [b for b in bases if '/refs/heads/' in b]
    for base in tag_bases + main_bases:
        url = '%s/%s?format=TEXT' % (base, rel)
        for attempt in range(3):
            try:
                with urllib.request.urlopen(url, timeout=60) as response:
                    return base64.b64decode(response.read())
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    break
                time.sleep(1.5 * (attempt + 1))
            except OSError:
                time.sleep(1.5 * (attempt + 1))
    return None


restored = failed = 0
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
    for rel, data in zip(missing, pool.map(fetch, missing)):
        if not data:
            failed += 1
            continue
        existing = declared_names()
        text = data.decode('utf-8', 'replace')
        incoming = set(ENUM_RE.findall(text)) | set(INTERFACE_RE.findall(text))
        conflicts = sorted(incoming & existing)
        if conflicts:
            print('    idl skip: %s conflicts with restored declarations: %s'
                  % (rel, ', '.join(conflicts)))
            continue
        dest = os.path.join(src, rel)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        with open(dest, 'wb') as handle:
            handle.write(data)
        restored += 1
print('    idl gaps: restored %d, unavailable %d' % (restored, failed))
PY
fi

# //third_party/search_engines_data/resources is a DEPS checkout; the prepopulated
# engine codegen reads its definitions.
if selected search-engines-data \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_deps_repo search-engines-data third_party/search_engines_data/resources \
    third_party/search_engines_data/resources definitions/prepopulated_engines.json \
    "https://chromium.googlesource.com/external/search_engines_data/+archive/94eb2a9a225078cb5f40e82fd890bce387c8121a.tar.gz"
fi

# //third_party/flatbuffers is pruned, but blink's IDL codegen needs the flatc
# host tool built from it.
if selected flatbuffers \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_deps_repo flatbuffers third_party/flatbuffers/src \
    third_party/flatbuffers/src src/flatc_main.cpp \
    "https://chromium.googlesource.com/external/github.com/google/flatbuffers/+archive/187240970746d00bbd26b0f5873ed54d2477f9f3.tar.gz"
fi

# //third_party/protobuf is vendored in the Chromium tree, not a DEPS dep; the
# proto codegen builds protoc from it.
if selected protobuf \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_repo protobuf \
    "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/third_party/protobuf.tar.gz" \
    third_party/protobuf src/google/protobuf/message.h
fi

# //tools/metrics/{ukm,actions,structured} are pruned to BUILD.gn, but the
# ukm/action builders read their XML tables while generating.
for metrics_dir in ukm actions structured; do
  if selected metrics-tables \
     && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
          || [ "$CHRONION_LAYER" = all ]; }; then
    sentinel="$metrics_dir.xml"
    if [ "$metrics_dir" = structured ]; then
      sentinel="sync/structured.xml"
    fi
    restore_repo "metrics-$metrics_dir" \
      "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/tools/metrics/$metrics_dir.tar.gz" \
      "tools/metrics/$metrics_dir" "$sentinel"
  fi
done

# //third_party/federated_compute is pruned; blink's proto codegen needs the
# confidential-compute protos.
if selected federated-compute \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_deps_repo federated-compute third_party/federated_compute/src \
    third_party/federated_compute/src \
    fcp/protos/confidentialcompute/aggregation_client_payload.proto \
    "https://chromium.googlesource.com/external/github.com/google-parfait/federated-compute/+archive/e51058dfe7888094ecc09cda38bfceffd4d4664b.tar.gz"
fi

# //testing/variations is pruned to nothing, but the field-trial config is a
# generated-input dependency of components/variations.
if selected testing-variations \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_repo testing-variations \
    "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/testing/variations.tar.gz" \
    testing/variations fieldtrial_testing_config.json
fi

# //tools/metrics/private_metrics is pruned to BUILD.gn, but the codegen reads
# dwa.xml / dkm.xml and the model helpers while generating.
if selected private-metrics \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  restore_repo private-metrics \
    "$CHROMIUM_GITILES/+archive/$CHROMIUM_TAG/tools/metrics/private_metrics.tar.gz" \
    tools/metrics/private_metrics dwa.xml
fi

# //third_party/wayland-protocols/BUILD.gn asks for kde/src/src/protocols/*.xml,
# so the plasma-wayland-protocols checkout sits at kde/src, not at its DEPS key.
# Only the blink closure needs it, so skip it for the other layers.
if selected wayland-protocols-kde \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  kde_url="$(deps_archive_url third_party/wayland-protocols/kde || true)"
  if [ -z "$kde_url" ]; then
    kde_url="https://chromium.googlesource.com/external/github.com/KDE/plasma-wayland-protocols/+archive/0b07950714b3a36c9b9f71fc025fc7783e82926e.tar.gz"
  fi
  restore_repo wayland-protocols-kde "$kde_url" \
    third_party/wayland-protocols/kde/src src/protocols/appmenu.xml
fi

maybe highway restore_repo highway \
  "https://chromium.googlesource.com/external/github.com/google/highway/+archive/2607d3b5b0113992fe84d3848859eae13b3b52c1.tar.gz" \
  third_party/highway/src hwy/highway.h

maybe wuffs restore_repo wuffs \
  "https://skia.googlesource.com/external/github.com/google/wuffs-mirror-release-c/+archive/3bbda65fd6e7266f6cd80bc48f0c7ebce4e8f24b.tar.gz" \
  third_party/wuffs/src release/c/wuffs-v0.3.c

maybe libwebp restore_repo libwebp \
  "https://chromium.googlesource.com/webm/libwebp/+archive/68dd1c3040d500f56fe7ffb754b1813fb64b5887.tar.gz" \
  third_party/libwebp/src src/webp/decode.h

maybe freetype restore_repo freetype \
  "https://chromium.googlesource.com/chromium/src/third_party/freetype2/+archive/a5877f48fff8dd6cf8d53c505ce055499376aee2.tar.gz" \
  third_party/freetype/src include/freetype/freetype.h

# The mirror ships fontconfig/fontconfig.h.in (meson generates the header), so
# `use_bundled_fontconfig` must stay off if this target ever enters a link. It
# is restored because BUILD.gn reads src/src/fcint.h.
maybe fontconfig restore_repo fontconfig \
  "https://chromium.googlesource.com/external/fontconfig/+archive/d416ada7b20a1cdd5050b60a7a1bbdb3d9ddd2dc.tar.gz" \
  third_party/fontconfig/src meson.build

maybe fp16 restore_repo fp16 \
  "https://chromium.googlesource.com/external/github.com/Maratyszcza/FP16/+archive/782eea126dc5c755827be751a099eb01826175cf.tar.gz" \
  third_party/fp16/src include/fp16/fp16.h

maybe dragonbox restore_repo dragonbox \
  "https://chromium.googlesource.com/external/github.com/jk-jeon/dragonbox/+archive/6c7c925b571d54486b9ffae8d9d18a822801cbda.tar.gz" \
  third_party/dragonbox/src include/dragonbox/dragonbox.h

maybe fast-float restore_repo fast-float \
  "https://chromium.googlesource.com/external/github.com/fastfloat/fast_float/+archive/cb1d42aaa1e14b09e1452cfdef373d051b8c02a4.tar.gz" \
  third_party/fast_float/src include/fast_float/fast_float.h

maybe lss restore_repo lss \
  "https://chromium.googlesource.com/linux-syscall-support/+archive/29164a80da4d41134950d76d55199ea33fbb9613.tar.gz" \
  third_party/lss linux_syscall_support.h

# ---------------------------------------------------------------------------
# GCS tarballs
# ---------------------------------------------------------------------------
log "restoring GCS packages"

if selected llvm-libclang; then
  LIBCLANG_URL="https://storage.googleapis.com/chromium-browser-clang/Linux_x64/rust-libclang-8a9dd7abdf013ec10cfeaaa3685feba18ef1c90c-6-llvmorg-24-init-14453-ge063be79.tar.xz"
  LIBCLANG_SHA="693fd176a27508efb6cbc06b7db9c64abfc19497664dbaf4a9f4d489b8b4239a"
  if [ -e "$SRC/third_party/llvm-libclang/lib/libclang.so" ] && [ "$FORCE" = 0 ]; then
    info "present  llvm-libclang"
    PRESENT=$((PRESENT + 1))
  elif [ "$VERIFY_ONLY" = 1 ]; then
    warn "missing  llvm-libclang"
    MISSING=$((MISSING + 1))
  else
    TMP_LIBCLANG="$(mktemp -d)"
    download "$LIBCLANG_URL" "$TMP_LIBCLANG/libclang.tar.xz" "$LIBCLANG_SHA"
    mkdir -p "$SRC/third_party/llvm-libclang"
    python3 "$REPO_ROOT/scripts/extract_archive.py" \
      "$TMP_LIBCLANG/libclang.tar.xz" "$SRC/third_party/llvm-libclang"
    rm -rf "$TMP_LIBCLANG"
    if [ ! -e "$SRC/third_party/llvm-libclang/lib/libclang.so" ]; then
      die "llvm-libclang: lib/libclang.so missing after extraction"
    fi
    info "restored llvm-libclang"
    RESTORED=$((RESTORED + 1))
  fi
fi

# ---------------------------------------------------------------------------
# Plain files from chromium/src at the tag
# ---------------------------------------------------------------------------
log "restoring plain files from $CHROMIUM_REF"

RAW_BASE="https://chromium.googlesource.com/chromium/src/+/$CHROMIUM_REF"

# Blink depends on Chromium's byte-count helpers through
# //components/optimization_guide.  The pruned core archive omits this base
# header even though the tagged source tree references it.
maybe base-headers restore_raw base-byte-count \
  "$RAW_BASE/base/byte_count.h?format=TEXT" \
  base/byte_count.h

maybe base-test restore_raw base-test-scoped-logging \
  "$RAW_BASE/base/test/scoped_logging_settings.h?format=TEXT" \
  base/test/scoped_logging_settings.h
maybe base-test restore_raw base-test-clang-profiling \
  "$RAW_BASE/base/test/clang_profiling.h?format=TEXT" \
  base/test/clang_profiling.h

for metadata in memory sql ui; do
  maybe "histograms-$metadata" restore_raw "histograms-$metadata" \
    "$RAW_BASE/tools/metrics/histograms/metadata/$metadata/histograms.xml?format=TEXT" \
    "tools/metrics/histograms/metadata/$metadata/histograms.xml"
done

maybe v8-torque-test restore_raw v8-torque-test \
  "https://chromium.googlesource.com/v8/v8/+/$V8_REV/test/torque/test-torque.tq?format=TEXT" \
  v8/test/torque/test-torque.tq

# //third_party/blink/renderer/webgtk:webgtk_engine still lists a commerce
# mojom module in its closure, but the prune removed the .mojom sources and
# kept only BUILD.gn. Restore the interface files so the module generates.
if selected commerce-mojom; then
  log "restoring //components/commerce/core/mojom sources"
  for mojom in commerce_web_extractor price_insights price_tracking \
               product_specifications shared shopping_service; do
    restore_raw "commerce-mojom:$mojom" \
      "$RAW_BASE/components/commerce/core/mojom/$mojom.mojom?format=TEXT" \
      "components/commerce/core/mojom/$mojom.mojom"
  done
fi


# The prune removed the .mojom sources of many //components subtrees but kept
# their BUILD.gn files. Any target in a layer's closure then fails at gen time
# with "missing and no known rule to make it". Restore every .mojom that a
# BUILD.gn still lists and that is absent from the tree.
if [ "$VERIFY_ONLY" = 0 ] && selected mojom-sources \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "$CHRONION_LAYER" = blink ] \
        || [ "$CHRONION_LAYER" = all ]; }; then
  log "restoring pruned .mojom sources"
  python3 - "$SRC" \
    "https://chromium.googlesource.com/chromium/src/+/$CHROMIUM_MOJOM_REF" <<'PY'
import base64
import concurrent.futures
import os
import re
import sys
import time
import urllib.error
import urllib.request

src, raw = sys.argv[1], sys.argv[2]
# main first, tag second: see CHROMIUM_MOJOM_REF. An interface missing from main
# is restored from the tag rather than dropped.
bases = [raw, 'https://chromium.googlesource.com/chromium/src/+/' +
         os.environ.get('CHRONION_FALLBACK_REF', 'refs/tags/143.0.7499.0')]


def fetch(rel):
    # b'' means "absent from every ref"; None means "retry, the connection
    # failed".
    absent = 0
    for base in bases:
        url = '%s/%s?format=TEXT' % (base, rel)
        for attempt in range(3):
            try:
                with urllib.request.urlopen(url, timeout=60) as response:
                    return base64.b64decode(response.read())
            except urllib.error.HTTPError as error:
                if error.code == 404:
                    absent += 1
                    break
                time.sleep(1.5 * (attempt + 1))
            except OSError:
                time.sleep(1.5 * (attempt + 1))
    return b'' if absent == len(bases) else None


def imports_of(rel, data):
    for match in re.finditer(r'import\s+"([^"]+)"',
                             data.decode('utf-8', 'ignore')):
        target = match.group(1)
        if target.startswith('//'):
            yield target[2:]
        else:
            yield os.path.normpath(os.path.join(os.path.dirname(rel), target))


skip_dirs = {'out', '.git', '.chronion-tools', 'node_modules'}
pending = set()

for dirpath, dirnames, filenames in os.walk(src):
    dirnames[:] = [d for d in dirnames if d not in skip_dirs]
    manifests = [name for name in filenames
                 if name == 'BUILD.gn' or name.endswith('.gni')]
    for name in manifests:
        try:
            text = open(os.path.join(dirpath, name),
                        encoding='utf-8', errors='ignore').read()
        except OSError:
            continue
        if '.mojom' not in text:
            continue
        for match in re.finditer(r'"([^"$*]+\.mojom)"', text):
            entry = match.group(1)
            if entry.startswith('//'):
                rel = entry[2:]
            else:
                rel = os.path.relpath(
                    os.path.normpath(os.path.join(dirpath, entry)), src)
            if rel.startswith('..'):
                continue
            if not os.path.exists(os.path.join(src, rel)):
                pending.add(rel)

restored = unavailable = 0
done = set()
missing = set()
absent = set()


def write(rel, data):
    global restored
    dest = os.path.join(src, rel)
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    with open(dest, 'wb') as handle:
        handle.write(data)
    restored += 1


def chase(todo, failed):
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        results = list(pool.map(fetch, todo))
    for rel, data in zip(todo, results):
        done.add(rel)
        if data is None:
            failed.add(rel)
            continue
        if not data:
            absent.add(rel)
            continue
        write(rel, data)
        for imported in imports_of(rel, data):
            if imported.startswith('..') or imported in done:
                continue
            if not os.path.exists(os.path.join(src, imported)):
                pending.add(imported)


for _ in range(12):
    if len(done) >= 4000:
        break
    todo = sorted(pending - done)
    pending = set()
    if not todo:
        break
    chase(todo, missing)

# A single failed round is usually a throttled or dropped connection, so give
# everything that failed one more chance before calling it unavailable.
retry = sorted(missing)
missing = set()
if retry:
    chase(retry, missing)
unavailable = len(missing) + len(absent)

print('    mojom: restored %d, unavailable %d' % (restored, unavailable))
PY
fi

# //ui/ozone/platform/wayland pulls the exo protocol definitions into the
# renderer core; the prune left only BUILD.gn in that directory.
if selected exo-protocol; then
  log "restoring //components/exo/wayland/protocol"
  for xml in aura-output-management aura-shell overlay-prioritizer \
             surface-augmenter; do
    restore_raw "exo-protocol:$xml" \
      "$RAW_BASE/components/exo/wayland/protocol/$xml.xml?format=TEXT" \
      "components/exo/wayland/protocol/$xml.xml"
  done
fi

if [ "$MOJOMS_ONLY" = 1 ]; then
  exit 0
fi

# ---------------------------------------------------------------------------
# Repairs to restored files
# ---------------------------------------------------------------------------
if [ "$VERIFY_ONLY" = 0 ]; then
  log "repairing restored files"

  # --- third_party/lss has no BUILD.gn upstream; it is header-only.
  LSS_BUILD="$SRC/third_party/lss/BUILD.gn"
  if [ -f "$LSS_BUILD" ]; then
    info "present  third_party/lss/BUILD.gn"
  else
    cat > "$LSS_BUILD" <<'EOF'
# Chronion minimal build file for third_party/lss.
# Upstream Chromium's BUILD.gn is pruned with the rest of the dependency.
# linux_syscall_support.h is header-only; //base includes it by path, and the
# only GN-level consumer (crashpad) asks for //third_party/lss:lss.
source_set("lss") {
  sources = [ "linux_syscall_support.h" ]
}
EOF
    info "created  third_party/lss/BUILD.gn"
  fi

  # --- Memory histograms: the tag's file predates the variant that the
  # archive's //base sources reference. Splice the block from Chromium main.
  MEMORY_XML="$SRC/tools/metrics/histograms/metadata/memory/histograms.xml"
  if [ -f "$MEMORY_XML" ] \
     && ! grep -q 'variants name="MemoryDumpProviderName"' "$MEMORY_XML"; then
    info "injecting MemoryDumpProviderName variants from Chromium main"
    TMP_MAIN="$(mktemp)"
    download "https://chromium.googlesource.com/chromium/src/+/refs/heads/main/tools/metrics/histograms/metadata/memory/histograms.xml?format=TEXT" \
      "$TMP_MAIN.b64"
    base64 -d < "$TMP_MAIN.b64" > "$TMP_MAIN"
    rm -f "$TMP_MAIN.b64"
    python3 - "$MEMORY_XML" "$TMP_MAIN" <<'PY'
import re
import sys

target_path, main_path = sys.argv[1], sys.argv[2]
with open(target_path, encoding='utf-8') as handle:
    target = handle.read()
with open(main_path, encoding='utf-8') as handle:
    main = handle.read()

match = re.search(r'<variants name="MemoryDumpProviderName">.*?</variants>\n\n',
                  main, re.S)
if not match:
    sys.exit('MemoryDumpProviderName block not found in Chromium main')
block = match.group(0)
if '<histograms>' not in target:
    sys.exit('unexpected histograms.xml layout: no <histograms> element')
target = target.replace('<histograms>\n', '<histograms>\n\n' + block, 1)
with open(target_path, 'w', encoding='utf-8') as handle:
    handle.write(target)
PY
    rm -f "$TMP_MAIN"
    grep -q 'variants name="MemoryDumpProviderName"' "$MEMORY_XML" \
      || die "failed to inject MemoryDumpProviderName variants"
    info "patched  tools/metrics/histograms/metadata/memory/histograms.xml"
  fi

  # --- Files //build reads at gen time. The archive normally carries stubs;
  # recreate them when a fresh archive drops them again.
  LASTCHANGE="$SRC/build/util/LASTCHANGE.committime"
  if [ -s "$LASTCHANGE" ]; then
    info "present  build/util/LASTCHANGE.committime"
  else
    echo 1730000000 > "$LASTCHANGE"
    info "created  build/util/LASTCHANGE.committime"
  fi

  BRANDING="$SRC/chrome/app/theme/chromium/BRANDING"
  if [ -s "$BRANDING" ]; then
    info "present  chrome/app/theme/chromium/BRANDING"
  else
    mkdir -p "$(dirname "$BRANDING")"
    cat > "$BRANDING" <<'EOF'
COMPANY_FULLNAME=The Chromium Authors
COMPANY_SHORTNAME=The Chromium Authors
PRODUCT_FULLNAME=Chromium
PRODUCT_SHORTNAME=Chromium
PRODUCT_INSTALLER_FULLNAME=Chromium Installer
PRODUCT_INSTALLER_SHORTNAME=Chromium Installer
COPYRIGHT=Copyright 2015 The Chromium Authors. All rights reserved.
MAC_BUNDLE_ID=org.chromium.Chromium
MAC_CREATOR_CODE=Cr24
MAC_TEAM_ID=
EOF
    info "created  chrome/app/theme/chromium/BRANDING"
  fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
log "summary"
info "present: $PRESENT   restored: $RESTORED   missing: $MISSING"
if [ "$MISSING" != 0 ]; then
  die "some dependencies are still missing (see warnings above)"
fi
