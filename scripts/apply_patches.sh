#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Apply every surgical Chronion fix to a freshly restored source tree.
#
# The archive is a *pruned* Chromium checkout: whole dependency subtrees are
# gone, a handful of files were dropped, and a few build files were rolled
# slightly ahead of the sources they describe. Each fix below is the smallest
# change that makes the pruned tree build; none of them alter Chromium
# behaviour in a way an embedder can observe.
#
# The script is idempotent: every step detects its own effect and skips.
#
#   scripts/apply_patches.sh [--dir <chromium-src>] [--dry-run] [--no-stubs]
#
# Exit status is 1 when a patch's context cannot be found, which means the
# archive changed under us and the patch needs a review.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
DRY_RUN=0
APPLY_STUBS=1

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --no-stubs) APPLY_STUBS=0; shift ;;
    -h|--help) sed -n '2,18p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$SRC/DEPS" ] || die "no Chromium tree at $SRC (run scripts/fetch_source.sh first)"

# ---------------------------------------------------------------------------
# Text patches
# ---------------------------------------------------------------------------
# Every entry carries a marker string so a second run is a no-op even if the
# replacement text itself is not unique.
log "applying source and GN text patches"

export CHRONION_SRC="$SRC" CHRONION_DRY_RUN="$DRY_RUN"

# CIPD binaries and Chromium build tools can land without their executable bit
# often enough to be worth a sweep; gperf and clang-format are invoked directly
# by Blink generators.
find "$SRC/third_party" -path '*/cipd/bin/*' -type f -exec chmod +x {} + 2>/dev/null || true
find "$SRC/buildtools" -type f \
  \( -name 'clang-format' -o -name 'clang-format-diff.py' -o -name 'cc_bindings_from_rs' -o -name 'rustfmt' \) \
  -exec chmod u+x {} + 2>/dev/null || true

python3 - <<'PY'
import os
import sys

SRC = os.environ['CHRONION_SRC']
DRY_RUN = os.environ.get('CHRONION_DRY_RUN') == '1'

applied = 0
skipped = 0
failed = []


def patch(rel, old, new, marker):
    """Replace `old` with `new` in `rel`, skipping when `marker` is present."""
    global applied, skipped
    path = os.path.join(SRC, rel)
    if not os.path.exists(path):
        failed.append('%s: file is missing' % rel)
        print('    MISSING  %s' % rel)
        return
    with open(path, encoding='utf-8', errors='surrogateescape') as handle:
        text = handle.read()

    if marker in text or new in text:
        skipped += 1
        print('    skip     %s' % rel)
        return
    if old not in text:
        failed.append('%s: context not found' % rel)
        print('    FAILED   %s (context not found)' % rel)
        return
    if DRY_RUN:
        applied += 1
        print('    would    %s' % rel)
        return
    with open(path, 'w', encoding='utf-8', errors='surrogateescape') as handle:
        handle.write(text.replace(old, new, 1))
    applied += 1
    print('    patched  %s' % rel)


def append(rel, text, marker):
    """Append `text` to `rel` once, skipping when `marker` is present."""
    global applied, skipped
    path = os.path.join(SRC, rel)
    if not os.path.exists(path):
        failed.append('%s: file is missing' % rel)
        print('    MISSING  %s' % rel)
        return
    with open(path, encoding='utf-8', errors='surrogateescape') as handle:
        current = handle.read()
    if marker in current:
        skipped += 1
        print('    skip     %s' % rel)
        return
    if DRY_RUN:
        applied += 1
        print('    would    %s' % rel)
        return
    with open(path, 'a', encoding='utf-8', errors='surrogateescape') as handle:
        handle.write(text)
    applied += 1
    print('    patched  %s' % rel)


# --- GN: two `///` import typos (three slashes where one root marker belongs).
patch('third_party/libFuzzer/BUILD.gn',
      'import("///build/config/sanitizers/sanitizers.gni")',
      'import("//build/config/sanitizers/sanitizers.gni")',
      'import("//build/config/sanitizers/sanitizers.gni")')

patch('ui/base/clipboard/BUILD.gn',
      'import("///build/config/ozone.gni")',
      'import("//build/config/ozone.gni")',
      'import("//build/config/ozone.gni")')

