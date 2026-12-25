# Chronion

A layered, potato-friendly build system for a stripped Chromium core — the
renderer-only engine that sits behind WebGTK (Blink + V8 + Skia + Ozone). It
takes a source-only Chromium tree, restores the git repositories its `DEPS`
lists, applies a small set of surgical fixes, and builds each layer as an
independent artifact.

Chronion is not a browser. It builds `libbase.a`, `libskia.a`, `libv8*.a` and
the Blink renderer core from **Chromium 143.0.7499.0** without compiling the
whole engine in one pass.

## Input

Everything comes from one tarball, so every build file agrees with every other
one:

| | |
| --- | --- |
| URL | `https://huggingface.co/datasets/M5-Dev/chronion-artifacts/resolve/main/chromium_143_diet.tar.gz` |
| Revision | `e51718ab88d7541ff94dd6460b0b1d4dba1d21e2` (Chromium 143.0.7499.0) |
| SHA-256 | `a87adf2fa1ef59f24a295b605867c032c1cf232644e8737d9bfd2b5ba07dfe2c` |
| Size | 684 MiB compressed, 3.2 GiB unpacked |
| Layout | top level `chromium_src/`, extracted with `--strip-components=1` |

`scripts/fetch_source.sh` verifies that SHA-256 before unpacking anything. The
tree holds every file `chromium/src` tracks — submodules such as
`//third_party/abseil-cpp` and `//third_party/zlib` included — and none of the
repositories `DEPS` lists. Those (`//v8`, `//third_party/skia`,
`//third_party/icu`, `//third_party/perfetto`, …) are restored at the revisions
the tree's own `DEPS` pins, so no revision is ever hardcoded here.

## Layer status

Verified on Linux x64 with Clang 24, gn v2614 and the tree's pinned Rust
toolchain, against the input above.

