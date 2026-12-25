#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Restore the git dependencies the source tarball does not carry.
#
# `chromium_143_diet.tar.gz` is a checkout of chromium/src at
# e51718ab88d7541ff94dd6460b0b1d4dba1d21e2. It holds every file the src git
# repository tracks — submodules such as //third_party/abseil-cpp and
# //third_party/zlib included — and none of the repositories DEPS lists:
# //v8, //third_party/skia, //third_party/icu, //third_party/perfetto and the
# rest are separate git repositories that gclient would have checked out.
#
# This script reads the tree's own DEPS and restores those checkouts at the
# revisions DEPS pins, so no revision is ever guessed here.
#
#   scripts/restore_deps.sh [--dir <src>] [--preset <layer>] [--only <paths>]
#                           [--missing-list <file>] [--gen-gaps]
#                           [--verify] [--force] [--list]
#
#   --preset        what a layer needs: base | skia | v8 | blink | all
#   --only          comma separated src-relative DEPS paths
#                   (third_party/icu,v8)
#   --missing-list  restore the DEPS checkout that owns each missing path
#   --gen-gaps      run `gn gen`, restore what it cannot load, repeat
#   --verify        report what is missing; no network access
#   --list          print the presets and the DEPS entry count
#
# Checkouts arrive as gitiles `+archive` tarballs (codeload tarballs for github
# URLs), retried, and are skipped when the directory already has files.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${CHRONION_SRC:-$REPO_ROOT/src}"
PRESET="${CHRONION_LAYER:-}"
ONLY=""
MISSING_LIST="${CHRONION_MISSING_LIST:-}"
GEN_GAPS=0
VERIFY_ONLY=0
FORCE=0
LIST=0
GEN_ROUNDS="${CHRONION_GEN_ROUNDS:-25}"

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) SRC="$2"; shift 2 ;;
    --preset) PRESET="$2"; shift 2 ;;
    --only) ONLY="$2"; shift 2 ;;
    --missing-list) MISSING_LIST="$2"; shift 2 ;;
    --gen-gaps) GEN_GAPS=1; shift ;;
    --verify) VERIFY_ONLY=1; shift ;;
    --force) FORCE=1; shift ;;
    --list) LIST=1; shift ;;
    -h|--help) sed -n '2,32p' "$0"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done