# --- GN: rust cxx bindings must be a public dep.
# The generated header is part of this target's public interface, so
# dependents need the gen action in their own closure. With a private dep the
# header exists in the build graph but not in a dependent target's inputs.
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

# --- GN: pin the core closure in //gn_all.
# V8's metagen runs `gn desc` against a temporary build dir and compares the
# resulting target graph with the one `gn gen out/core` produced. Making the
# renderer-only core a root target keeps both views identical; without it,
# metagen sees only //content/shell and regenerates a different instance-type
# table than Torque emits.
#
# The browser shell is replaced, not kept alongside: //content/shell is
# browser-process code and drags pruned browser-only files (//components/ukm,
# //tools/code_coverage, ...) into the root graph.
patch('BUILD.gn',
      '''group("gn_all") {
  deps = [
    "//content/shell:content_shell",
  ]
''',
      '''group("gn_all") {
  deps = [
    # Chronion: the renderer-only core is the default root target so that a
    # plain `gn gen out/core` and V8 metagen's temporary `gn desc` resolve the
    # same target graph.
    "//third_party/blink/renderer/webgtk:webgtk_engine",
  ]
''',
      '"//third_party/blink/renderer/webgtk:webgtk_engine",')

# --- Missing includes in the pruned tree.
patch('base/allocator/partition_allocator/src/partition_alloc/internal_allocator_forward.h',
      '#include <new>\n',
      '#include <stddef.h>\n#include <new>\n',
      '#include <stddef.h>')

patch('base/debug/proc_maps_linux.cc',
      '#include <stddef.h>\n',
      '#include <stddef.h>\n#include <string.h>\n',
      '#include <string.h>')

# --- C++23 gaps in libstdc++ 14.
# The M143 tree assumes a newer libstdc++ than the one shipped by the CI
# image's gcc-13/14. Each replacement is behaviourally identical.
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
      # The marker must keep the 6-space indent: the same call already exists
      # with a different indent further down the file.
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

# --- Torque: stop treating unused macros as a lint failure.
# test-torque.tq stays in v8/BUILD.gn's torque_files so the generated headers
# keep matching the checked-in Torque output, but its test-only macros have no
# users in the core build. Suppress the report rather than dropping the file.
patch('v8/src/torque/implementation-visitor.cc',
      '''    if (!ignore) {
      Lint("Macro '", macro->ReadableName(), "' is never used.")
          .Position(macro->IdentifierPosition());
    }
''',
      '''    if (!ignore) {
      // Chronion: unused macros are expected in the pruned core build. The
      // test-only macros from test-torque.tq have no users here, and failing
      // the torque run for them would force dropping the file (which would
      // desynchronise the generated headers).
      continue;
    }
''',
      'Chronion: unused macros are expected')

print('\n    text patches: %d applied, %d already in place, %d failed'
      % (applied, skipped, len(failed)))
if failed:
    for line in failed:
        print('    ! %s' % line, file=sys.stderr)
    sys.exit(1)

# --- Include paths for the libraries the pruned tree only stubs.
# Their BUILD.gn stubs compile the sources but declare no include_dirs, so the
# compiler cannot see a library's own `#include "lib/..."` paths. The real
# BUILD.gn files cannot be used: they reference targets the stubs never define.
patch('build/config/compiler/BUILD.gn',
      '''config("compiler") {
  asmflags = []
  cflags = []
  cflags_c = []
  cflags_cc = []
  cflags_objc = []
  cflags_objcc = []
''',
      '''config("compiler") {
  # Chronion: the pruned tree stubs some libraries' BUILD.gn, which drops the
  # include_dirs those targets would normally export; ANGLE compiles
  # <spirv/unified1/spirv.hpp> and dawn headers through these roots.
  include_dirs = [
    "//third_party/webrtc",
    "//third_party/spirv-headers/src/include",
    "//third_party/dawn/include",
  ]
  asmflags = []
  cflags = []
  cflags_c = []
  cflags_cc = []
  cflags_objc = []
  cflags_objcc = []
''',
      '"//third_party/dawn/include",')

