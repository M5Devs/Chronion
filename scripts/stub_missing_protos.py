#!/usr/bin/env python3
"""Create empty .proto files for paths the build graph wants but no ref has.

A protoc action compiles a whole directory of messages at once, so one absent
fork-only .proto blocks every target that links the bundle. An empty proto is
valid input for protoc, and nothing in this tree includes the messages it
would have declared.
"""

import os
import sys


def main(argv):
    if len(argv) < 2:
        sys.exit('usage: stub_missing_protos.py <missing-list> [src-root]')

    listing = argv[1]
    root = os.path.abspath(argv[2]) if len(argv) > 2 else os.getcwd()

    created = 0
    for line in open(listing, encoding='utf-8', errors='ignore'):
        rel = line.strip().replace('../../', '', 1)
        if not rel.endswith('.proto'):
            continue
        path = os.path.join(root, rel)
        if os.path.exists(path):
            continue
        os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path, 'w').close()
        print('    stubbed %s' % rel)
        created += 1

    print('    proto stubs: %d created' % created)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
