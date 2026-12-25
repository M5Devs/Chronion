#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Apply the Chronion patches to a Chromium source tree.
#
# The tree is upstream chromium/src at e51718ab88d7541ff94dd6460b0b1d4dba1d21e2,
# so nothing here repairs a pruned or hand-assembled archive: every patch is a
# change this project wants on top of upstream, and every patch is idempotent.
# A patch whose context is absent is reported and skipped, so a tree that has
# already moved on cannot be broken by a stale hunk; set
# CHRONION_STRICT_PATCHES=1 to make that an error instead.
#
#   scripts/apply_patches.sh [--dir <src>] [--dry-run] [--stubs]
#
#   --dir       Chromium source tree (default $CHRONION_SRC or ./src)
#   --dry-run   report what would change
#   --stubs     also overlay the optional GN stubs / Rust source pruning, which
#               only matter for the older pruned archive
#
# What is patched, and why:
#   * //BUILD.gn gn_all — the root closure is the layer's real targets, so a
#     plain `gn gen out/core` generates exactly what the layer builds.
#   * libstdc++ 14 gaps — the tree assumes a newer standard library than the
#     CI image ships; each rewrite is behaviourally identical.
#   * rust_cxx.gni — the generated header is part of the target's public
#     interface, so it belongs in public_deps.
#   * two missing standard includes, which upstream gets from a prefix header.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
DRY_RUN=0
APPLY_STUBS=0
LAYER="${CHRONION_LAYER:-base}"

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --stubs) APPLY_STUBS=1; shift ;;
    --layer) LAYER="$2"; shift 2 ;;
    -h|--help) sed -n '2,26p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$SRC/DEPS" ] || die "no Chromium tree at $SRC (run scripts/fetch_source.sh first)"

write_if_missing() {
  local path="$1"
  if [ -f "$path" ]; then
    info "skip     ${path#"$SRC"/}"
    return
  fi
  if [ "$DRY_RUN" = 1 ]; then
    info "would    ${path#"$SRC"/}"
    cat > /dev/null
    return
  fi
  mkdir -p "$(dirname "$path")"
  cat > "$path"
  info "created  ${path#"$SRC"/}"
}

# CIPD binaries can land without their executable bit; Blink's generators run
# clang-format and gperf directly from the tree.
log "fixing tool permissions"
find "$SRC/third_party" -path '*/cipd/bin/*' -type f -exec chmod +x {} + 2>/dev/null || true
find "$SRC/buildtools" -type f \
  \( -name 'clang-format' -o -name 'clang-format-diff.py' -o -name 'cc_bindings_from_rs' -o -name 'rustfmt' \) \
  -exec chmod u+x {} + 2>/dev/null || true

export CHRONION_SRC="$SRC" CHRONION_DRY_RUN="$DRY_RUN" CHRONION_LAYER="$LAYER"

log "applying source and GN text patches"

python3 - <<'PY'
import os
import re
import sys

SRC = os.environ['CHRONION_SRC']
DRY_RUN = os.environ.get('CHRONION_DRY_RUN') == '1'
LAYER = os.environ.get('CHRONION_LAYER', 'base')
STRICT = os.environ.get('CHRONION_STRICT_PATCHES') == '1'

applied = 0
skipped = 0
problems = []


def patch(rel, old, new, marker):
    """Replace `old` with `new` in `rel` once, skipping when `marker` is there."""
    global applied, skipped
    path = os.path.join(SRC, rel)
    if not os.path.exists(path):
        problems.append('%s: file is missing' % rel)
        print('    MISSING  %s' % rel)
        return
    with open(path, encoding='utf-8', errors='surrogateescape') as handle:
        text = handle.read()

    # `new in text` only proves the patch landed when the replacement is
    # longer than what it replaced; a deletion needs its marker.
    if marker in text or (len(new) > len(old) and new in text):
        skipped += 1
        print('    skip     %s' % rel)
        return
    if old not in text:
        problems.append('%s: context not found' % rel)
        print('    unchanged %s (context not found)' % rel)
        return
    if DRY_RUN:
        applied += 1
        print('    would    %s' % rel)
        return
    with open(path, 'w', encoding='utf-8', errors='surrogateescape') as handle:
        handle.write(text.replace(old, new, 1))
    applied += 1
    print('    patched  %s' % rel)