# rtc_base/system/arch.h comes from the restored checkout, but the tree's own
# stub of it is used when the checkout is absent, so state the host's byte
# order explicitly as well.
patch('build/config/compiler/BUILD.gn',
      '''  rustflags = []
  ldflags = []
  defines = []
''',
      '''  rustflags = []
  ldflags = []
  # Chronion: rtc_base/system/arch.h is stubbed, so name the host platform and
  # byte order here; rtc_base headers branch on all of them.
  defines = [
    "WEBRTC_POSIX=1",
    "WEBRTC_LINUX=1",
    "WEBRTC_ARCH_X86_FAMILY=1",
    "WEBRTC_ARCH_LITTLE_ENDIAN=1",
    "WEBRTC_LITTLE_ENDIAN=1",
  ]
''',
      '"WEBRTC_LINUX=1",')

# --- quiche's real BUILD.gn depends on a couple of net targets, and net is
# stubbed, so declare the missing ones instead of restoring all of net.
append('net/BUILD.gn',
       '''
# Chronion: referenced by //net/third_party/quiche's real BUILD.gn.
group("net_export_header") {
}
''',
       'group("net_export_header")')
PY

# ---------------------------------------------------------------------------
# Structural patches
# ---------------------------------------------------------------------------
write_if_missing() {
  local path="$1"
  if [ -f "$path" ]; then
    info "skip     ${path#"$SRC"/}"
    return
  fi
  if [ "$DRY_RUN" = 1 ]; then
    info "would    ${path#"$SRC"/}"
    return
  fi
  mkdir -p "$(dirname "$path")"
  cat > "$path"
  info "created  ${path#"$SRC"/}"
}

# --- llvm-libc: the pruned tree ships no sources at all, but V8 includes
# third_party/llvm-libc/src/shared/math.h and calls 18 double-precision
# entry points from it.
# --- mojom arguments the archive's template does not read.
# The archive carries its own mojom.gni: newer than the snapshot in places (it
# reads rust_typemaps) and older in others (it has no component_deps_blink,
# overridden_deps_blink or mojom_blink_source_deps). The prune also left an
# assert(defined(invoker.component_deps_blink)) with no code that reads the
# argument, so a blink mojom target failed whichever way it went. The assert
# goes, and every argument a current mojom() knows but this copy does not read
# becomes a not_needed() guard, so callers may pass it or leave it out.
log "reconciling the archive's mojom.gni with its callers"
python3 - <<'PY'
import os
import re

MODERN_ARGS = [
    'blink_cpp_configs',
    'blink_cpp_proxy_target',
    'blink_cpp_typemaps',
    'check_includes_blink',
    'component_deps',
    'component_deps_blink',
    'component_macro_prefix',
    'component_output_prefix',
    'cpp_configs',
    'cpp_only',
    'cpp_proxy_target',
    'cpp_typemaps',
    'deps',
    'disable_variants',
    'disallow_interfaces',
    'disallow_native_types',
    'enable_js_fuzzing',
    'enable_mojolpm_fuzzing',
    'enabled_features',
    'export_class_attribute',
    'export_class_attribute_blink',
    'export_class_attribute_shared',
    'export_define',
    'export_define_blink',
    'export_define_shared',
    'export_header',
    'export_header_blink',
    'extra_cpp_template_paths',
    'generate_java',
    'generate_legacy_js_bindings',
    'generate_rust',
    'import_dirs',
    'input_root_override',
    'js_generate_struct_deserializers',
    'macro_prefix',
    'mojom_blink_source_deps',
    'mojom_source_deps',
    'output_prefix',
    'overridden_deps',
    'overridden_deps_blink',
    'parser_deps',
    'public_deps',
    'scramble_message_ids',
    'sources',
    'testonly',
    'ts_typemaps',
    'visibility',
    'visibility_blink',
    'webui_module_path'
]

path = os.path.join(os.environ['CHRONION_SRC'],
                    'mojo', 'public', 'tools', 'bindings', 'mojom.gni')
with open(path, encoding='utf-8') as handle:
    text = handle.read()

assert_pattern = re.compile(
    r'^[ \t]*assert\(\s*defined\(invoker\.component_deps_blink\)\s*\)[ \t]*\n',
    re.MULTILINE)
text, dropped = assert_pattern.subn('', text)

