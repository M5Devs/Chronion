# Chronion

A layered, potato-friendly build system for a stripped Chromium core — the
renderer-only engine that sits behind WebGTK (Blink + V8 + Skia + Ozone). It
takes the pruned `webgtk_core_draft` archive, restores exactly what GN needs,
applies a small set of surgical fixes, and builds each layer as an independent
artifact.

Chronion is not a browser. It builds `libbase.a`, `libskia.a`, `libv8*.a` and
(eventually) the `webgtk_engine` root target from
**Chromium 143.0.7499.0** without compiling the whole engine in one pass.

## Layer status

Verified against `webgtk_core_draft.tar.gz` on Linux x64 with Clang 24,
gn v2614 and the tree's pinned Rust toolchain.

| Layer | Target | Artifacts | Status |
| --- | --- | --- | --- |
| `base` | `//base` | `libbase.a` | builds green |
| `skia` | `//skia` | `libskia.a` | builds green |
| `v8` | `//v8`, `//v8:v8_snapshot` | `libv8*.a` | metagen + Torque green, compiles cleanly |
| `blink` | `//third_party/blink/renderer/core:core` + `//third_party/blink/renderer/platform:platform` | `libblink_core.a`, `libblink_platform.a` | builds the pure Blink closure; the browser-layer components it used to drag in are not in this tree |

`gn gen out/core` itself is green on a fully repaired tree: 16,780 targets from
2,554 build files in a few seconds. The layer statuses above are about
*compiling*, not generating.

`base` and `skia` were rebuilt end to end on this tree (4 jobs): `ninja` exit 0
after 2,427 and 1,453 steps, 715 s and 580 s, artifacts collected into
`dist/base` and `dist/skia`. In this configuration skcms is compiled into
`libskia.a`, so the `skia` layer yields one archive.

`blink` is marked experimental in CI: the job runs, uploads whatever compiled,
and is allowed to fail while the remaining pruned-dependency blockers are
worked through.

### Where the restore stands

The numbers above come from the per-file restore path. That path could not fill
the build files the prune dropped — `//components/viz/viz.gni`,
`//ui/webui/resources/tools/build_webui.gni`'s `create_js_source_maps.gni`
import and a few dozen more were simply absent — so the prune-dropped build
files now come from the canonical snapshot
(`chromium_143_build_files.tar.gz`, additive: only what is missing, plus the
`.gni` files of a directory that gained a `BUILD.gn`).

That overlay is in place and the restore and patch steps run clean, but
`gn gen` is not green with it yet. The archive and the snapshot do not share a
revision, and the mismatch shows up as a short list of references that no file
in either tree declares:

* `//chrome/common/features.gni` (snapshot) reads `enable_webui_tab_strip`,
  which neither tree declares;
* the archive's `mojom()` asserts `component_deps_blink` without reading it
  (repaired by `apply_patches.sh`), while the snapshot's `mojom()` has no
  `rust_typemaps`, which the archive's callers use.

Each of these is one build file outrunning another, so the fix is not another
exclusion: the archive's build files and the snapshot's have to move to one
revision together. Until that is done, treat the layer status as the target the
restore path is being repaired towards.

### Filling graph gaps automatically

Ninja stops at the first absent input, so a pruned tree hides its blockers one
at a time. The `blink` job therefore asks the graph directly, restricted to the
closure of the targets the layer builds — the file lists every target in the
tree, tests included, so an unrestricted report names files no layer needs:

```bash
bash scripts/build_layer.sh blink --check-inputs   # lists every missing input
```

Every path that reports as missing is mapped back to the checkout that owns it
by reading the tree's own `DEPS` (including revisions written as `Var(...)`),
and that checkout is restored in one pass. Paths that belong to no checkout are
pulled as the smallest directory archive that contains them. Two rounds run per
job, which took the whole-tree report from 3,455 missing inputs to 136.

Those 136 are not in any upstream ref: `components/autofill/**/at_memory/*`,
`components/optimization_guide/proto/features/at_memory.proto`,
`third_party/test_fonts/test_fonts/Ahem.ttf` and the rest return 404 on every
Chromium tag from 140 through 149 and on `main`, because their paths only exist
in the WebGTK tree. They are browser-layer and test assets, not Blink runtime,
so the `blink` layer builds `//third_party/blink/renderer/core:core` and
`:platform` instead of the `webgtk_engine` umbrella that linked the content
layer. `docs/blink-missing-inputs.txt` keeps the report for reference.

