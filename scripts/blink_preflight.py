#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-3-Clause
"""Report everything that would stop the blink layer from compiling.

The full blink build takes hours and ninja stops at the first bad input, so
each CI cycle only ever reveals one problem. This script asks the generated
graph for the complete input closure of the blink targets and checks all of it
at once: absent files, binaries without the executable bit, non-core
directories dragged in, and graph errors. Nothing is compiled or linked.

Usage:
    blink_preflight.py --out out/core [--target TARGET ...] [--jobs N]
                       [--report PATH]
"""

import argparse
import collections
import os
import re
import shutil
import subprocess
import sys
import time

DEFAULT_TARGETS = [
    'third_party/blink/renderer/core:core',
    'third_party/blink/renderer/platform:platform',
]

# Directories that have no business inside a pure Blink core build. A match
# means a stub BUILD.gn grew a dependency on the browser/content layer.
NON_CORE = [
    'third_party/webrtc',
    'components/webrtc',
    'components/autofill',
    'components/optimization_guide',
    'components/commerce',
    'components/safe_browsing',
    'components/omnibox',
    'third_party/test_fonts',
    'chrome/',
    'extensions/',
    'content/',
]

TOOL_GLOBS = [
    'third_party/*/cipd/bin',
    'buildtools',
    '.chronion-tools',
]


class Report:
    def __init__(self, path):
        self.lines = []
        self.path = path

    def add(self, text=''):
        self.lines.append(text)
        print(text)

    def save(self):
        with open(self.path, 'w', encoding='utf-8') as handle:
            handle.write('\n'.join(self.lines) + '\n')


def run(cmd, cwd=None, timeout=1800):
    try:
        done = subprocess.run(cmd, cwd=cwd, timeout=timeout,
                              stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True)
        return done.returncode, done.stdout
    except (OSError, subprocess.TimeoutExpired) as error:
        return 1, 'command failed: %s\n' % error


def top_group(rel):
    """Group a missing path by its first two components."""
    parts_price = rel.split('/')
    skip = {'..', '.', ''}
    kept = [part for part in parts_price if part not in skip]
    if not kept:
        return rel
    return '/'.join(kept[:2]) if len(kept) > 1 else kept[0]


def graph_inputs(out_dir, targets, report):
    code, text = run(['ninja', '-C', out_dir, '-t', 'inputs'] + targets)
    if code != 0:
        report.add('  graph inputs: FAILED (ninja -t inputs exit %d)' % code)
        for line in text.strip().splitlines()[:15]:
            report.add('    %s' % line)
        return []
    inputs = []
    for line in text.splitlines():
        line = line.strip()
        if line and not line.startswith('#'):
            inputs.append(line)
    return inputs


def is_source(rel):
    """True for inputs outside the output dir; everything else is generated."""
    return rel.startswith('../') or rel.startswith('..\\')


def check_inputs(out_dir, inputs, report):
    sources = [rel for rel in inputs if is_source(rel)]
    generated = len(inputs) - len(sources)
    missing = []
    for rel in sources:
        path = os.path.normpath(os.path.join(out_dir, rel))
        if not os.path.exists(path):
            missing.append(os.path.normpath(rel))
    report.add('  inputs: %d (%d source, %d generated/expected absent before a '
               'build)' % (len(inputs), len(sources), generated))
    report.add('  source inputs checked: %d, missing: %d'
               % (len(sources), len(missing)))
    if not missing:
        return []
    buckets = collections.defaultdict(list)
    for rel in missing:
        buckets[top_group(rel)].append(rel)
    report.add('  missing inputs by area:')
    for group, rows in sorted(buckets.items(),
                              key=lambda item: len(item[1]), reverse=True):
        report.add('    %-46s %4d' % (group, len(rows)))
        for rel in sorted(rows)[:15]:
            report.add('      - %s' % rel)
        if len(rows) > 15:
            report.add('      ... %d more' % (len(rows) - 15))
    return missing


def is_binary(path):
    """True for ELF files and scripts: the only things that need +x."""
    try:
        with open(path, 'rb') as handle:
            head = handle.read(4)
    except OSError:
        return False
    return head == b'\x7fELF' or head[:2] == b'#!'


