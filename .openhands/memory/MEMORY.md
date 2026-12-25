# Project memory — Chronion (M5Devs/Chronion)

## What this is
Layered Chromium **core** build (base / skia / v8 / blink) from one coherent
tarball, built only in GitHub Actions and published as release artifacts.
Source of truth: `scripts/*.sh`, `scripts/*.py`,
`.github/workflows/build_layers.yml`, `args/core.gn`.

## Input (since 2026-12-25)
- `chromium_143_diet.tar.gz` on the HF dataset `M5-Dev/chronion-artifacts`,
  sha256 `a87adf2f…dfe2c`, top level `chromium_src/` (strip 1), 684 MiB →
  3.2 GiB. Every `BUILD.gn`, `*.gni` and `DEPS` is upstream chromium/src at
  `e51718ab88d7541ff94dd6460b0b1d4dba1d21e2` (143.0.7499.0), so nothing needs
  repairing: the `chromium_143_build_files.tar.gz` overlay, GN stub overlays,
  `.pydeps` placeholders, Rust pruning and the `mojom.gni` repair are gone.
- There is **no** `//third_party/blink/renderer/webgtk:webgtk_engine` target in
  pure Chromium; the root `BUILD.gn` is replaced per layer with real targets
  (`LAYER_ROOTS` in `apply_patches.sh`), which is also what `build_layer.sh`
  passes to ninja.

## Durable facts
- `restore_deps.sh` evaluates the tree's DEPS as Python (Var stand-in) and
  restores only the git repos/gitiles archives DEPS lists, at those pins.
  `--gen-gaps` closes the loop from what `gn gen` complains about.
- Headers a source includes directly have **no ninja edge**, so `--check-inputs`
  cannot see them and only a compile finds them: boringssl, ced, googletest
  (gtest_prod.h), lss, dragonbox (`v8/src/numbers/conversions.cc`). All are in
  the shared `headers` list of `preset_paths`.
- gn must be **v2614** (CIPD); newer gn adds generated-header checks this tree
  fails. V8 metagen looks for `buildtools/linux64/gn`, so setup links it there.
- A stale host `LD_LIBRARY_PATH` makes metagen segfault inside dlopen;
  `build_layer.sh` unsets it (`CHRONION_KEEP_LD_LIBRARY_PATH=1` opts out).
- Chromium emits GNU thin archives; `build_layer.sh` fattens them (MRI ADDLIB,
  staged-copy fallback) and fails a layer under 1 MB.
- `docs/blink-failure-analysis.md` is a historical post-mortem of the pruned
  archive; its revision-skew causes do not apply to the coherent tree.

## Status (2026-12-25)
- `base` green at c81ddaa (run 51840015347, 660 s) and again at 5ab8678
  (run 51842429710, 668 s): `libbase.a` 9.2 MB / 426 members +
  `libbase_static.a` 1 member, 9,607,984 bytes of fat archives, 2,373,583 B
  artifact zip. Two clean runs, so the tree is reproducible within ~1%.
  On this tree `base` restores 7 preset checkouts (perfetto, icu, boringssl,
  googletest, ced, lss, dragonbox), then `--gen-gaps` adds angle + catapult and
  the graph check adds compiler-rt, jsoncpp, protobuf-javascript.
- `skia` green on 2d854bf, run 51794037104 (1,013 s, 13,188,034 bytes).
- `v8` failed on 9f8751b (run 51804608433) only at `dragonbox.h`; the v8 preset
  now restores it — not yet re-run.
- `blink` has not been run on this tree (job is `continue-on-error`).