| Layer | Target | Artifacts | Status |
| --- | --- | --- | --- |
| `base` | `//base` | `libbase.a` | **green** — [run 51842429710](https://github.com/M5Devs/Chronion/actions/runs/51842429710) at `5ab8678`: `ninja` exit 0 in 668 s, `libbase.a` 9.2 MB (426 members, repacked from thin) + `libbase_static.a`, 9,607,984 bytes of fat archives (2,373,583 B uploaded artifact) |
| `skia` | `//skia` | `libskia.a` | **green** — [run 51794037104](https://github.com/M5Devs/Chronion/actions/runs/51794037104): `ninja` exit 0 in 1013 s, `libskia.a` 13 MB (670 members), 13,188,034 bytes total |
| `v8` | `//v8` | `libv8*.a` | **fails** — [run 51804608433](https://github.com/M5Devs/Chronion/actions/runs/51804608433): `v8/src/numbers/conversions.cc` includes `third_party/dragonbox/src/include/dragonbox/dragonbox.h`, a header-only `DEPS` checkout that no ninja edge declares; the v8 preset now restores it (`restore_deps.sh`), pending a re-run |
| `blink` | `//third_party/blink/renderer/core:core` + `//third_party/blink/renderer/platform:platform` | `libblink_core.a`, `libblink_platform.a` | not yet run on this tree |

`base` needs seven DEPS checkouts by name, and they are exactly the ones its
preset lists: perfetto (trace_event), icu (i18n), boringssl and ced (public
deps), googletest (a header `testing/gtest/include/gtest/gtest_prod.h`
includes), `lss` for `base/rand_util_posix.cc`, and dragonbox, which V8
includes directly. Two more arrive from `--gen-gaps`, because `gn gen` names
the files it cannot load: ANGLE (the tree's `.gn` imports
`//third_party/angle/dotfile_settings.gni` before anything else) and catapult
(`//testing/BUILD.gn` imports its tracing files). The graph check adds the last
three: compiler-rt, jsoncpp and protobuf-javascript. The header-only part of
that list — boringssl, ced, googletest, lss and dragonbox — is restored for
every layer, because a header a source includes directly has no ninja edge
pointing at it: `v8` failed on `dragonbox.h` for exactly that reason.
Everything else in `//base` comes from the tarball: abseil-cpp and zlib are
submodules, partition_alloc and build/rust are in the src repository.

`skia` needs one patch to stay a skia layer: `skia/BUILD.gn` imports
`//gpu/vulkan/features.gni` unconditionally, and that import reaches
`//gpu/config`, `//media`, `//net` and `//pdf` — the browser's whole
graphics-to-ffmpeg chain — for a value that is only read inside
`if (skia_support_gpu)`. `skia_support_gpu` is not an argument (the file
derives it from `use_blink`, false here), so the import is moved under the
same condition. With that, the layer is the CPU rasterizer and its codecs.

Earlier numbers, from the previous (pruned, hand-assembled) input, are kept as
a reference: `base` 2,427 ninja steps in 715 s and `skia` 1,453 steps in 580 s
at 4 jobs. The coherent tree lands in the same range (649 s and 660 s on the
two full `base` runs).

`blink` is the widest closure in the tree (it pulls V8, Skia, ICU and
Perfetto), and its CI job is `continue-on-error` so a failure there does not
mask a green `base`.

### Reading a layer's graph

`gn gen` writes only the closure of the targets the root `BUILD.gn`
declares, so `scripts/apply_patches.sh` replaces that file with the layer's own
targets (`//base`, `//skia`, `//v8`, or the Blink core and platform). Upstream's
root declares the browser's builder groups, which drag content, media, dawn,
swiftshader, webrtc and ffmpeg into the graph — a full checkout to generate a
single library. The replacement keeps each build directory small, and it keeps
V8's metagen — which regenerates the same graph in a temporary directory and
compares — looking at one consistent closure.

To see what a layer still lacks before compiling it:

```bash
bash scripts/build_layer.sh blink --check-inputs   # lists every missing input
```

The report is restricted to the closure of the layer's targets, and every
missing path is mapped back to the `DEPS` checkout that owns it, so one pass
restores a whole batch:

```bash
bash scripts/build_layer.sh blink --check-inputs 2>&1 \
  | sed -n 's/^    missing-input: //p' > /tmp/missing.txt
CHRONION_MISSING_LIST=/tmp/missing.txt bash scripts/restore_deps.sh
```

## Quick start (local)

Host requirements: Linux x64, `git`, `curl`, ~20 GB free disk, root or
passwordless `sudo` for the apt step.

```sh
git clone https://github.com/M5Devs/Chronion.git
cd Chronion

scripts/fetch_source.sh                    # 684 MiB, sha256 checked, into ./src
scripts/setup_env.sh                       # apt deps, gn v2614, clang 24, rust, node/tsc/mold
scripts/restore_deps.sh --preset base      # DEPS checkouts, at the tree's pins
scripts/restore_deps.sh --gen-gaps         # restore whatever `gn gen` cannot load
scripts/apply_patches.sh --layer base      # idempotent fixes

scripts/build_layer.sh base --gen          # or: skia | v8 | blink
```

Each script is idempotent and takes `--dir <chromium-src>`; the tree location
defaults to `$CHRONION_SRC`, then `./src`. Artifacts land in
`dist/<layer>/lib` with a `manifest.txt` next to them.

`restore_deps.sh` is the only step that decides what to download:

| Invocation | What it restores |
| --- | --- |
| `--preset base\|skia\|v8\|blink\|all` | the checkouts that layer needs, by name |
| `--gen-gaps` | whatever `gn gen` reports it cannot load, one round at a time |
| `--missing-list <file>` | the checkout that owns each missing path |
| `--only a,b` | exactly those `src/`-relative DEPS paths |
| `--verify` | report what is missing, no network |
| `--list` | presets, and how many entries the tree's DEPS has |

Chromium builds with GNU **thin** archives on Linux (`!<thin>`): they store
only member paths, so copying them alone ships a few KB of index. The script
repacks every thin archive into a standalone archive (MRI `ADDLIB`, with a
staged-copy fallback for duplicate basenames), packs `obj/v8` objects into
`libv8_objects.a` because V8's core targets are `source_set`s, prints member
counts, and fails the layer if a `base`/`skia`/`v8` artifact set is under
1 MB.

## Running one layer in CI

`.github/workflows/build_layers.yml` is a `workflow_dispatch` workflow with a
`layer` input (`all`, `base`, `skia`, `v8`, `blink`, `blink-preflight`).
`blink-preflight` stops after `gn gen` and reports the graph's missing inputs
instead of compiling, so it answers in minutes.

```sh
gh workflow run build-layers -f layer=base
gh run watch
```

Each layer is its own job on `ubuntu-latest`:

1. free disk space (`/usr/share/dotnet`, `/usr/local/lib/android`, `/opt/ghc`,
   CodeQL cache, docker images) and print `df -h`,
2. checkout, fetch the tarball (sha256 verified), install the toolchain,
3. restore the layer's DEPS checkouts, then let `--gen-gaps` close the rest,
4. ask the graph for missing inputs and restore those checkouts, regenerate,
5. `scripts/build_layer.sh <layer>`,
6. upload `dist/<layer>` as `chronion-<layer>-<sha>` with `if: always()`.

The jobs are independent, so one failing never cancels the others; `blink` is
`continue-on-error`.

## Layout

```text
args/core.gn                     GN arguments every layer declares
args/layer-<layer>.gn            the arguments only that layer's graph declares
scripts/write_args.sh            write out/core/args.gn for one layer
scripts/setup_env.sh             apt deps, gn v2614 (CIPD), clang 24, rust, node/tsc/mold
scripts/fetch_source.sh          download, sha256-check and extract the tarball
scripts/restore_deps.sh          DEPS-driven checkout restore (presets, gen gaps, missing lists)
scripts/apply_patches.sh         all surgical fixes, idempotent
scripts/build_layer.sh           build base | skia | v8 | blink, collect artifacts
scripts/blink_preflight.py       report a layer's missing inputs without compiling
scripts/extract_archive.py       extract toolchain tarballs over placeholder directories
shims/llvm_libc_shared_math.h    libm shim for V8's 18 llvm-libc math calls
.github/workflows/build_layers.yml
```

The source tree, build dir and artifacts (`src/`, `out/`, `dist/`,
`.chronion-tools/`) are not tracked.

## How it works

1. **Fetch** — the 684 MiB tarball is downloaded to disk, checked against the
   published SHA-256, and only then extracted with one path component stripped
   (`chromium_src/`). Extraction goes to `<dest>.partial` and is renamed only
   after `DEPS`, `chrome/VERSION` and the Blink core build files are verified,
   so an interrupted run never leaves a usable-looking half tree.

2. **Toolchain** — apt packages the build files probe with `pkg-config`, a
   `dri.pc` that Debian's `libdrm-dev` omits, gn **v2614** from CIPD
   (`git_revision:ed7fee04cb30b96ed40ef188acfad5417349e399`, symlinked to
   `buildtools/linux64/gn` because V8 metagen looks there), Chromium's Clang 24
   and Rust toolchains via the tree's own `update.py` scripts, and
   Node/node_modules/TypeScript/mold at the versions `DEPS` pins.

3. **Restore** — `restore_deps.sh` evaluates the tree's `DEPS` as Python (with a
   stand-in for `Var`), so every entry yields the exact URL and revision
   gclient would use, including the `{'url': …, 'condition': …}` form and
   revisions written as `Var('v8_revision')`. Each missing checkout is fetched
   as a gitiles `+archive` tarball (one revision, no `.git`; codeload for
   github URLs) and extracted in place. `--gen-gaps` closes the loop: run
   `gn gen`, read the build files it names, restore the checkouts that own
   them, repeat.

4. **Patch** — the fixes in `scripts/apply_patches.sh` (below), then
   `gn gen out/core` and `ninja`.

## What the patches fix

* **Root graph consistency.** The root `BUILD.gn` is rewritten to declare the
  layer's real targets — `//base`, `//skia`, `//v8` or
  `//third_party/blink/renderer/core:core` and `…/platform:platform`. V8's
  metagen runs `gn desc` against a temporary build dir; a layer-scoped root
  keeps that view identical to `gn gen out/core`, so the generated
  instance-type table matches what Torque emits. It also keeps the browser
  shell (`//content/shell`) and every browser-side subtree out of a core
  build.
* **gn version.** Debian's gn is too old; newer gn (2676+) adds stricter
  generated-header checks this tree does not satisfy. v2614 is the tree's pin.
* **llvm-libc shim.** Only installed when the tree has no llvm-libc sources:
  `v8/src/base/ieee754.cc` includes `third_party/llvm-libc/src/shared/math.h`
  and calls 18 double-precision entry points.
  `shims/llvm_libc_shared_math.h` forwards them to libm.
* **Rust cxx bindings** — `:${target_name}_gen` moved to `public_deps` so the
  generated header is in dependents' inputs.
* **Missing includes** — `<stddef.h>` in
  `partition_alloc/internal_allocator_forward.h`, `<string.h>` in
  `base/debug/proc_maps_linux.cc`.
* **libstdc++ 14 C++23 gaps** — `std::from_range`, `assign_range`,
  `append_range` and `resize_and_overwrite` are unavailable there; the
  replacements in `span.h`, `to_vector.h`, `sampling_heap_profiler.cc`,
  `utf_string_conversions.cc`, `strcat_internal.h` and `vlog.cc` are
  behaviourally identical.
* **Pruned-tooling stubs** — `//third_party/closure_compiler` no-op templates,
  created only when the directory is absent.

Every patch is idempotent and every patch reports rather than fails when its
context has moved on, so a coherent upstream tree cannot be broken by a stale
hunk; set `CHRONION_STRICT_PATCHES=1` to make a missing context an error. No
patch repairs a pruned archive: `chromium_143_diet.tar.gz` carries every
`BUILD.gn`, `*.gni` and `DEPS` from `e51718ab88`, so the GN stub overlays,
`.pydeps` placeholders, Rust source pruning and the `mojom.gni` repair the
older `webgtk_core_draft` archive needed are gone.

`args/core.gn` is release, static, no symbols, host sysroot, no custom libc++,
with Rust on. Layer knobs live in `args/layer-<layer>.gn` (`skia_use_dawn`,
`v8_symbol_level`, `v8_enable_sandbox`, `blink_symbol_level`) because gn treats
an assignment that nothing in the layer's graph reads as an error — a base
build never loads `v8/BUILD.gn`, so it must not pass `v8_*` arguments. Note
that `enable_js_protobuf` is not a declared argument in this M143 tree either;
setting it would fail `gn gen`.

## Updating Chromium

Track **Extended Stable**, not Stable. Extended Stable ships every 8 weeks and
is every fourth milestone, so a core build only has to absorb a new tree four
times a year instead of twenty-six times. When a new tarball lands:

1. bump the URL, revision and SHA-256 in `scripts/fetch_source.sh` and the
   table above,
2. nothing else needs a revision: `restore_deps.sh` reads the new tree's
   `DEPS`,
3. run `scripts/apply_patches.sh --dry-run` — a patch reporting
   `unchanged … (context not found)` means upstream changed the code it
   targets, which is worth a look even though it no longer fails the build,
4. rebuild `base`, then `skia`, then `v8`, and only then `blink`.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| `sha256 mismatch` from `fetch_source.sh` | the tarball changed or the download was truncated; re-run, or pass `--no-verify` only if you changed `--url` deliberately |
| `gn gen` cannot load `//v8/...` or `//third_party/skia/...` | that repository has not been restored; `scripts/restore_deps.sh --gen-gaps` |
| `gn gen` cannot load some other `//path` | `--gen-gaps` restores what DEPS owns; a path outside DEPS needs `--only` or a manual checkout |
| `gn gen` fails with `Build argument has no effect` | an argument not declared by this tree was added to `args.gn` |
| `metagen: gn not found under <root>/buildtools` | `setup_env.sh` has not linked `buildtools/linux64/gn`; re-run it |
| Build dies with `No space left on device` | the CI job's disk-cleanup step did not run; `src` + toolchain + `out/core` needs ~20 GB |
| v8 job times out | raise `timeout-minutes` for that job; metagen is the slow part |
| `FAILED: gen/v8/metagen/...` with `Segmentation fault` | a host `LD_LIBRARY_PATH` shadows the libraries the prebuilt `libclang.so` needs; `build_layer.sh` unsets it, set `CHRONION_KEEP_LD_LIBRARY_PATH=1` to opt out |
| a layer's archive is only a few KB | it is a GNU thin archive that escaped repacking; `build_layer.sh` fails the layer rather than shipping it |

## License

BSD-3-Clause for Chronion's scripts, GN configuration and patches; see
`LICENSE`. The Chromium tree they operate on keeps its own (BSD-style)
licenses, and patched Chromium files retain their original headers.
