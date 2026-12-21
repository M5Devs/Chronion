#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-2.1-or-later
"""Extract a tarball over a tree that may contain placeholder directories.

The pruned archive replaces some binaries (node, mold, libclang, ...) with a
directory that holds only a BUILD.gn. `tar` refuses to write a file where a
directory already exists, so those placeholders are dropped first. Every other
existing path is overwritten normally.

Usage:
    extract_archive.py <tarball> <destination>
"""

import os
import shutil
import sys
import tarfile


def is_placeholder(path):
    """True for a directory that holds nothing but a BUILD.gn."""
    if not os.path.isdir(path) or os.path.islink(path):
        return False
    return not [name for name in os.listdir(path) if name != 'BUILD.gn']


def extract(tarball, dest):
    removed = 0
    with tarfile.open(tarball) as archive:
        for member in archive.getmembers():
            target = os.path.join(dest, member.name)
            if is_placeholder(target) and not member.isdir():
                shutil.rmtree(target)
                removed += 1
            try:
                archive.extract(member, dest, set_attrs=False,
                                filter='fully_trusted')
            except TypeError:  # Python < 3.12 has no filter argument.
                archive.extract(member, dest, set_attrs=False)
            # set_attrs=False keeps us from chmod'ing shared directories, so
            # executable bits have to be restored explicitly.
            if member.isfile():
                os.chmod(target, (member.mode & 0o777) | 0o600)
    if removed:
        print('    removed %d placeholder dir(s)' % removed)


def main(argv):
    if len(argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    tarball, dest = argv[1], argv[2]
    if not os.path.isfile(tarball):
        print('error: no such tarball: %s' % tarball, file=sys.stderr)
        return 2
    os.makedirs(dest, exist_ok=True)
    extract(tarball, dest)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