# --- GN: the root build file is the layer's real targets.
# The root BUILD.gn decides what `gn gen` writes, because gn generates the
# closure of the targets that file declares. Upstream's version declares the
# browser's builder groups, which pull in content, media, dawn, swiftshader,
# webrtc and ffmpeg — the whole tree — even for a core build. Chronion replaces
# the file with the layer's own targets, so `gn gen out/core` writes exactly
# what the layer compiles, and V8's metagen — which regenerates the same graph
# in a temporary directory and compares — sees one consistent closure.
LAYER_ROOTS = {
    'base': ['//base'],
    'skia': ['//skia'],
    # //v8:v8_snapshot is visible only to //v8:*, so the snapshot comes in
    # through //v8 itself rather than from the root group.
    'v8': ['//v8'],
    'blink': [
        '//third_party/blink/renderer/core:core',
        '//third_party/blink/renderer/platform:platform',
    ],
}
roots = LAYER_ROOTS.get(LAYER, ['//base'])
marker = 'Chronion: the root build file is the layer'
path = os.path.join(SRC, 'BUILD.gn')
current = ''
if os.path.exists(path):
    with open(path, encoding='utf-8', errors='surrogateescape') as handle:
        current = handle.read()
if marker in current and all('"%s"' % root in current for root in roots):
    print('    skip     BUILD.gn (root already pinned to %s)' % LAYER)
    skipped += 1
else:
    body = ['# %s\n' % marker,
            '#\n',
            '# Generated by scripts/apply_patches.sh for the `%s` layer;\n' % LAYER,
            '# the upstream file declares the browser builder groups, which pull the\n',
            '# whole tree into the graph. Layer roots live in\n',
            '# scripts/apply_patches.sh (LAYER_ROOTS).\n',
            '\n',
            'group("gn_all") {\n',
            '  testonly = false\n',
            '\n',
            '  deps = [\n']
    body += ['    "%s",\n' % root for root in roots]
    body += ['  ]\n', '}\n']
    if DRY_RUN:
        print('    would    BUILD.gn (root -> %s)' % ' '.join(roots))
        applied += 1
    else:
        with open(path, 'w', encoding='utf-8', errors='surrogateescape') as handle:
            handle.write(''.join(body))
        applied += 1
        print('    patched  BUILD.gn (root -> %s)' % ' '.join(roots))

# --- GN: keep the GPU stack out of the skia layer.
# skia/BUILD.gn imports //gpu/vulkan/features.gni unconditionally, and that
# file reaches //gpu/config, //media, //net and //pdf: a skia layer that needs
# the browser's whole graphics-to-ffmpeg chain to generate. The import is only
# read inside `if (skia_support_gpu)`, so guard it with the same condition.
# skia_support_gpu is assigned by //skia/features.gni (it is use_blink, not a
# declare_arg), so the guard has to come after that import — and the argument
# cannot be set from args.gn at all.
GUARD = ('if (skia_support_gpu) {\n'
         '  import("//gpu/vulkan/features.gni")\n'
         '}')
patch('skia/BUILD.gn',
      'import("//build/config/features.gni")\n'
      'import("//gpu/vulkan/features.gni")\n',
      'import("//build/config/features.gni")\n',
      GUARD)
patch('skia/BUILD.gn',
      'import("features.gni")',
      'import("features.gni")\n' + GUARD,
      GUARD)

# --- GN: rust cxx bindings must be a public dep.
# The generated header is part of this target's public interface, so
# dependents need the gen action in their own closure.
patch('third_party/rust/cxx/chromium_integration/rust_cxx.gni',
      '''    deps += [
      ":${target_name}_gen",
      "//build/rust:cxx_cppdeps",
    ]
''',
      '''    deps += [ "//build/rust:cxx_cppdeps" ]
    # Chronion: the generated header is a public header of this target.
    public_deps = [ ":${target_name}_gen" ]
''',
      'public_deps = [ ":${target_name}_gen" ]')