def check_tool_bits(src, report):
    problems = []
    for pattern in TOOL_GLOBS:
        base = os.path.join(src, pattern)
        directories = []
        if '*' in pattern:
            parent, leaf = os.path.split(pattern)
            root = os.path.join(src, parent)
            if os.path.isdir(root):
                for name in os.listdir(root):
                    candidate = os.path.join(root, name, leaf)
                    if os.path.isdir(candidate):
                        directories.append(candidate)
        elif os.path.isdir(base):
            directories = [base]
        for directory in directories:
            for entry in sorted(os.listdir(directory)):
                full = os.path.join(directory, entry)
                if not os.path.isfile(full) or os.access(full, os.X_OK):
                    continue
                if '/cipd/bin/' in full or is_binary(full):
                    problems.append(os.path.relpath(full, src))
    report.add('  executable bits checked, problems: %d' % len(problems))
    for rel in problems[:25]:
        report.add('    - %s (chmod +x needed)' % rel)
    if len(problems) > 25:
        report.add('    ... %d more' % (len(problems) - 25))
    return problems


def tree_path(rel):
    """Strip the out-dir hop so inputs compare as tree-relative paths."""
    parts = [part for part in rel.replace('\\', '/').split('/')
             if part not in ('..', '.', '')]
    return '/'.join(parts)


def check_non_core(inputs, report):
    relative = [tree_path(rel) for rel in inputs]
    counts = []
    for prefix in NON_CORE:
        anchor = prefix.rstrip('/')
        hits = [rel for rel in relative
                if rel == anchor or rel.startswith(anchor + '/')]
        counts.append((prefix, len(hits), hits[:4]))
    report.add('  non-core areas referenced by the blink closure:')
    found = False
    for prefix, count, sample in counts:
        if count:
            found = True
            report.add('    %-38s %5d input(s)' % (prefix, count))
            for rel in sample:
                report.add('      - %s' % rel)
    if not found:
        report.add('    none')
    return [(prefix, count) for prefix, count, _ in counts if count]


def check_dry_run(out_dir, targets, jobs, report):
    code, text = run(['ninja', '-C', out_dir, '-n', '-k', '0',
                      '-j', str(jobs)] + targets, timeout=1200)
    errors = [line.strip() for line in text.splitlines()
              if 'missing and no known rule' in line
              or 'multiple rules generate' in line
              or line.startswith('ninja: error')]
    report.add('  dry run (ninja -n -k 0) exit %d, graph errors: %d'
               % (code, len(errors)))
    for line in errors[:20]:
        report.add('    - %s' % line)
    if len(errors) > 20:
        report.add('    ... %d more' % (len(errors) - 20))
    return errors


def check_webrtc(out_dir, src, report):
    header = os.path.join(src, 'third_party/webrtc/rtc_base/byte_order.h')
    report.add('  webrtc headers:')
    if not os.path.isfile(header):
        report.add('    MISSING third_party/webrtc/rtc_base/byte_order.h')
    else:
        report.add('    present third_party/webrtc/rtc_base/byte_order.h')
        with open(header, encoding='utf-8', errors='ignore') as handle:
            lines = handle.readlines()
        for number, line in enumerate(lines, 1):
            if 70 <= number <= 95 or 'WEBRTC_POSIX' in line:
                report.add('      %3d: %s' % (number, line.rstrip()))
    gn = shutil.which('gn') or os.path.join(src, 'buildtools/linux64/gn')
    if os.access(gn, os.X_OK):
        code, text = run([gn, 'desc', out_dir, '//components/webrtc:webrtc',
                          'defines'], cwd=src, timeout=300)
        report.add('    gn desc //components/webrtc:webrtc defines (exit %d):'
                   % code)
        for line in (text.strip().splitlines() or ['<none>'])[:20]:
            report.add('      %s' % line.strip())
    else:
        report.add('    gn not executable at %s' % gn)


