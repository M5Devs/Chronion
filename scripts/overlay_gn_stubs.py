#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-3-Clause
"""Make every GN label reachable in a pruned Chromium tree resolvable.

GN parses every `BUILD.gn` reachable from the root target, and every `deps`
label in those files must resolve -- even for test-only or browser-only targets
that are never built. The pruned archive removes whole subtrees, so `gn gen`
aborts on the first missing file.

Two passes:

1. Snapshot overlay: copy the WebGTK reference repository's frozen `gn_stubs`
   snapshot into the tree, but only where a file is missing. Its stubs already
   define the labels its own archive needed.
2. Label autostub: scan every `BUILD.gn`/`.gni` in the tree for
   `"//path:label"` references and, for any whose `BUILD.gn` is absent, write a
   stub declaring exactly those labels as empty groups.

A third pass creates empty `.pydeps` files that `action_with_pydeps` reads at
gen time.

The result is a tree where `gn gen` succeeds while each layer's real targets
still compile. A stubbed target contributes nothing to a link, so a layer that
truly needs one fails loudly at compile time rather than silently.

Usage:
    overlay_gn_stubs.py <stub-dir> <chromium-src> [--dry-run] [--no-autostub] [-v]
"""

import argparse
import os
import re
import shutil
import sys

# Bookkeeping files in the snapshot that are not part of the tree.
NOT_TREE_FILES = ('MANIFEST', 'DATA_FILES')

# "//path/to/dir" or "//path/to/dir:target". Target names never contain '/'.
LABEL = re.compile(r'"//([A-Za-z0-9_./+-]+?)(?::([A-Za-z0-9_.+-]+))?"')

# Relative labels: "dir/subdir:target" and "dir/subdir", resolved against the
# directory of the file that names them.
REL_LABEL = re.compile(r'"([A-Za-z0-9_./+-]+):([A-Za-z0-9_.+-]+)"')
REL_DIR = re.compile(r'"([A-Za-z0-9_.+-]+/[A-Za-z0-9_./+-]+)"')

# action_with_pydeps reads `<script>deps` at gen time
# (build/config/python.gni: _pydeps_file = invoker.script + "deps"), so the
# path is derived from the script, not written literally.
SCRIPT = re.compile(r'\bscript\s*=\s*"([^"$*]+\.py)"')
PYDEPS = re.compile(r'"((?:\/\/)?[^"$*]*\.pydeps)"')

# A GN label never names a file or a hostname, so any path with a dot in one of
# its components is a source path, an import or a URL (cargo_pkg_repository
# holds "https://github.com/owner/repo", whose last component has no dot).
# Base64 blobs read as paths too (the alphabet includes "/"), so a component
# longer than any real directory name is not a label either.
MAX_COMPONENT = 64


def is_file_path(target):
    return any('.' in part or len(part) > MAX_COMPONENT
               for part in target.split('/'))

STUB_HEADER = (
    '# Chronion stub for a pruned subtree.\n'
    '# The real BUILD.gn was removed with the dependency, but surviving build\n'
    '# files still reference these labels. Empty groups keep `gn gen` working;\n'
    '# a layer that really needs one of them fails at compile time.\n\n'
)

# A file carrying either marker is a stub, so it is safe to extend.
STUB_MARKERS = ('Chronion stub', 'Stub created by scripts/patch_gn_stubs.sh')


def overlay_snapshot(stubs, root, dry_run, verbose):
    added = 0
    kept = 0
    for dirpath, _, filenames in os.walk(stubs):
        for name in filenames:
            if name in NOT_TREE_FILES:
                continue
            src = os.path.join(dirpath, name)
            rel = os.path.relpath(src, stubs)
            dest = os.path.join(root, rel)
            if os.path.exists(dest):
                kept += 1
                continue
            if verbose:
                print('    add      %s' % rel)
            if not dry_run:
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                shutil.copyfile(src, dest)
            added += 1
    verb = 'would add' if dry_run else 'added'
    print('    snapshot: %s %d file(s), %d already present' % (verb, added, kept))
    return added


def collect_labels(root, verbose):
    """Return {BUILD.gn path: set(labels)} for stubs to create or extend."""
    wanted = {}
    for dirpath, _, filenames in os.walk(root):
        parts = dirpath.split(os.sep)
        # Skip build output, the tool cache and VCS metadata.
        if 'out' in parts or '.chronion-tools' in parts or '.git' in parts:
            continue
        for name in filenames:
            if not name.endswith(('.gn', '.gni')):
                continue
            path = os.path.join(dirpath, name)
            try:
                with open(path, encoding='utf-8', errors='ignore') as handle:
                    text = handle.read()
            except OSError:
                continue
            references = []
            for match in LABEL.finditer(text):
                references.append((match.group(1), match.group(2), False))
            for match in REL_LABEL.finditer(text):
                references.append((match.group(1), match.group(2), True))
            for match in REL_DIR.finditer(text):
                references.append((match.group(1), None, True))

            for target, label, relative in references:
                if '$' in target or '*' in target:
                    continue
                if is_file_path(target):
                    continue
                if relative:
                    target = os.path.relpath(
                        os.path.normpath(os.path.join(dirpath, target)), root)
                target = target.lstrip('/')
                if not target or target.startswith('..'):
                    continue
                if not label:
                    label = os.path.basename(target.rstrip('/'))
                    if not label:
                        continue
                target_path = os.path.join(root, target)
                # Never replace an existing file, and never follow a symlink:
                # a pruned host tool such as third_party/cpython3/host/bin/
                # python3 is a dangling symlink. An existing directory is a
                # valid stub target when its BUILD.gn was pruned.
                if os.path.islink(target_path) or (
                        os.path.lexists(target_path)
                        and not os.path.isdir(target_path)):
                    continue
                build_gn = os.path.join(target_path, 'BUILD.gn')
                if os.path.exists(build_gn):
                    # Only stubs are extended; real build files are never edited.
                    if not is_stub(build_gn):
                        continue
                    with open(build_gn, encoding='utf-8', errors='ignore') as handle:
                        existing = handle.read()
                    if '"%s"' % label in existing:
                        continue
                wanted.setdefault(build_gn, set()).add(label)
    if verbose:
        print('    autostub: %d missing BUILD.gn file(s)' % len(wanted))
    return wanted


