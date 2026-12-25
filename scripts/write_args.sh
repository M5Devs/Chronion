#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-3-Clause
#
# Write the GN arguments for one layer.
#
#   scripts/write_args.sh <base|skia|v8|blink> [<dest>/args.gn]
#
# args/core.gn holds the arguments every layer's graph declares, and
# args/layer-<layer>.gn adds the ones only that layer loads: gn fails with
# "Build argument has no effect" when an assignment is never read, so a layer
# must not carry another layer's knobs.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAYER="${1:-base}"
DEST="${2:-}"
[ -n "$DEST" ] || DEST="$REPO_ROOT/src/out/core/args.gn"

case "$LAYER" in
  base|skia|v8|blink|all) ;;
  *) echo "unknown layer: $LAYER" >&2; exit 2 ;;
esac
[ "$LAYER" = all ] && LAYER=base

mkdir -p "$(dirname "$DEST")"
{
  cat "$REPO_ROOT/args/core.gn"
  if [ -f "$REPO_ROOT/args/layer-$LAYER.gn" ]; then
    printf '\n'
    cat "$REPO_ROOT/args/layer-$LAYER.gn"
  fi
} > "$DEST"
printf '    args: %s (%s)\n' "$DEST" "$LAYER"