## Quick start (local)

Host requirements: Linux x64, `git`, `curl`, ~20 GB free disk, root or
passwordless `sudo` for the apt step.

```sh
git clone https://github.com/M5Devs/Chronion.git
cd Chronion

scripts/fetch_source.sh     # stream-extract the archive into ./src (~1.8 GB)
scripts/setup_env.sh        # apt deps, gn v2614, clang 24, rust, node/tsc/mold
scripts/restore_deps.sh     # pruned deps at the tree's pinned revisions
scripts/apply_patches.sh    # surgical fixes (idempotent)

scripts/build_layer.sh base --gen     # or: skia | v8 | blink
```

Each script is idempotent and takes `--dir <chromium-src>`; the tree location
defaults to `$CHRONION_SRC`, then `./src`. Artifacts land in
`dist/<layer>/lib` with a `manifest.txt` next to them.

Chromium builds with GNU **thin** archives on Linux (`!<thin>`): they store
only member paths, so copying them alone ships a few KB of index. The script
repacks every thin archive into a standalone archive (MRI `ADDLIB`, with a
staged-copy fallback for duplicate basenames), packs `obj/v8` objects into
`libv8_objects.a` because V8's core targets are `source_set`s, prints member
counts, and fails the layer if a `base`/`skia`/`v8` artifact set is under
1 MB.

Build a layer without re-running `gn gen`:

```sh
scripts/build_layer.sh v8 --jobs 4
```

## Running one layer in CI

`.github/workflows/build_layers.yml` is a `workflow_dispatch` workflow with a
`layer` input (`all`, `base`, `skia`, `v8`, `blink`, `blink-preflight`).
`blink-preflight` stops after `gn gen` and reports the graph's missing inputs
instead of compiling, so it answers in minutes.

```sh
gh workflow run build-layers -f layer=v8
gh run watch
```

Each layer is its own job on `ubuntu-latest` (selected by the `layer` input):

1. free disk space (`/usr/share/dotnet`, `/usr/local/lib/android`, `/opt/ghc`,
   CodeQL cache, docker images) and print `df -h`,
2. checkout, fetch, toolchain, restore deps, apply patches,
3. write `out/core/args.gn` and run `gn gen out/core`,
4. `scripts/build_layer.sh <layer>`,
5. upload `dist/<layer>` as `chronion-<layer>-<sha>` with `if: always()`.

The jobs are independent, so one failing never cancels the others; `blink` is
`continue-on-error`.

## Layout

```text
args/core.gn                     GN arguments for out/core
scripts/setup_env.sh             apt deps, gn v2614 (CIPD), clang 24, rust, node/tsc/mold
scripts/fetch_source.sh          stream-extract the archive (no intermediate tarball)
scripts/restore_deps.sh          canonical build files, then pruned deps at pinned revisions
scripts/apply_patches.sh         all surgical fixes, idempotent
scripts/prune_rust_sources.py    drop missing vendored files from rust BUILD.gn sources
scripts/overlay_gn_stubs.py      gen-time repair: snapshot overlay, label autostub, .pydeps
scripts/extract_archive.py       extract tarballs over placeholder directories
scripts/build_layer.sh           build base | skia | v8 | blink, collect artifacts
shims/llvm_libc_shared_math.h    libm shim for V8's 18 llvm-libc math calls
.github/workflows/build_layers.yml
```

The source tree, build dir and artifacts (`src/`, `out/`, `dist/`,
`.chronion-tools/`) are not tracked.

## How it works

The archive is a Chromium checkout pruned for size. `BUILD.gn` and `DEPS` are
the *unpruned* originals, so the build files reference everything even though
subtrees are empty. Chronion repairs that in four stages.

1. **Fetch** — the 430 MiB archive is piped straight into `tar` with two path
   components stripped (`webgtk_core/chromium/`). Extraction goes to
   `<dest>.partial` and is renamed only after `DEPS` and `chrome/VERSION` are
   verified, so an interrupted run never leaves a usable-looking half tree.