# Only what template("mojom") itself reads matters: the same file reads some of
# these in mojom_component() and friends, which does not help a mojom() caller.
marker = 'template("mojom") {\n'
index = text.index(marker) + len(marker)
depth = 1
scan = index
while scan < len(text) and depth:
    if text[scan] == '{':
        depth += 1
    elif text[scan] == '}':
        depth -= 1
    scan += 1
body = text[index:scan - 1]

# defined(invoker.x) does not count as reading x for gn's unused check, so a
# name that only appears in such a guard still needs one.
without_guards = re.sub(r'defined\(\s*invoker\.[A-Za-z0-9_]+\s*\)', '', body)
read = set(re.findall(r'invoker\.([A-Za-z0-9_]+)', without_guards))
missing = [name for name in MODERN_ARGS if name not in read]
guarded = [name for name in missing
           if 'not_needed(invoker, [ "%s" ])' % name in body]
todo = [name for name in missing if name not in guarded]

if todo:
    shim = ''.join(
        '  if (defined(invoker.%s)) {\n'
        '    not_needed(invoker, [ "%s" ])\n'
        '  }\n' % (name, name) for name in todo)
    text = text[:index] + shim + text[index:]

with open(path, 'w', encoding='utf-8') as handle:
    handle.write(text)

print('    dropped %d orphaned assert(s), guarded %d argument(s)'
      % (dropped, len(todo)))
PY

log "installing the llvm-libc math shim"
SHIM_SRC="$REPO_ROOT/shims/llvm_libc_shared_math.h"
SHIM_DST="$SRC/third_party/llvm-libc/src/shared/math.h"
if [ -f "$SHIM_DST" ] && cmp -s "$SHIM_SRC" "$SHIM_DST"; then
  info "skip     third_party/llvm-libc/src/shared/math.h"
elif [ "$DRY_RUN" = 1 ]; then
  info "would    third_party/llvm-libc/src/shared/math.h"
else
  mkdir -p "$(dirname "$SHIM_DST")"
  cp "$SHIM_SRC" "$SHIM_DST"
  info "installed third_party/llvm-libc/src/shared/math.h"
fi

# --- //third_party/closure_compiler is pruned, but ash/webui BUILD.gn files
# still import it. The core build never instantiates these templates.
log "writing //third_party/closure_compiler stubs"
write_if_missing "$SRC/third_party/closure_compiler/closure_args.gni" <<'EOF'
# Chronion stub for the pruned //third_party/closure_compiler.
# The core build never runs Closure; the variables exist so build files that
# reference them parse.
closure_args = []
closure_args_no_checks = []
EOF

write_if_missing "$SRC/third_party/closure_compiler/compile_js.gni" <<'EOF'
# Chronion stub for the pruned //third_party/closure_compiler.
#
# Several ash/webui BUILD.gn files import this file, but the renderer-only core
# never instantiates the templates. Empty groups keep every dep label
# resolvable without pulling in the Closure toolchain.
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

# --- components/policy: the templates directory and the pydeps file that
# `action_with_pydeps` reads at gen time are both pruned.
log "restoring components/policy/resources inputs"
POLICY_TEMPLATES="$SRC/components/policy/resources/templates"
if [ -d "$POLICY_TEMPLATES" ]; then
  info "skip     components/policy/resources/templates/"
elif [ "$DRY_RUN" = 1 ]; then
  info "would    components/policy/resources/templates/"
else
  mkdir -p "$POLICY_TEMPLATES"
  info "created  components/policy/resources/templates/"
fi

# action_with_pydeps derives the path as `script + "deps"`, so the formatter's
# script needs resources/policy_templates.pydeps. An empty file is valid: it
# only declares extra ninja inputs.
write_if_missing "$SRC/components/policy/resources/policy_templates.pydeps" <<'EOF'
# Chronion stub: the pruned tree drops the generated pydeps for
# resources/policy_templates.py. `action_with_pydeps` only reads this file to
# add Python sources as ninja inputs, so an empty list is valid.
EOF

