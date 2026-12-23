#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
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
# blocked on pruned //third_party/wayland-protocols/kde inputs (see README).
#
# Artifacts land in dist/<layer>/lib plus dist/<layer>/manifest.txt. Chromium
# emits GNU thin archives (`!<thin>`), which only hold member paths; they are
# repacked into standalone archives here, and the run fails if a layer ships
# less than 1 MB of real objects.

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
    --check-inputs) CHECK_INPUTS_ONLY=1; shift ;;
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
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

# Thin archives (GNU `!<thin>`) only store member paths; shipping one without
# the objects it points at is useless. Repack every thin archive into a real
# archive before it leaves the build tree.
AR=""
find_ar() {
  [ -n "$AR" ] && { printf '%s\n' "$AR"; return 0; }
  local candidate
  for candidate in \
      "$SRC/third_party/llvm-build/Release+Asserts/bin/llvm-ar" \
      "$(command -v llvm-ar 2>/dev/null || true)" \
      "$(command -v ar 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then
      AR="$candidate"
      printf '%s\n' "$AR"
      return 0
    fi
  done
  return 1
}

is_thin() {
  [ "$(LC_ALL=C head -c 7 "$1" 2>/dev/null)" = '!<thin>' ]
}

# fatten_archive <thin-archive> <destination>
# Prefer MRI (CREATE/ADDLIB/SAVE/END), which lets the archiver resolve the thin
# member paths itself; fall back to staging every member under a unique name so
# duplicate basenames from different object directories cannot collide.
fatten_archive() {
  local thin="$1" dest="$2" ar stage member resolved index=0
  ar="$(find_ar)" || return 1
  mkdir -p "$(dirname "$dest")"
  rm -f "$dest"

  if printf 'CREATE %s\nADDLIB %s\nSAVE\nEND\n' "$dest" "$thin" \
       | "$ar" -M >/dev/null 2>&1 && [ -s "$dest" ] && ! is_thin "$dest"; then
    return 0
  fi

  stage="$(mktemp -d)"
  if ! "$ar" t "$thin" > "$stage/members.txt" 2>/dev/null; then
    rm -rf "$stage"
    return 1
  fi
  while IFS= read -r member; do
    [ -n "$member" ] || continue
    case "$member" in
      /*) resolved="$member" ;;
      *)  resolved="$(dirname "$thin")/$member" ;;
    esac
    if [ ! -f "$resolved" ]; then
      printf '    missing thin member: %s\n' "$resolved" >&2
      rm -rf "$stage"
      return 1
    fi
    index=$((index + 1))
    cp "$resolved" "$stage/$(printf '%06d' "$index")_$(basename "$resolved")"
  done < "$stage/members.txt"
  if [ "$index" = 0 ]; then
    rm -rf "$stage"
    return 1
  fi
  "$ar" rcs "$dest" "$stage"/* >/dev/null 2>&1
  local status=$?
  rm -rf "$stage"
  [ "$status" = 0 ] && [ -s "$dest" ] && ! is_thin "$dest"
}

# pack_objects <destination.a> <root-dir>
# source_set targets produce objects but no archive; pack them into one.
pack_objects() {
  local dest="$1" root="$2" ar stage index=0 object
  ar="$(find_ar)" || return 1
  [ -d "$root" ] || return 1
  stage="$(mktemp -d)"
  while IFS= read -r object; do
    [ -n "$object" ] || continue
    index=$((index + 1))
    cp "$object" "$stage/$(printf '%07d' "$index")_$(basename "$object")"
  done < <(find "$root" -type f -name '*.o' 2>/dev/null | sort)
  if [ "$index" = 0 ]; then
    rm -rf "$stage"
    return 1
  fi
  mkdir -p "$(dirname "$dest")"
  rm -f "$dest"
  "$ar" rcs "$dest" "$stage"/* >/dev/null 2>&1
  local status=$?
  rm -rf "$stage"
  [ "$status" = 0 ] && [ -s "$dest" ]
}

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
    # Pure Blink: core and platform. webgtk_engine pulls the whole content
    # layer (autofill, safe_browsing, omnibox, optimization_guide), whose
    # browser-side files are not in this tree.
    blink) echo "third_party/blink/renderer/core:core third_party/blink/renderer/platform:platform" ;;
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
      echo "obj/third_party/blink/renderer/*/*.a obj/cc/*.a obj/ui/gl/*.a"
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

# Ninja aborts on the first input it cannot find, which hides the rest. When
# CHRONION_CHECK_INPUTS=1, report every input the graph expects but the tree
# lacks, so a whole batch can be restored in one pass.
if { [ "${CHRONION_CHECK_INPUTS:-0}" = 1 ] || [ "${CHECK_INPUTS_ONLY:-0}" = 1 ]; } \
   && [ -f "$OUT/build.ninja" ]; then
  log "checking graph inputs"
  python3 - "$OUT/build.ninja" "$OUT" "$TARGETS" <<'PY' || true
import os
import sys

ninja_file, out, wanted = sys.argv[1], os.path.abspath(sys.argv[2]), sys.argv[3].split()


def unescape(token):
    # GN escapes ':' and '$' in ninja target names as '$:' and '$$'.
    return token.replace('$:', ':').replace('$$', '$')


def read(path):
    with open(path, 'r', encoding='utf-8', errors='ignore') as handle:
        return handle.read().replace('$\n', ' ')


text = read(ninja_file)
edges, producer = [], {}
queue = [text]
seen = set()
while queue:
    for line in queue.pop().splitlines():
        if line.startswith('build '):
            # Labels contain ':', so split on the first ": " rather than ':'
            head, _, tail = line[6:].partition(': ')
            outputs = tuple(os.path.normpath(unescape(p)) for p in head.split())
            inputs = tuple(os.path.normpath(unescape(t)) for t in tail.split()[1:]
                           if t not in ('|', '||', '|@'))
            edges.append(inputs)
            for path in outputs:
                producer[path] = len(edges) - 1
        elif line.startswith(('subninja ', 'include ')):
            child = os.path.join(os.path.dirname(ninja_file), line.split(None, 1)[1].strip())
            if child not in seen and os.path.exists(child):
                seen.add(child)
                queue.append(read(child))

# Walk only the closure of the targets this layer asks ninja for: the file
# describes every target in the tree, including the tests.
stack = [path for path in wanted if path in producer]
if not stack:
    sys.exit('    graph inputs: cannot resolve %s in build.ninja' % ' '.join(wanted))
visited, needed = set(), set()
while stack:
    edge = producer.get(stack.pop())
    if edge is None or edge in visited:
        continue
    visited.add(edge)
    for path in edges[edge]:
        needed.add(path)
        if path in producer:
            stack.append(path)

os.chdir(out)
missing = [path for path in sorted(needed)
           if path not in producer and not os.path.exists(path)]
print('    graph inputs: %d missing in the closure of %s' % (len(missing), ' '.join(wanted)))
for path in missing[:6000]:
    print('    missing-input: %s' % path)
PY
  if [ "${CHECK_INPUTS_ONLY:-0}" = 1 ]; then
    exit 0
  fi
fi

# Compile one cheap, representative object first: a broken third-party header
# then costs seconds instead of the whole layer.
if [ "$LAYER" = blink ]; then
  SMOKE="$(ninja -C "$OUT" -t targets all 2>/dev/null \
           | grep -m1 -E '(^|/)net_address_utils\.o:' | cut -d: -f1 || true)"
  if [ -n "$SMOKE" ]; then
    log "smoke compile: $SMOKE"
    if ! ninja "${NINJA_ARGS[@]}" "$SMOKE"; then
      die "smoke compile failed; not starting the full $LAYER build"
    fi
  else
    warn "net_address_utils.o not in the graph; skipping smoke compile"
  fi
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
      if is_thin "$artifact"; then
        info "fattening thin archive $rel"
        fatten_archive "$artifact" "$DEST/lib/$rel" \
          || die "could not repack thin archive $rel"
      else
        cp "$artifact" "$DEST/lib/$rel"
      fi
      FOUND=$((FOUND + 1))
    done < <(find "$OUT" -path "$OUT/$pattern" -type f 2>/dev/null | sort)
  done

  # V8's core targets are source_sets: there is no libv8.a, only objects.
  if [ "$LAYER" = v8 ]; then
    for blob in snapshot_blob.bin v8_context_snapshot.bin; do
      if [ -f "$OUT/$blob" ]; then
        cp "$OUT/$blob" "$DEST/lib/$blob"
        FOUND=$((FOUND + 1))
      fi
    done
    if [ ! -f "$DEST/lib/obj/v8/libv8.a" ]; then
      log "packing obj/v8 objects (V8 targets are source_sets)"
      if pack_objects "$DEST/lib/libv8_objects.a" "$OUT/obj/v8"; then
        FOUND=$((FOUND + 1))
      else
        warn "no obj/v8 objects to pack"
      fi
    fi
  fi

  log "artifact inventory"
  while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    members="$("$(find_ar)" t "$lib" 2>/dev/null | wc -l)"
    if is_thin "$lib"; then
      die "thin archive escaped: ${lib#"$DEST/lib"/}"
    fi
    if [ "$members" -eq 0 ]; then
      warn "dropping empty archive ${lib#"$DEST/lib"/}"
      rm -f "$lib"
      FOUND=$((FOUND - 1))
      continue
    fi
    info "$(du -h "$lib" | cut -f1)  ${lib#"$DEST/lib"/}  ($members members)"
  done < <(find "$DEST/lib" -type f -name '*.a' 2>/dev/null | sort)

  TOTAL_BYTES="$(du -sb "$DEST/lib" | cut -f1)"
  info "total $(du -sh "$DEST/lib" | cut -f1) ($TOTAL_BYTES bytes)"

  {
    echo "layer=$LAYER"
    echo "targets=$TARGETS"
    echo "out=$OUT"
    echo "ninja_status=$NINJA_STATUS"
    echo "elapsed_seconds=$ELAPSED"
    echo "jobs=$JOBS"
    echo "gn_args_sha256=$(sha256sum "$ARGS_FILE" | cut -d' ' -f1)"
    echo "artifact_count=$FOUND"
    echo "total_bytes=$TOTAL_BYTES"
    echo "artifacts:"
    ( cd "$DEST/lib" && find . -type f -printf '%s %p\n' 2>/dev/null | sort -k2 )
  } > "$DEST/manifest.txt"

  if [ "$FOUND" = 0 ]; then
    info "no artifacts matched (the layer failed before producing output)"
  fi

  # A few KB means only archive indexes were shipped, never the objects.
  if [ "$NINJA_STATUS" = 0 ]; then
    case "$LAYER" in
      base|skia|v8)
        [ "$TOTAL_BYTES" -ge 1048576 ] \
          || die "layer $LAYER produced only $TOTAL_BYTES bytes (< 1 MB); artifacts are not usable"
        ;;
    esac
  fi
fi

if [ "$NINJA_STATUS" != 0 ]; then
  die "layer $LAYER failed (ninja exit $NINJA_STATUS)"
fi
log "layer $LAYER OK"