log()  { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }
warn() { printf '    warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -f "$SRC/DEPS" ] || die "no Chromium tree at $SRC (run scripts/fetch_source.sh first)"

RESTORED=0
PRESENT=0
MISSING=0
TABLE=""

# deps_table -> path<TAB>revision<TAB>url for every git entry under src/
#
# DEPS is Python: evaluate it with a stand-in for Var so each entry comes out
# as the exact URL and revision gclient would use. Submodules are not in DEPS,
# which is the point — whatever DEPS lists is what the tarball lacks.
deps_table() {
  if [ -n "$TABLE" ] && [ -f "$TABLE" ]; then
    cat "$TABLE"
    return 0
  fi
  TABLE="$(mktemp)"
  python3 - "$SRC/DEPS" > "$TABLE" <<'PY'
import sys


class Expr:
    def __init__(self, text):
        self.text = text

    def __add__(self, other):
        return Expr(self.text + _text(other))

    def __radd__(self, other):
        return Expr(_text(other) + self.text)

    def __repr__(self):
        return self.text


class Var:
    def __init__(self, name):
        self.name = name

    def __add__(self, other):
        return Expr('${%s}' % self.name) + other

    def __radd__(self, other):
        return other + Expr('${%s}' % self.name)


def _text(value):
    # A Var that is not part of a concatenation is still a reference; keeping
    # it symbolic lets resolve() substitute the pin from `vars`.
    if isinstance(value, Expr):
        return value.text
    if isinstance(value, Var):
        return '${%s}' % value.name
    return str(value)


def load(path):
    namespace = {'Var': Var, 'Str': lambda s: Expr(s), '__builtins__': {}}
    with open(path, encoding='utf-8', errors='ignore') as handle:
        exec(compile(handle.read(), path, 'exec'), namespace)

    variables = namespace.get('vars', {})

    def resolve(value):
        # DEPS spells a variable two ways: Var('name') becomes ${name}, and a
        # plain string may embed {name}. Both expand from `vars`.
        text = _text(value)
        ordered = sorted(variables.items(), key=lambda item: -len(item[0]))
        for _ in range(8):
            changed = False
            for name, raw in ordered:
                for token in ('${%s}' % name, '{%s}' % name):
                    if token in text:
                        text = text.replace(token, _text(raw))
                        changed = True
            if not changed:
                break
        return text

    entries = {}
    groups = [namespace.get('deps', {})]
    for os_name in ('linux', 'unix'):
        groups.append(namespace.get('deps_os', {}).get(os_name, {}))
    for group in groups:
        for key, value in list(group.items()):
            if not key.startswith('src/') or key in entries:
                continue
            # The dict form carries a url plus a gclient condition; the cipd
            # form is a toolchain package, which setup_env.sh installs.
            if isinstance(value, dict):
                if 'url' not in value or value.get('dep_type') == 'cipd':
                    continue
                value = value['url']
            text = resolve(value)
            if '@' not in text:
                continue
            url, _, revision = text.rpartition('@')
            revision = revision.strip()
            if len(revision) != 40:
                continue
            entries[key] = (url.strip(), revision)
    return entries


for path, (url, revision) in sorted(load(sys.argv[1]).items()):
    print('%s\t%s\t%s' % (path[4:], revision, url))
PY
  cat "$TABLE"
}

# write_gclient_args
# `//build/config/gclient_args.gni` is not in any repository: gclient writes it
# from the DEPS variables named in `gclient_gn_args`. Without it the very first
# `import()` of //build/config/clang/clang.gni fails, so generate it from the
# tree's own DEPS before anything tries to load the graph.
write_gclient_args() {
  if [ "$VERIFY_ONLY" = 1 ]; then
    return 0
  fi
  python3 - "$SRC" <<'PY'
import os
import re
import sys


class Expr:
    def __init__(self, text):
        self.text = text

    def __add__(self, other):
        return Expr(self.text + _text(other))

    def __radd__(self, other):
        return Expr(_text(other) + self.text)


class Var:
    def __init__(self, name):
        self.name = name

    def __add__(self, other):
        return Expr('${%s}' % self.name) + other

    def __radd__(self, other):
        return other + Expr('${%s}' % self.name)


def _text(value):
    if isinstance(value, Expr):
        return value.text
    if isinstance(value, Var):
        return '${%s}' % value.name
    return str(value)


tree = sys.argv[1]
namespace = {'Var': Var, 'Str': lambda s: Expr(s), '__builtins__': {}}
with open(os.path.join(tree, 'DEPS'), encoding='utf-8', errors='ignore') as handle:
    exec(compile(handle.read(), 'DEPS', 'exec'), namespace)

target = namespace.get('gclient_gn_args_file')
names = namespace.get('gclient_gn_args')
variables = namespace.get('vars', {})
if not target or not names:
    sys.exit(0)

rel = target[4:] if target.startswith('src/') else target
path = os.path.join(tree, rel)
lines = ['# Generated by Chronion from DEPS (gclient_gn_args).', '']
for name in names:
    if name not in variables:
        continue
    value = variables[name]
    if isinstance(value, bool):
        rendered = 'true' if value else 'false'
    elif isinstance(value, Expr):
        rendered = '"%s"' % value.text
    elif isinstance(value, int):
        rendered = str(value)
    elif isinstance(value, str):
        # A few of these are gclient *conditions* ('checkout_win or
        # checkout_android'), not GN values; GN needs a boolean there and both
        # operands are false for a host build.
        rendered = 'false' if re.search(r'\b(or|and|not)\b', value) \
            else '"%s"' % value
    else:
        continue
    lines.append('%s = %s' % (name, rendered))

text = '\n'.join(lines) + '\n'
current = None
if os.path.exists(path):
    with open(path, encoding='utf-8', errors='ignore') as handle:
        current = handle.read()
if current != text:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8') as handle:
        handle.write(text)
    print('    wrote    %s' % rel)
PY
}

# write_lastchange
# `build/util/LASTCHANGE*` is produced by gclient's lastchange hook from git
# metadata, so a source tarball has neither file, and build/timestamp.gni
# aborts on the missing committime before the graph exists. The values only
# feed build timestamps and version strings, so a fixed stamp for the
# milestone is enough; CHRONION_LASTCHANGE_COMMITTIME overrides it.
write_lastchange() {
  if [ "$VERIFY_ONLY" = 1 ]; then
    return 0
  fi
  local dir="$SRC/build/util" stamp="${CHRONION_LASTCHANGE_COMMITTIME:-1756684800}"
  mkdir -p "$dir"
  if [ ! -s "$dir/LASTCHANGE.committime" ]; then
    printf '%s\n' "$stamp" > "$dir/LASTCHANGE.committime"
    info "wrote    build/util/LASTCHANGE.committime ($stamp)"
  fi
  if [ ! -s "$dir/LASTCHANGE" ]; then
    printf 'refs/heads/main@{#1430000}\n' > "$dir/LASTCHANGE"
    info "wrote    build/util/LASTCHANGE"
  fi
}

cleanup() {
  [ -n "$TABLE" ] && rm -f "$TABLE"
  return 0
}
trap cleanup EXIT

# preset_paths <layer> -> src-relative DEPS paths, one per line
preset_paths() {
  # Perfetto and icu are in every layer: base owns trace_event and i18n.
  local common="third_party/perfetto third_party/icu"
  # Headers that no ninja input declares, so the graph check cannot see them
  # and only a compile finds them: testing/ includes gtest_prod.h, boringssl
  # and ced are public deps of //base, lss is included by base/rand_util_posix,
  # and v8/src/numbers/conversions.cc includes dragonbox.h directly.
  local headers="third_party/boringssl/src third_party/googletest/src \
third_party/ced/src third_party/lss third_party/dragonbox/src"
  case "$1" in
    base)
      printf '%s\n' $common $headers
      ;;
    skia)
      # //skia reaches vulkan-headers, dawn and libjpeg_turbo through its own
      # build file and //third_party/BUILD.gn.
      printf '%s\n' $common $headers third_party/skia \
        third_party/vulkan-headers/src third_party/dawn \
        third_party/libjpeg_turbo
      ;;
    v8)
      # fp16 is included by v8's ieee754.h, and catapult carries the typ
      # runner that //testing/BUILD.gn imports.
      printf '%s\n' $common $headers v8 third_party/fp16/src \
        third_party/catapult
      ;;
    blink|all)
      printf '%s\n' $common $headers v8 third_party/skia \
        third_party/harfbuzz-ng/src third_party/expat/src \
        third_party/freetype/src third_party/libjpeg_turbo \
        third_party/fp16/src
      ;;
    *) die "unknown preset: $1 (base | skia | v8 | blink | all)" ;;
  esac
}