2. **Toolchain** — apt packages the build files probe with `pkg-config`, a
   `dri.pc` that Debian's `libdrm-dev` omits, gn **v2614** from CIPD
   (`git_revision:ed7fee04cb30b96ed40ef188acfad5417349e399`, symlinked to
   `buildtools/linux64/gn` because V8 metagen looks there), Chromium's Clang 24
   and Rust toolchains via the tree's own `update.py` scripts, and
   Node/node_modules/TypeScript/mold at the versions `DEPS` pins.

3. **Build files** — `chromium_143_build_files.tar.gz` (5.3 MB) from
   `M5-Dev/chronion-artifacts` fills the build files the prune dropped. It
   carries `.gn`, every `BUILD.gn`/`*.gni`, `DEPS`, `build/`,
   `build_overrides/` and `buildtools/` at the pinned commit. The copy is
   additive — the archive is a hand-assembled draft whose files do not all come
   from one revision (its `//skia` and `build/rust` are newer than its
   `mojom.gni`), so replacing what it kept breaks pairs that currently agree —
   with one rule of its own: a directory that gains a `BUILD.gn` also takes the
   snapshot's `.gni` files, because a `BUILD.gn` reads the ones beside it and
   the prune often kept a stale sibling. The snapshot carries no sources and no
   `third_party/blink/renderer/webgtk/`, so neither the prune's code nor
   Chronion's own layer is touched.

4. **Restore** — gitiles `+archive` tarballs (one revision, no `.git`) for
   boringssl, protobuf-javascript, catapult's `typ`, libdrm, wayland,
   wayland-protocols, highway, wuffs, libwebp, freetype, fontconfig, fp16 and
   lss, plus the 23 MB `llvm-libclang` GCS package, three `histograms.xml`
   metadata files, two `base/test` headers and `v8/test/torque/test-torque.tq`.

   Revisions come from the **archive's** `DEPS`, not from tag `143.0.7499.0`:
   the archive's dependency pins were rolled after the tag, and its `BUILD.gn`
   files assume those versions.

5. **Patch** — the fixes in `scripts/apply_patches.sh` (below), then
   `gn gen out/core` and `ninja`.

## What the patches fix

* **Root graph consistency.** `group("gn_all")` depends on
  `//third_party/blink/renderer/webgtk:webgtk_engine` instead of
  `//content/shell:content_shell`. V8's metagen runs `gn desc` against a
  temporary build dir; making the core the root target keeps that view
  identical to `gn gen out/core`, so the generated instance-type table matches
  what Torque emits. The browser shell is browser-process code and pulls
  pruned browser-only files into the root graph.
* **GN stubs.** GN parses every `BUILD.gn` reachable from the root, including
  files for test-only and browser-only targets that are never built, and every
  `deps` label in them must resolve. The prune removed whole subtrees, so
  `scripts/overlay_gn_stubs.py` repairs the graph in three passes:
  1. copy the WebGTK reference repository's frozen snapshot of empty `BUILD.gn`
     files, only where a file is missing (the snapshot is cloned on demand;
     `CHRONION_GN_STUBS` points at an existing copy and lives in
     `src/.chronion-tools/webgtk`);
  2. scan every `BUILD.gn`/`.gni` for `//path:label`, `dir:label` and `dir`
     references whose `BUILD.gn` is absent, and write a stub declaring exactly
     those labels as empty groups — extending a stub rather than overwriting it
     when a later revision references one more label;
  3. create the empty `.pydeps` files that `action_with_pydeps` reads at gen
     time, deriving `<script>deps` from each `script = "...py"` value.

  A stubbed target contributes nothing to a link, so a layer that truly needs
  one fails at compile time instead of silently producing a hollow binary.
* **gn version.** Debian's gn is too old; newer gn (2676+) adds stricter
  generated-header checks this tree does not satisfy. v2614 is the tree's pin.
* **llvm-libc shim.** The pruned tree has no llvm-libc sources, but
  `v8/src/base/ieee754.cc` includes `third_party/llvm-libc/src/shared/math.h`
  and calls 18 double-precision entry points. `shims/llvm_libc_shared_math.h`
  forwards them to libm.
* **GN import typos** — `import("///build/...")` in `third_party/libFuzzer`
  and `ui/base/clipboard`.
* **mojom template** — the archive carries its own `mojom.gni`, newer than the
  snapshot in places (it reads `rust_typemaps`) and older in others: it has no
  `component_deps_blink` or `overridden_deps_blink`, and the prune left an
  `assert(defined(invoker.component_deps_blink))` with no code that reads the
  argument, so a blink mojom target failed whether or not it passed one. The
  patch drops the assert and the build files the prune dropped give both
  arguments up; they only add public deps for blink bindings.