# --- Missing standard includes, which upstream gets from a prefix header.
patch('base/allocator/partition_allocator/src/partition_alloc/internal_allocator_forward.h',
      '#include <new>\n',
      '#include <stddef.h>\n#include <new>\n',
      '#include <stddef.h>')

patch('base/debug/proc_maps_linux.cc',
      '#include <stddef.h>\n',
      '#include <stddef.h>\n#include <string.h>\n',
      '#include <string.h>')

# --- C++23 gaps in libstdc++ 14.
# The M143 tree assumes a newer standard library than the CI image ships. Each
# replacement is behaviourally identical, so a tree that already has the newer
# spelling simply skips.
patch('base/containers/span.h',
      '    std::ranges::move(std::vector(std::from_range, src), dst.begin());',
      '''    std::vector<T> buffer(src.begin(), src.end());
    std::ranges::move(buffer, dst.begin());''',
      'std::vector<T> buffer(src.begin(), src.end());')

patch('base/containers/to_vector.h',
      '  return {std::from_range, std::forward<Range>(range)};',
      '''  std::vector<T> result;
  if constexpr (std::ranges::sized_range<Range>) {
    result.reserve(std::ranges::size(range));
  }
  for (auto&& item : range) {
    result.emplace_back(std::forward<decltype(item)>(item));
  }
  return result;''',
      'std::vector<T> result;')

patch('base/sampling_heap_profiler/sampling_heap_profiler.cc',
      '  return std::vector<const char*>(std::from_range, strings_);',
      '  return std::vector<const char*>(strings_.begin(), strings_.end());',
      'std::vector<const char*>(strings_.begin(), strings_.end())')

patch('base/strings/utf_string_conversions.cc',
      '      dest_str->assign_range(src_str);',
      '      dest_str->assign(src_str.begin(), src_str.end());',
      '      dest_str->assign(src_str.begin(), src_str.end());')

patch('base/strings/strcat_internal.h',
      '''  dest.resize_and_overwrite(total_size, [&](CharT* p, size_t n) {
    // SAFETY: `std::basic_string::resize_and_overwrite` guarantees that the
    // range `[p, p + n]` is valid.
    UNSAFE_BUFFERS(base::span to_overwrite(p, n));
    auto write_it = to_overwrite.begin();

    // The first `initial_size` characters are guaranteed to be the previous
    // contents of `dest`.
    write_it += base::checked_cast<ptrdiff_t>(initial_size);

    // Copy each string into the destination, resetting `write_it` as we go.
    for (const StringT& str : strings) {
      write_it = std::ranges::copy(str, write_it).out;
    }
    return n;
  });
''',
      '''  dest.resize(total_size);
  {
    // SAFETY: `dest` was just resized to `total_size`, so the range
    // `[data(), data() + size())` is a valid buffer.
    UNSAFE_BUFFERS(base::span to_overwrite(dest.data(), total_size));
    auto write_it = to_overwrite.begin();

    // The first `initial_size` characters are guaranteed to be the previous
    // contents of `dest`.
    write_it += base::checked_cast<ptrdiff_t>(initial_size);

    // Copy each string into the destination, resetting `write_it` as we go.
    for (const StringT& str : strings) {
      write_it = std::ranges::copy(str, write_it).out;
    }
  }
''',
      'dest.resize(total_size);')

patch('base/vlog.cc',
      '  vmodule_levels.append_range(std::views::as_rvalue(additional_vmodule_levels));',
      '''  for (auto& level : additional_vmodule_levels) {
    vmodule_levels.push_back(std::move(level));
  }''',
      'vmodule_levels.push_back(std::move(level));')

print('\n    text patches: %d applied, %d already in place, %d unchanged'
      % (applied, skipped, len(problems)))