# archive_url <repo-url> <revision> -> "url<TAB>strip-components"
archive_url() {
  local url="$1" rev="$2" slug
  # Match the host, not the whole string: Chromium mirrors many github
  # projects under chromium.googlesource.com/external/github.com/..., and
  # those are served by gitiles, not by codeload.
  case "$url" in
    https://github.com/*)
      slug="${url#https://github.com/}"
      slug="${slug%.git}"
      printf 'https://codeload.github.com/%s/tar.gz/%s\t1\n' "$slug" "$rev"
      ;;
    *googlesource.com/*)
      printf '%s/+archive/%s.tar.gz\t0\n' "${url%.git}" "$rev"
      ;;
    *)
      printf '%s\t0\n' "$url"
      ;;
  esac
}

# lookup_entry <deps-path> -> "revision<TAB>url"
lookup_entry() {
  deps_table | awk -F'\t' -v want="$1" '$1 == want { print $2 "\t" $3; exit }'
}

has_files() {
  [ -d "$SRC/$1" ] && [ -n "$(ls -A "$SRC/$1" 2>/dev/null)" ]
}

# restore_entry <deps-path>
restore_entry() {
  local path="$1" entry rev url line strip tmp
  if has_files "$path"; then
    info "present  $path"
    PRESENT=$((PRESENT + 1))
    return 0
  fi
  entry="$(lookup_entry "$path" || true)"
  if [ -z "$entry" ]; then
    warn "$path is not a DEPS entry; skipping"
    return 1
  fi
  rev="$(printf '%s' "$entry" | cut -f1)"
  url="$(printf '%s' "$entry" | cut -f2)"

  if [ "$VERIFY_ONLY" = 1 ]; then
    warn "missing  $path ($rev)"
    MISSING=$((MISSING + 1))
    return 0
  fi

  line="$(archive_url "$url" "$rev")"
  url="$(printf '%s' "$line" | cut -f1)"
  strip="$(printf '%s' "$line" | cut -f2)"

  tmp="$(mktemp -d)"
  if ! curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 30 \
        --speed-time 120 --speed-limit 1024 \
        -o "$tmp/archive.tar.gz" "$url"; then
    rm -rf "$tmp"
    warn "$path: download failed ($url)"
    MISSING=$((MISSING + 1))
    return 1
  fi
  if ! gzip -t "$tmp/archive.tar.gz" 2>/dev/null; then
    rm -rf "$tmp"
    warn "$path: response is not a gzip tarball ($url)"
    MISSING=$((MISSING + 1))
    return 1
  fi
  mkdir -p "$SRC/$path"
  if ! tar -xzf "$tmp/archive.tar.gz" -C "$SRC/$path" \
        --strip-components="$strip" --no-same-owner; then
    rm -rf "$tmp"
    die "$path: extraction failed"
  fi
  rm -rf "$tmp"
  has_files "$path" || die "$path: still empty after extraction"
  info "restored $path ($rev)"
  RESTORED=$((RESTORED + 1))
}

# owners_of <missing-file> -> DEPS paths that own the missing files listed in
# the file. The longest prefix wins, so third_party/libdrm/src/x.h maps to
# third_party/libdrm/src and not to third_party.
owners_of() {
  local list="$1" table
  table="$(mktemp)"
  deps_table | cut -f1 > "$table"
  python3 - "$list" "$table" <<'PY'
import sys

missing_path, table_path = sys.argv[1], sys.argv[2]
table = [line.strip() for line in open(table_path) if line.strip()]
owners = set()
with open(missing_path, encoding='utf-8', errors='ignore') as handle:
    for raw in handle:
        path = raw.strip().lstrip('./')
        if not path:
            continue
        best = None
        for entry in table:
            if path == entry or path.startswith(entry + '/'):
                if best is None or len(entry) > len(best):
                    best = entry
        if best:
            owners.add(best)
for owner in sorted(owners):
    print(owner)
PY
  rm -f "$table"
}

# deps_paths -> what this run covers
deps_paths() {
  if [ -n "$ONLY" ]; then
    printf '%s\n' "$ONLY" | tr ',' '\n' | sed '/^$/d'
    return 0
  fi
  if [ -n "$MISSING_LIST" ] && [ -f "$MISSING_LIST" ]; then
    owners_of "$MISSING_LIST"
    return 0
  fi
  preset_paths "${PRESET:-base}"
}

# restore_all <path>... : restore each, tolerating the ones DEPS does not own
restore_all() {
  local path
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    restore_entry "$path" || true
  done
}

# gen_gaps: `gn gen` names the build files it cannot load. Restore the DEPS
# checkout that owns each and try again; a layer's closure needs a round or two.
gen_gaps() {
  local out="$SRC/out/core" round=1 log_file paths_file gn="$SRC/buildtools/linux64/gn"
  [ -x "$gn" ] || gn="$SRC/.chronion-tools/gn/gn"
  [ -x "$gn" ] || die "gn not found (run scripts/setup_env.sh)"

  mkdir -p "$out"
  write_gclient_args
  write_lastchange
  # gn fails on an argument nothing in the layer's graph declares, so the args
  # come from the layer, not from a fixed file.
  bash "$REPO_ROOT/scripts/write_args.sh" "${PRESET:-base}" "$out/args.gn" >/dev/null

  while [ "$round" -le "$GEN_ROUNDS" ]; do
    log "gn gen, round $round"
    log_file="$(mktemp)"
    if ( cd "$SRC" && "$gn" gen "$out" ) > "$log_file" 2>&1; then
      info "gn gen is clean"
      rm -f "$log_file"
      return 0
    fi
    grep -E 'ERROR|Unable|Cannot|not found' "$log_file" | head -6 | sed 's/^/    /' || true
    paths_file="$(mktemp)"
    # gn names the file it could not load twice: as a //label path and as an
    # absolute path under the tree, and only the absolute form identifies a
    # file inside a dependency (//third_party/boringssl is a wrapper whose
    # sources live in third_party/boringssl/src).
    grep -oE "(//[A-Za-z0-9_./+-]+|$SRC/[A-Za-z0-9_./+-]+)" "$log_file" \
      | sed -e 's|^//||' -e "s|^$SRC/||" | sort -u > "$paths_file" || true
    info "$(wc -l < "$paths_file") path(s) named by gn"

    local before="$RESTORED" selected
    selected="$(MISSING_LIST="$paths_file" ONLY="" deps_paths)"
    restore_all <<< "$selected"
    rm -f "$log_file" "$paths_file"

    if [ "$RESTORED" = "$before" ]; then
      warn "gn gen still fails and no DEPS checkout explains it"
      ( cd "$SRC" && "$gn" gen "$out" ) || true
      return 1
    fi
    round=$((round + 1))
  done
  warn "gave up after $GEN_ROUNDS rounds"
  return 1
}

if [ "$LIST" = 1 ]; then
  printf 'presets:\n'
  for layer in base skia v8 blink; do
    printf '  %-6s %s\n' "$layer" "$(preset_paths "$layer" | tr '\n' ' ')"
  done
  printf 'DEPS entries: %s\n' "$(deps_table | wc -l)"
  exit 0
fi

if [ "$GEN_GAPS" = 1 ]; then
  gen_gaps
  exit $?
fi

write_gclient_args
write_lastchange

log "restoring DEPS checkouts"
SELECTION="$(deps_paths)"
info "$(printf '%s\n' "$SELECTION" | sed '/^$/d' | wc -l) path(s) selected"
restore_all <<< "$SELECTION"

log "summary"
info "restored $RESTORED, already present $PRESENT, still missing $MISSING"
if [ "$VERIFY_ONLY" = 1 ] && [ "$MISSING" -gt 0 ]; then
  exit 1
fi
