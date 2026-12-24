# Project memory — Chronion (M5Devs/Chronion)

## What this is
Layered Chromium **core** build (base / skia / v8 / blink) from the pruned
`webgtk_core_draft.tar.gz` archive, built only in GitHub Actions and published
as release artifacts. Source of truth: `scripts/*.sh`, `scripts/*.py`,
`.github/workflows/build_layers.yml`, `args/core.gn`.

## Durable facts
- The archive is a **fork** of 143.0.7499.0: `chrome/VERSION` matches the tag,
  but its `DEPS` pins fork revisions (quiche 68734d7, webrtc d677f6c,
  dawn 3954eba, eigen 70bf798, libphonenumber c9b437b). Never restore at the
  public tag's revisions — the API differs (e.g. `quic::PathValidationFailure`,
  `structured_headers::ItemView`).
- `restore_deps.sh` builds a dest→archive-URL map from the tree's DEPS. DEPS
  entries can be plain expressions or dicts (`'url': ...`); split on `\n  'src/`.
- Patches must be anchored on text that exists: `config("compiler")` has
  rustenv/rustflags/ldflags between `cflags_objcc` and `defines`.
- `ninja -t inputs` lists generated and object files too; only paths starting
  with `../` are sources. `ninja -n -k 0` proves graph completeness in minutes.
- `scripts/blink_preflight.py` + workflow job `layer=blink-preflight` (~28 min)
  reports missing sources, exec bits, non-core areas, webrtc defines, graph
  errors. `build_layer.sh` smoke-compiles `net_address_utils.o` first.
- TSan/sanitizer-style env quirks of the old container project do not apply.

## Status (2026-12-23)
- base/skia green; v8 metagen/torque green; blink compiles for ~2 h and then
  hits non-core compile errors (ANGLE, webrtc_overrides, tflite schema, crypto,
  webui tsc). Preflight graph itself: 29,196 source inputs, 0 missing.

## chronion-v8 rounds 8-10 (2026-12-24)
- `workflow_dispatch` defaults to `gen_only: true`; only `push` runs build.
- torque unused-macro lint is fatal on the pruned tree -> dropped in
  `apply_patches.sh` (`ReportAllUnusedMacros`).
- `clang_base_path` = resource dir up **three** levels (`<base>/lib/clang/<v>`).
- Windows: patch `setup_toolchain.py` `SDK_VERSION` to an installed SDK, and
  stub `//tools/win/DebugVisualizers` (`config("absl")` + empty natvis).
