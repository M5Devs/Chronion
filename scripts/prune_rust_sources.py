#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Drop missing vendored files from third_party/rust/**/BUILD.gn source lists.

The pruned archive keeps every rust BUILD.gn exactly as gnrt generated it but
removes parts of third_party/rust/chromium_crates_io/vendor. GN validates that
every entry of a `sources` list exists, so any pruned file aborts `gn gen` even
when the crate is never compiled.

This rewrites the affected `sources` lists in place, dropping only entries that
do not exist. Real files are never touched. Running it twice is a no-op.

Usage:
    prune_rust_sources.py [--root <chromium-src>] [--check] [--dry-run] [-v]

    --check     do not write; exit 1 if anything would change (CI friendly)
    --dry-run   print what would change; always exit 0
"""

import argparse
import os
import re
import sys

QUOTED = re.compile(r'"([^"\\]+)"')
LIST_START = re.compile(r'\bsources\s*(\+?=)\s*\[')


def find_list_blocks(text):
    """Yield (start, end) spans of every `sources = [` ... `]` block body."""
    for match in LIST_START.finditer(text):
        depth = 1
        i = match.end()
        while i < len(text) and depth:
            char = text[i]
            if char == '[':
                depth += 1
            elif char == ']':
                depth -= 1
            elif char == '"':
                # Skip strings so brackets inside them are not counted.
                i += 1
                while i < len(text) and text[i] != '"':
                    i += 2 if text[i] == '\\' else 1
            i += 1
        if depth:
            raise ValueError("unterminated sources list")
        yield match.end(), i - 1


def resolve(entry, build_gn, root):
    """Map a GN source entry to a path on disk.

    `//foo` is relative to the source root, everything else to the BUILD.gn.
    """
    if entry.startswith('//'):
        return os.path.join(root, entry[2:])
    return os.path.normpath(os.path.join(os.path.dirname(build_gn), entry))


def prune_block(body, build_gn, root):
    """Return (new_body, dropped, kept) for one list body."""
    kept_lines = []
    dropped = []
    for line in body.splitlines(keepends=True):
        entries = QUOTED.findall(line)
        if not entries:
            kept_lines.append(line)
            continue
        missing = [e for e in entries
                   if not os.path.exists(resolve(e, build_gn, root))]
        if not missing:
            kept_lines.append(line)
            continue
        if len(missing) == len(entries):
            dropped.extend(missing)
            continue
        new_line = line
        for entry in missing:
            new_line = new_line.replace('"%s",' % entry, '', 1)
            new_line = new_line.replace('"%s"' % entry, '', 1)
            dropped.append(entry)
        kept_lines.append(new_line)
    return ''.join(kept_lines), dropped


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--root', default=os.environ.get('CHRONION_SRC', '.'),
                        help='Chromium source root (default: $CHRONION_SRC or .)')
    parser.add_argument('--check', action='store_true',
                        help='exit 1 if changes are needed, write nothing')
    parser.add_argument('--dry-run', action='store_true',
                        help='report changes without writing')
    parser.add_argument('-v', '--verbose', action='store_true')
    args = parser.parse_args(argv)

    rust_root = os.path.join(args.root, 'third_party', 'rust')
    if not os.path.isdir(rust_root):
        print('error: %s is not a Chromium source root (no third_party/rust)' % args.root,
              file=sys.stderr)
        return 2

    build_files = []
    for dirpath, _, filenames in os.walk(rust_root):
        if 'BUILD.gn' in filenames:
            build_files.append(os.path.join(dirpath, 'BUILD.gn'))
    build_files.sort()

    changed_files = 0
    dropped_total = 0
    for build_gn in build_files:
        with open(build_gn, encoding='utf-8', errors='surrogateescape') as handle:
            text = handle.read()
        pieces = []
        cursor = 0
        dropped_here = []
        for start, end in find_list_blocks(text):
            body = text[start:end]
            new_body, dropped = prune_block(body, build_gn, args.root)
            dropped_here.extend(dropped)
            pieces.append(text[cursor:start])
            pieces.append(new_body)
            cursor = end
        if not dropped_here:
            continue
        pieces.append(text[cursor:])
        new_text = ''.join(pieces)
        rel = os.path.relpath(build_gn, args.root)
        print('%s: dropping %d missing source(s)' % (rel, len(dropped_here)))
        if args.verbose:
            for entry in dropped_here:
                print('    - %s' % entry)
        dropped_total += len(dropped_here)
        if args.check or args.dry_run:
            changed_files += 1
            continue
        with open(build_gn, 'w', encoding='utf-8', errors='surrogateescape') as handle:
            handle.write(new_text)
        changed_files += 1

    if not changed_files:
        print('rust sources: nothing to prune')
        return 0
    print('rust sources: %d file(s), %d entry/entries' % (changed_files, dropped_total))
    if args.check:
        print('rust sources: run without --check to apply')
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