# --- GN stubs: missing-only overlay.
# GN parses every BUILD.gn reachable from the root, including files for
# test-only and browser-only targets that are never built. The prune removed
# whole subtrees, so those imports fail at gen time. The WebGTK reference
# repository keeps a frozen snapshot of the empty BUILD.gn files its own
# pruned archive needed; overlaying only the files that are missing keeps every
# real file intact.
if [ "$APPLY_STUBS" = 1 ]; then
  log "overlaying GN stubs for pruned subtrees"
  STUBS=""
  if [ -n "${CHRONION_GN_STUBS:-}" ]; then
    STUBS="$CHRONION_GN_STUBS"
  else
    WEBGTK_DIR="$SRC/.chronion-tools/webgtk"
    if [ ! -d "$WEBGTK_DIR/scripts/gn_stubs" ]; then
      info "cloning the WebGTK stub snapshot"
      rm -rf "$WEBGTK_DIR"
      if ! git clone --depth 1 -q https://github.com/M5Devs/webgtk.git "$WEBGTK_DIR"; then
        warn "could not clone the stub snapshot (offline?)"
      fi
    fi
    if [ -d "$WEBGTK_DIR/scripts/gn_stubs" ]; then
      STUBS="$WEBGTK_DIR/scripts/gn_stubs"
    fi
  fi

  if [ -n "$STUBS" ] && [ -d "$STUBS" ]; then
    OVERLAY_ARGS=("$STUBS" "$SRC")
    if [ "$DRY_RUN" = 1 ]; then
      OVERLAY_ARGS+=(--dry-run)
    fi
    python3 "$REPO_ROOT/scripts/overlay_gn_stubs.py" "${OVERLAY_ARGS[@]}"
  else
    warn "stub snapshot unavailable; gn gen may fail on pruned BUILD.gn imports"
  fi
else
  log "skipping GN stubs (--no-stubs)"
fi

# --- Rust: drop vendored sources that the prune removed.
log "pruning missing vendored Rust sources"
PRUNE_ARGS=(--root "$SRC")
if [ "$DRY_RUN" = 1 ]; then
  PRUNE_ARGS+=(--dry-run)
fi
python3 "$REPO_ROOT/scripts/prune_rust_sources.py" "${PRUNE_ARGS[@]}"

# The stub overlay can install BUILD.gn files that list .mojom sources the
# prune removed, so restore those after the overlay, for the blink closure only.
if [ "$DRY_RUN" = 0 ] \
   && { [ -z "${CHRONION_LAYER:-}" ] || [ "${CHRONION_LAYER}" = blink ] \
        || [ "${CHRONION_LAYER}" = all ]; }; then
  log "restoring .mojom sources referenced by the stub overlay"
  "$REPO_ROOT/scripts/restore_deps.sh" --dir "$SRC" --mojoms-only \
    || warn "mojom restore pass failed"
fi



# --- More libstdc++ 14 gaps. libstdc++'s std::string::const_iterator is a
# wrapped iterator, and its consteval support rejects call sites libc++ accepts.
python3 - "$SRC" <<'PY'
import os
import sys

src = sys.argv[1]


def sub(path, old, new):
    full = os.path.join(src, path)
    try:
        text = open(full, encoding='utf-8').read()
    except FileNotFoundError:
        return
    if old not in text:
        return
    open(full, 'w', encoding='utf-8').write(text.replace(old, new))
    print('    patched ' + path)


sub('net/cookies/cookie_util.cc', 'std::string::const_iterator',
    'std::string_view::const_iterator')
sub('sql/database.h', 'consteval Tag(const char* tag_value)',
    'constexpr Tag(const char* tag_value)')
PY

# --- std::ranges::starts_with is C++23 and libstdc++ 14 has no overload for it.
python3 - "$SRC/crypto/unexportable_key_software_unsecure.cc" <<'PY'
import sys

path = sys.argv[1]
try:
    text = open(path, encoding='utf-8').read()
except FileNotFoundError:
    raise SystemExit(0)
if 'std::ranges::starts_with(' not in text:
    raise SystemExit(0)
text = text.replace('std::ranges::starts_with(', 'base::StartsWith(')
if 'base/strings/string_util.h' not in text:
    lines = text.split('\n')
    last = max(i for i, line in enumerate(lines) if line.startswith('#include '))
    lines.insert(last + 1, '#include "base/strings/string_util.h"')
    text = '\n'.join(lines)
open(path, 'w', encoding='utf-8').write(text)
print('    patched crypto/unexportable_key_software_unsecure.cc')
PY

log "done"