for line in problems:
    print('    ! %s' % line)
if problems and STRICT:
    sys.exit(1)
PY

# ---------------------------------------------------------------------------
# Structural patches
# ---------------------------------------------------------------------------
# --- llvm-libc: only when the tree has no sources for it. V8 includes
# third_party/llvm-libc/src/shared/math.h, and the shim forwards its 18
# double-precision entry points to libm.
SHIM_SRC="$REPO_ROOT/shims/llvm_libc_shared_math.h"
SHIM_DST="$SRC/third_party/llvm-libc/src/shared/math.h"
log "llvm-libc math shim"
if [ -s "$SHIM_DST" ] && ! cmp -s "$SHIM_SRC" "$SHIM_DST"; then
  info "skip     third_party/llvm-libc/src/shared/math.h (tree ships its own)"
elif [ "$DRY_RUN" = 1 ]; then
  info "would    third_party/llvm-libc/src/shared/math.h"
else
  mkdir -p "$(dirname "$SHIM_DST")"
  cp "$SHIM_SRC" "$SHIM_DST"
  info "installed third_party/llvm-libc/src/shared/math.h"
fi

# --- //third_party/closure_compiler ships with the tree; the stubs only matter
# when it is absent (ash/webui build files import it at parse time).
log "closure_compiler stubs (only if absent)"
write_if_missing "$SRC/third_party/closure_compiler/closure_args.gni" <<'EOF'
# Chronion stub: the core build never runs Closure, but build files import
# these variables at parse time.
closure_args = []
closure_args_no_checks = []
EOF

write_if_missing "$SRC/third_party/closure_compiler/compile_js.gni" <<'EOF'
# Chronion stub: empty groups keep every dep label resolvable without pulling
# in the Closure toolchain.
import("//third_party/closure_compiler/closure_args.gni")

template("compile_js") {
  group(target_name) {
    not_needed(invoker, "*")
  }
}

template("js_library") {
  group(target_name) {
    not_needed(invoker, "*")
  }
}

template("js_binary") {
  group(target_name) {
    not_needed(invoker, "*")
  }
}

template("js_type_check") {
  group(target_name) {
    not_needed(invoker, "*")
  }
}

template("js_unittest") {
  group(target_name) {
    not_needed(invoker, "*")
  }
}
EOF

if [ "$APPLY_STUBS" = 1 ]; then
  log "overlaying GN stubs for pruned subtrees (archive compatibility)"
  STUBS="${CHRONION_GN_STUBS:-}"
  if [ -z "$STUBS" ]; then
    WEBGTK_DIR="$SRC/.chronion-tools/webgtk"
    if [ ! -d "$WEBGTK_DIR/scripts/gn_stubs" ]; then
      rm -rf "$WEBGTK_DIR"
      git clone --depth 1 -q https://github.com/M5Devs/webgtk.git "$WEBGTK_DIR" \
        || warn "could not clone the stub snapshot (offline?)"
    fi
    [ -d "$WEBGTK_DIR/scripts/gn_stubs" ] && STUBS="$WEBGTK_DIR/scripts/gn_stubs"
  fi
  if [ -n "$STUBS" ] && [ -d "$STUBS" ]; then
    STUB_ARGS=("$STUBS" "$SRC")
    [ "$DRY_RUN" = 1 ] && STUB_ARGS+=(--dry-run)
    python3 "$REPO_ROOT/scripts/overlay_gn_stubs.py" "${STUB_ARGS[@]}"
  else
    warn "stub snapshot unavailable"
  fi

  log "pruning missing vendored Rust sources (archive compatibility)"
  PRUNE_ARGS=(--root "$SRC")
  [ "$DRY_RUN" = 1 ] && PRUNE_ARGS+=(--dry-run)
  python3 "$REPO_ROOT/scripts/prune_rust_sources.py" "${PRUNE_ARGS[@]}"
else
  info "skip     GN stubs and Rust pruning (--stubs enables them)"
fi

log "done"