def check_compile(out_dir, targets, jobs, budget, report):
    """Run a real build for a bounded time and report what the compiler asks for.

    The declared-input check above walks ninja's input list, so it cannot see a
    header that a dependency's include path supplies: a closure can report
    "0 missing" and still fail on its first translation unit. Compiling is the
    only check that reflects the include graph, so this pass runs ninja until it
    stops producing output or the budget runs out.
    """
    started = time.time()
    process = subprocess.Popen(['ninja', '-C', out_dir, '-k', '0',
                                '-j', str(jobs)] + targets,
                               stdout=subprocess.PIPE,
                               stderr=subprocess.STDOUT, text=True)
    lines = []
    try:
        for line in process.stdout:
            lines.append(line)
            if time.time() - started > budget:
                process.terminate()
                lines.append('ninja: stopped after %d s budget\n' % budget)
                break
    finally:
        process.wait()
    text = ''.join(lines)
    headers = collections.Counter(
        re.findall(r"fatal error: '([^']+)' file not found", text))
    failed = re.findall(r'FAILED: \[code=\d+\] (\S+)', text)
    report.add('  compile round (ninja -k 0, %d s budget) exit %d'
               % (budget, process.returncode))
    report.add('    failed edges: %d, missing headers: %d'
               % (len(failed), len(headers)))
    hints = {
        'spirv-tools/': 'restore third_party/spirv-tools',
        'dawn/': 'restore third_party/dawn',
        'partition_alloc/': 'restore the pruned partition_alloc headers',
        'xcb/': 'install libxcb development headers',
        'vulkan/': 'restore third_party/vulkan-headers',
        'tensorflow': 'restore the TFLite schema matching tflite_support',
    }
    for header, count in headers.most_common(20):
        hint = next((value for prefix, value in hints.items()
                     if header.startswith(prefix) or prefix in header), '')
        report.add('    %-60s %3d  %s' % (header, count, hint))
    return headers, failed


def action_plan(missing, tools, non_core, errors, report):
    report.add('')
    report.add('action plan (highest impact first):')
    steps = []
    if errors:
        steps.append('restore or stub the checkouts behind the %d graph '
                     'error(s) above' % len(errors))
    if tools:
        steps.append('chmod +x %d restored tool binary/binaries: %s'
                     % (len(tools), ', '.join(tools[:5])))
    if missing:
        groups = collections.Counter(top_group(rel) for rel in missing)
        for group, count in groups.most_common(6):
            steps.append('restore %d file(s) under %s' % (count, group))
    for prefix, count in non_core:
        steps.append('cut %s from the blink closure (%d inputs)'
                     % (prefix, count))
    if not steps:
        steps.append('nothing found: the blink graph looks complete')
    for index, step in enumerate(steps, 1):
        report.add('  %d. %s' % (index, step))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--out', default='out/core', help='gn output dir')
    parser.add_argument('--src', default=None, help='Chromium tree root')
    parser.add_argument('--target', action='append', default=None,
                        help='layer target (repeatable)')
    parser.add_argument('--jobs', type=int, default=4)
    parser.add_argument('--report', default='/tmp/blink_preflight_report.txt')
    parser.add_argument('--compile', type=int, default=0, metavar='SECONDS',
                        help='also run a real build for this long and report '
                             'the headers the compiler cannot find')
    args = parser.parse_args(argv)

    out_dir = os.path.abspath(args.out)
    src = os.path.abspath(args.src or os.environ.get('CHRONION_SRC')
                          or os.path.join(os.path.dirname(out_dir), '..'))
    targets = args.target or DEFAULT_TARGETS
    report = Report(args.report)

    report.add('blink preflight')
    report.add('  source:  %s' % src)
    report.add('  out:     %s' % out_dir)
    report.add('  targets: %s' % ' '.join(targets))

    if not os.path.isfile(os.path.join(out_dir, 'build.ninja')):
        report.add('  build.ninja missing: run gn gen first')
        report.save()
        return 1

    report.add('')
    report.add('graph')
    inputs = graph_inputs(out_dir, targets, report)
    missing = check_inputs(out_dir, inputs, report) if inputs else []
    tools = check_tool_bits(src, report)
    non_core = check_non_core([rel for rel in inputs if is_source(rel)],
                             report) if inputs else []
    errors = check_dry_run(out_dir, targets, args.jobs, report)
    if args.compile:
        report.add('')
        report.add('compile')
        check_compile(out_dir, targets, args.jobs, args.compile, report)
    check_webrtc(out_dir, src, report)
    action_plan(missing, tools, non_core, errors, report)

    report.add('')
    report.add('report written to %s' % args.report)
    report.save()
    return 0


if __name__ == '__main__':
    sys.exit(main())
