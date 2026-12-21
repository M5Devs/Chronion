#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
#
# Build one Chronion layer and collect its archives.
#
#   scripts/build_layer.sh <base|skia|v8|blink> [options]
#
#     --dir <src>      Chromium source tree        (default $CHRONION_SRC or ./src)
#     --out <dir>      GN build directory          (default <src>/out/core)
#     --jobs <n>       ninja parallelism           (default: nproc)
#     --gen            re-run `gn gen` even when build.ninja exists
#     --keep-going     pass -k 0 to ninja (keep building after errors)
#     --no-collect     do not copy artifacts into dist/<layer>
#     --dist <dir>     artifact root               (default ./dist)
#
# Each layer is an independent build: base, skia and v8 do not need each other,
# so CI runs them as separate jobs and uploads each artifact set as soon as it
# is produced. `blink` is the renderer-only core root target and is currently
# blocked on a pruned //components/commerce dependency (see README).
#
# Artifacts land in dist/<layer>/lib plus dist/<layer>/manifest.txt.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
OUT=""
JOBS="$(nproc 2>/dev/null || echo 4)"
DO_GEN=0
KEEP_GOING=0
COLLECT=1
DIST="$REPO_ROOT/dist"
LAYER=""

while [ $# -gt 0 ]; do
  case "$1" in
    base|skia|v8|blink) LAYER="$1"; shift ;;
    --dir) SRC="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    --jobs) JOBS="$2"; shift 2 ;;
    --gen) DO_GEN=1; shift ;;
    --keep-going) KEEP_GOING=1; shift ;;
    --no-collect) COLLECT=0; shift ;;
    --dist) DIST="$2"; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

# A stale LD_LIBRARY_PATH on the host shadows the libraries the prebuilt
# libclang needs, and V8's metagen segfaults inside dlopen as a result.
if [ "${CHRONION_KEEP_LD_LIBRARY_PATH:-0}" = 0 ]; then
  unset LD_LIBRARY_PATH LD_LIBRARY_PATH_ORIG
fi

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -n "$LAYER" ] || die "pick a layer: base | skia | v8 | blink"
OUT="${OUT:-$SRC/out/core}"
GN="$SRC/buildtools/linux64/gn"
if [ ! -f "$GN" ] || [ ! -x "$GN" ]; then
  GN="$SRC/.chronion-tools/gn/gn"
fi

# layer_targets <layer> -> space separated ninja targets
layer_targets() {
  case "$1" in
    base)  echo "base" ;;
    skia)  echo "skia" ;;
    v8)    echo "v8 v8_libbase v8_libplatform v8_snapshot" ;;
    blink) echo "third_party/blink/renderer/webgtk:webgtk_engine" ;;
    *) die "unknown layer: $1" ;;
  esac
}

# layer_globs <layer> -> find(1) -path patterns, relative to the build dir
layer_globs() {
  case "$1" in
    base)
      echo "obj/base/libbase*.a"
      ;;
    skia)
      echo "obj/skia/libskia.a obj/third_party/skcms/libskcms.a"
      ;;
    v8)
      echo "obj/v8/*.a"
      ;;
    blink)
      echo "obj/third_party/blink/renderer/*.a obj/cc/*.a obj/ui/gl/*.a"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Configure
# ---------------------------------------------------------------------------
[ -f "$SRC/DEPS" ] || die "no Chromium tree at $SRC (run fetch_source.sh)"
[ -x "$GN" ] || die "gn not found (run setup_env.sh, which installs the pinned v2614)"

mkdir -p "$OUT"

ARGS_FILE="$OUT/args.gn"
if [ ! -f "$ARGS_FILE" ] || [ "$DO_GEN" = 1 ]; then
  log "writing $ARGS_FILE"
  cp "$REPO_ROOT/args/core.gn" "$ARGS_FILE"
else
  info "using existing $ARGS_FILE"
fi

if [ ! -f "$OUT/build.ninja" ] || [ "$DO_GEN" = 1 ]; then
  log "gn gen $OUT"
  ( cd "$SRC" && "$GN" gen "$OUT" )
else
  info "build.ninja present, skipping gn gen (use --gen to redo)"
fi

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------
TARGETS="$(layer_targets "$LAYER")"
NINJA_ARGS=(-C "$OUT" "-j$JOBS")
if [ "$KEEP_GOING" = 1 ]; then
  NINJA_ARGS+=(-k 0)
fi

log "ninja $LAYER: $TARGETS"
START="$(date +%s)"
set +e
# shellcheck disable=SC2086  # targets are intentionally word-split
ninja "${NINJA_ARGS[@]}" $TARGETS
NINJA_STATUS=$?
set -e
ELAPSED=$(( $(date +%s) - START ))
info "ninja exit $NINJA_STATUS after ${ELAPSED}s"

# ---------------------------------------------------------------------------
# Collect
# ---------------------------------------------------------------------------
if [ "$COLLECT" = 1 ]; then
  DEST="$DIST/$LAYER"
  log "collecting artifacts into $DEST"
  rm -rf "$DEST"
  mkdir -p "$DEST/lib"

  FOUND=0
  for pattern in $(layer_globs "$LAYER"); do
    while IFS= read -r artifact; do
      [ -n "$artifact" ] || continue
      rel="${artifact#"$OUT"/}"
      mkdir -p "$DEST/lib/$(dirname "$rel")"
      cp "$artifact" "$DEST/lib/$rel"
      FOUND=$((FOUND + 1))
      info "$(du -h "$artifact" | cut -f1)  $rel"
    done < <(find "$OUT" -path "$OUT/$pattern" -type f 2>/dev/null | sort)
  done

  {
    echo "layer=$LAYER"
    echo "targets=$TARGETS"
    echo "out=$OUT"
    echo "ninja_status=$NINJA_STATUS"
    echo "elapsed_seconds=$ELAPSED"
    echo "jobs=$JOBS"
    echo "gn_args_sha256=$(sha256sum "$ARGS_FILE" | cut -d' ' -f1)"
    echo "artifact_count=$FOUND"
    echo "artifacts:"
    ( cd "$DEST/lib" && find . -type f -printf '%s %p\n' 2>/dev/null | sort -k2 )
  } > "$DEST/manifest.txt"

  if [ "$FOUND" = 0 ]; then
    info "no artifacts matched (the layer failed before producing output)"
  else
    info "$FOUND artifact(s), $(du -sh "$DEST/lib" | cut -f1)"
  fi
fi

if [ "$NINJA_STATUS" != 0 ]; then
  die "layer $LAYER failed (ninja exit $NINJA_STATUS)"
fi
log "layer $LAYER OK"