* **Rust cxx bindings** — `:${target_name}_gen` moved to `public_deps` so the
  generated header is in dependents' inputs.
* **Pruned tooling stubs** — `//third_party/closure_compiler` no-op templates,
  `components/policy/resources/templates/`, and the
  `policy_templates.pydeps` that `action_with_pydeps` reads at gen time.
  Anything the canonical build-file snapshot already provides —
  `tools/code_coverage/js_source_maps/*.gni`, `components/viz/viz.gni`,
  `chrome/common/BUILD.gn` and the rest — is no longer restored or stubbed.
* **Missing vendored Rust sources** — `prune_rust_sources.py` removes entries
  from `third_party/rust/**/BUILD.gn` `sources` lists whose files the prune
  deleted.
* **Missing includes** — `<stddef.h>` in
  `partition_alloc/internal_allocator_forward.h`, `<string.h>` in
  `base/debug/proc_maps_linux.cc`.
* **libstdc++ 14 C++23 gaps** — `std::from_range`, `assign_range`,
  `append_range` and `resize_and_overwrite` are unavailable there; the
  replacements in `span.h`, `to_vector.h`, `sampling_heap_profiler.cc`,
  `utf_string_conversions.cc`, `strcat_internal.h` and `vlog.cc` are
  behaviourally identical.
* **Torque lint** — unused macros are no longer fatal.
  `test-torque.tq` stays in `v8/BUILD.gn` `torque_files` so the checked-in
  generated headers keep matching.

`args/core.gn` is release, static, no symbols, host sysroot, no custom libc++,
no V8 sandbox, no PDF/printing/Dawn. Note that `enable_js_protobuf` is not a
declared argument in this M143 tree — setting it would fail `gn gen`.

## Updating Chromium

Track **Extended Stable**, not Stable. Extended Stable ships every 8 weeks and
is every fourth milestone, so a core build only has to absorb a new tree four
times a year instead of twenty-six times. When a new archive lands:

1. bump the archive URL/version in `scripts/fetch_source.sh` and the version in
   the README,
2. re-read the archive's `DEPS` and update the revisions in
   `scripts/restore_deps.sh` (they move independently of the tag),
3. run `scripts/apply_patches.sh --dry-run` — a patch that reports
   `FAILED ... context not found` means upstream changed the code it targets,
4. rebuild `base`, then `skia`, then `v8`, and only then `blink`.

`apply_patches.sh` exits non-zero when a patch's context disappears; that is
the signal to review the patch rather than to bypass it.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `gn gen` fails on `import("///build/...")` | `apply_patches.sh` was not run, or was run before extraction |
| `gn gen` fails on a missing `sources` file | `restore_deps.sh` was skipped; run `restore_deps.sh --verify` to list what is missing |
| `metagen: gn not found under <root>/buildtools` | `setup_env.sh` has not linked `buildtools/linux64/gn`; re-run it |
| `clang++: error: invalid linker name in argument '--ld-path=.../mold'` | `buildtools/third_party/mold/cipd/mold` is still the archive's placeholder *directory*; re-run `setup_env.sh` so the real mold lands there |
| `tar: node-linux-x64/bin/node: Cannot open: File exists` | the archive ships placeholder directories where binaries belong; use `scripts/extract_archive.py`, which clears them first |
| Torque fails on an unused macro | the `implementation-visitor.cc` patch is missing |
| `gn gen` fails with `Build argument has no effect` | an argument not declared by this tree was added to `args.gn` |
| Build dies with `No space left on device` | the CI job's disk-cleanup step did not run; `src` + toolchain + `out/core` needs ~20 GB |
| v8 job times out | raise `timeout-minutes` for that matrix entry; metagen is the slow part |
| `FAILED: gen/v8/metagen/...` with `Segmentation fault` | a host `LD_LIBRARY_PATH` shadows the libraries the prebuilt `libclang.so` needs; `build_layer.sh` unsets it, set `CHRONION_KEEP_LD_LIBRARY_PATH=1` to opt out |

## License

BSD-3-Clause for Chronion's scripts, GN configuration and patches; see
`LICENSE`. The Chromium tree they operate on keeps its own (BSD-style)
licenses, and patched Chromium files retain their original headers.