def is_stub(path):
    try:
        if os.path.getsize(path) == 0:
            return True
        with open(path, encoding='utf-8', errors='ignore') as handle:
            head = handle.read(512)
    except OSError:
        return False
    return any(marker in head for marker in STUB_MARKERS)


def write_stubs(wanted, root, dry_run, verbose):
    written = 0
    extended = 0
    for build_gn, labels in sorted(wanted.items()):
        exists = os.path.exists(build_gn)
        body = []
        if not exists:
            body.append(STUB_HEADER)
        for label in sorted(labels):
            body.append('group("%s") {\n}\n\n' % label)
        if verbose:
            print('    %s %s (%s)'
                  % ('extend' if exists else 'stub',
                     os.path.relpath(build_gn), ', '.join(sorted(labels))))
        if not dry_run:
            try:
                os.makedirs(os.path.dirname(build_gn), exist_ok=True)
                mode = 'a' if exists else 'w'
                with open(build_gn, mode, encoding='utf-8') as handle:
                    handle.write(''.join(body))
            except (OSError, ValueError) as error:
                # A path that is really a file or a broken symlink is not a
                # target directory; leave it alone instead of aborting.
                print('    autostub: skip %s (%s)'
                      % (os.path.relpath(build_gn, root), error))
                continue
        if exists:
            extended += 1
        else:
            written += 1
    verb = 'would write' if dry_run else 'wrote'
    print('    autostub: %s %d BUILD.gn stub(s), extended %d existing stub(s)'
          % (verb, written, extended))
    return written


def stub_pydeps(root, dry_run, verbose):
    """Create empty .pydeps files that `action_with_pydeps` reads at gen time.

    The file is a list of Python paths, so an empty file is a valid empty list.
    A comment would be parsed as a path, hence no marker in the file itself.
    """
    created = 0
    for dirpath, _, filenames in os.walk(root):
        parts = dirpath.split(os.sep)
        if 'out' in parts or '.chronion-tools' in parts or '.git' in parts:
            continue
        for name in filenames:
            if not name.endswith(('.gn', '.gni')):
                continue
            gn_path = os.path.join(dirpath, name)
            try:
                with open(gn_path, encoding='utf-8', errors='ignore') as handle:
                    text = handle.read()
            except OSError:
                continue
            entries = [m.group(1) for m in PYDEPS.finditer(text)]
            entries += [m.group(1) + 'deps' for m in SCRIPT.finditer(text)]
            for entry in entries:
                if entry.startswith('//'):
                    dest = os.path.join(root, entry[2:])
                else:
                    dest = os.path.normpath(os.path.join(dirpath, entry))
                if os.path.exists(dest):
                    continue
                if verbose:
                    print('    pydeps   %s' % os.path.relpath(dest, root))
                if not dry_run:
                    os.makedirs(os.path.dirname(dest), exist_ok=True)
                    open(dest, 'w').close()
                created += 1
    verb = 'would create' if dry_run else 'created'
    print('    pydeps: %s %d empty .pydeps file(s)' % (verb, created))
    return created


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('stubs', help='stub snapshot directory')
    parser.add_argument('root', help='Chromium source root')
    parser.add_argument('--dry-run', action='store_true')
    parser.add_argument('--no-autostub', action='store_true',
                        help='only overlay the snapshot, do not scan for labels')
    parser.add_argument('-v', '--verbose', action='store_true')
    args = parser.parse_args(argv)

    if not os.path.isdir(args.stubs):
        print('error: stub directory not found: %s' % args.stubs, file=sys.stderr)
        return 2
    if not os.path.isfile(os.path.join(args.root, 'DEPS')):
        print('error: %s is not a Chromium source root' % args.root, file=sys.stderr)
        return 2

    overlay_snapshot(args.stubs, args.root, args.dry_run, args.verbose)
    if not args.no_autostub:
        write_stubs(collect_labels(args.root, args.verbose), args.root,
                    args.dry_run, args.verbose)
    stub_pydeps(args.root, args.dry_run, args.verbose)
    return 0


if __name__ == '__main__':
    sys.exit(main())
