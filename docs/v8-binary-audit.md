# V8 layer binary audit

Audit of the verified `v8` artifact built by Chronion, used as the blueprint for
the first standalone layer repository, `chronion-dev/v8`.

## Provenance

| Field | Value |
| --- | --- |
| Workflow run | [50870306178](https://github.com/M5Devs/Chronion/actions/runs/50870306178) (`build-layers`, job `v8`, 1 h 10 m 12 s) |
| Source commit | `d7d92675ebbe3f9e8271cc61fa8a5c8634b6b9e8` |
| Artifact | `chronion-v8-d7d92675ebbe3f9e8271cc61fa8a5c8634b6b9e8`, 197,642,064 B unpacked (33,480,986 B compressed) |
| Tree | pruned Chromium core, `chrome/VERSION` 143.0.7499.0, V8 `13c7e3135187c1b0c7344e42529fbc27ba0e47f1` per the tag's `DEPS` |
| Build args | `args/core.gn`: `is_debug=false`, `symbol_level=0`, `is_component_build=false`, `use_thin_lto=false`, `v8_enable_sandbox=false`, `enable_rust=true` |
| Ninja | `v8 v8_libbase v8_libplatform v8_snapshot`, 4 jobs, exit 0, 3820 s |

## Artifact inventory

```
lib/libv8_objects.a            196,603,414 B   (1528 members)
lib/obj/v8/libv8_libbase.a         493,348 B   (41 members)
lib/obj/v8/libv8_libplatform.a     199,486 B   (10 members)
lib/snapshot_blob.bin              345,816 B
manifest.txt                           407 B
```

All three archives begin with `!<arch>`, so they are real fat archives rather than
`!<thin>` placeholders: linking works from the artifact alone.

Members of `libv8_objects.a` are staged as `NNNNNNN_<basename>.o`, a repacking
precaution that drops the source directory from the name. The directory is
recovered from `v8/BUILD.gn` (`sources` lists of `v8_base_without_compiler`,
`v8_compiler`, `v8_initializers`, `v8_snapshot`, `v8_init`, `cppgc_base`,
`torque_base`, and the rest), plus `src/inspector/BUILD.gn` and `test/BUILD.gn` at
the same revision. 44 basenames needed the leading namespace of
`nm --defined-only -C` to place, and `synchronization-point-support.o` belongs to
`src/base`. Ambiguous basenames (`allocation.cc` exists in `src/utils` and
`src/heap/cppgc`, `bytecodes.cc` appears twice) resolve to the first target that
lists them; `docs/v8-objects.txt` keeps the full mapping.

Symbol surface: 197,265 defined symbols in `libv8_objects.a`. Object bytes total
175,015,496 B; the remaining ~21.6 MB of the archive is symbol tables, string
tables and `ar` padding.

## Size by subsystem

| Area | Objects | Bytes | Share |
| --- | ---: | ---: | ---: |
| `(torque-generated)` | 528 | 46,579,352 | 26.61% |
| `src/compiler/turboshaft` | 67 | 37,752,256 | 21.57% |
| `src/maglev` | 27 | 15,632,720 | 8.93% |
| `src/compiler` | 104 | 13,022,040 | 7.44% |
| `src/objects` | 84 | 8,252,600 | 4.72% |
| `src/builtins` | 75 | 7,203,864 | 4.12% |
| `src/wasm` | 45 | 6,463,064 | 3.69% |
| `src/heap` | 68 | 5,979,032 | 3.42% |
| `src/codegen` | 31 | 5,014,304 | 2.87% |
| `inspector+crdtp` | 45 | 3,152,968 | 1.80% |
| `src/interpreter` | 28 | 2,403,808 | 1.37% |
| `src/runtime` | 33 | 1,646,944 | 0.94% |
| `src/snapshot` | 24 | 1,470,216 | 0.84% |
| `src/wasm/baseline` | 3 | 1,435,864 | 0.82% |
| `src/execution` | 20 | 1,263,424 | 0.72% |
| `src/regexp` | 17 | 1,182,776 | 0.68% |
| `src/ic` | 9 | 1,157,232 | 0.66% |
| `src/json` | 3 | 1,154,064 | 0.66% |
| `src/compiler/backend/x64` | 4 | 1,132,752 | 0.65% |
| `src/parsing` | 13 | 1,107,552 | 0.63% |
| `src/compiler/backend` | 12 | 1,087,440 | 0.62% |
| `src/heap/cppgc` | 51 | 1,076,056 | 0.61% |
| `src/profiler` | 14 | 941,136 | 0.54% |
| `src/api` | 3 | 919,568 | 0.53% |
| `src/debug` | 12 | 790,912 | 0.45% |
| `src/flags` | 2 | 781,040 | 0.45% |
| `src/wasm/fuzzing` | 1 | 747,952 | 0.43% |
| `src/codegen/x64` | 3 | 531,392 | 0.30% |
| `src/ast` | 8 | 442,320 | 0.25% |
| `src/baseline` | 4 | 414,496 | 0.24% |
| `src/init` | 7 | 402,248 | 0.23% |
| `src/deoptimizer` | 6 | 378,160 | 0.22% |
| `src/logging` | 7 | 291,464 | 0.17% |
| `src/diagnostics/x64` | 3 | 239,992 | 0.14% |
| `src/base` | 21 | 224,608 | 0.13% |
| `src/diagnostics` | 8 | 160,080 | 0.09% |
| `src/libplatform` | 8 | 154,072 | 0.09% |
| `src/maglev/x64` | 2 | 153,088 | 0.09% |
| `src/tracing` | 7 | 150,768 | 0.09% |
| `src/handles` | 6 | 149,344 | 0.09% |
| `src/regexp/experimental` | 4 | 146,624 | 0.08% |
| `src/numbers` | 2 | 146,512 | 0.08% |
| `src/builtins/x64` | 1 | 141,872 | 0.08% |
| `src/common` | 3 | 135,808 | 0.08% |
| `src/base/platform` | 10 | 127,064 | 0.07% |
| `src/strings` | 8 | 125,088 | 0.07% |
| `src/snapshot/embedded` | 9 | 124,000 | 0.07% |
| `src/compiler-dispatcher` | 2 | 123,968 | 0.07% |
| `src/bigint` | 9 | 107,456 | 0.06% |
| `src/regexp/x64` | 1 | 99,216 | 0.06% |
| `src/extensions` | 5 | 73,872 | 0.04% |
| `src/utils` | 9 | 70,120 | 0.04% |
| `src/codegen/shared-ia32-x64` | 1 | 68,312 | 0.04% |
| `src/roots` | 1 | 67,208 | 0.04% |
| `src/date` | 2 | 64,912 | 0.04% |
| `src/zone` | 4 | 49,088 | 0.03% |
| `src/base/numbers` | 7 | 49,040 | 0.03% |
| `src/sandbox` | 10 | 48,880 | 0.03% |
| `src/tasks` | 3 | 33,048 | 0.02% |
| `src/base/debug` | 2 | 27,776 | 0.02% |
| `src/heap/base` | 6 | 26,696 | 0.02% |
| `src/trap-handler` | 5 | 24,768 | 0.01% |
| `src/libplatform/tracing` | 2 | 23,192 | 0.01% |
| `src/libsampler` | 1 | 19,672 | 0.01% |
| `src/base/utils` | 1 | 18,560 | 0.01% |
| `src/base/sanitizer` | 2 | 16,208 | 0.01% |
| `src/deoptimizer/x64` | 1 | 8,088 | 0.00% |
| `src/execution/x64` | 1 | 2,728 | 0.00% |
| `third_party/siphash` | 1 | 1,256 | 0.00% |
| `src/heap/base/asm/x64` | 1 | 928 | 0.00% |
| `test/fuzzer` | 1 | 568 | 0.00% |

Turboshaft plus Turbofan is 113.1 MB (64.6%) and the Torque-generated builtins
add 46.6 MB (26.6%). The runtime, heap, objects, interpreter and regexp engines
together fit in 15 MB.

## Top 25 largest objects

| Object | Bytes | Area |
| --- | ---: | --- |
| `turbolev-frontend-pipeline.o` | 3,798,992 | `src/compiler/turboshaft` |
| `turbolev-escape-analysis.o` | 3,455,128 | `src/maglev` |
| `maglev-compiler.o` | 3,376,584 | `src/maglev` |
| `maglev-graph-builder.o` | 3,286,280 | `src/maglev` |
| `embedded.o` | 2,560,408 | `(torque-generated)` |
| `elements.o` | 2,182,400 | `src/objects` |
| `code-stub-assembler.o` | 2,010,112 | `src/codegen` |
| `turbolev-graph-builder.o` | 1,953,416 | `src/compiler/turboshaft` |
| `machine-lowering-phase.o` | 1,932,544 | `src/compiler/turboshaft` |
| `interface-descriptors.o` | 1,855,536 | `src/codegen` |
| `wasm-in-js-inlining-phase.o` | 1,665,184 | `src/compiler/turboshaft` |
| `machine-operator.o` | 1,652,304 | `src/compiler` |
| `type-assertions-phase.o` | 1,555,856 | `src/compiler/turboshaft` |
| `turboshaft-graph-interface.o` | 1,548,896 | `src/wasm` |
| `iterator-helpers-tq-csa.o` | 1,491,160 | `(torque-generated)` |
| `maglev-ir.o` | 1,412,944 | `src/maglev` |
| `maglev-graph-optimizer.o` | 1,365,128 | `src/maglev` |
| `liftoff-compiler.o` | 1,346,888 | `src/wasm/baseline` |
| `code-elimination-and-simplification-phase.o` | 1,334,448 | `src/compiler/turboshaft` |
| `typed-optimizations-phase.o` | 1,334,432 | `src/compiler/turboshaft` |
| `wasm-optimize-phase.o` | 1,324,072 | `src/compiler/turboshaft` |
| `cast-tq-csa.o` | 1,246,712 | `(torque-generated)` |
| `memory-optimization-phase.o` | 1,244,824 | `src/compiler/turboshaft` |
| `pipelines.o` | 1,225,312 | `src/compiler/turboshaft` |
| `graph-builder.o` | 1,223,784 | `src/compiler/turboshaft` |

`turbolev-frontend-pipeline.o` (3.6 MB) and `turbolev-escape-analysis.o` (3.3 MB)
are single translation units. Splitting them is the cheapest way to speed up
linking and to let a diet build drop the Turbolev pipeline without touching the
rest of the compiler.

## Objects that should not be in a shipped V8 archive

| Member | Bytes | Why it is there |
| --- | ---: | --- |
| `test-torque-tq-csa.o` | 861,488 | generated from `v8/test/torque/test-torque.tq`, kept in `torque_files` to satisfy `run_torque` |
| `test-torque-tq.o` | 568 | same file, index side |
| `implementation-visitor.o` | 1,195,680 | Torque compiler, only needed by `run_torque` |
| `torque-parser.o` | 1,194,512 | Torque compiler |
| `torque-compiler.o` | 96,600 | Torque compiler |
| `torque.o` | 57,096 | `torque_base` driver |
| `json-parser.o` (language server) | 122,912 | Torque LS |
| `generate-bytecodes-builtins-list.o` | 52,344 | `generate_bytecode_builtins_list` tool |
| `mksnapshot.o` | 34,840 | snapshot tool |
| `snapshot-empty.o` | 2,776 | snapshot tool |
| `wasm-fuzzer-common` object | 747,952 | `src/wasm/fuzzing`, test-only |
| `trap-fuzzer.o` | 568 | `test/fuzzer` harness |

That is roughly 4.4 MB of build-time and test-only code inside the runtime
archive. It links harmlessly, but it lengthens every link and inflates the
artifact. Two duplicated members (`bytecodes.o` 271,032 B and
`bytecode-operands.o` 5,992 B, each present twice) come from the same generator
tool leak.

## `libv8_libbase.a` (41 members, 438.8 KiB)

| Member | Bytes | Member | Bytes |
| --- | ---: | --- | ---: |
| `logging.o` | 66,528 | `platform-posix.o` | 51,248 |
| `virtual-address-space.o` | 28,920 | `region-allocator.o` | 21,752 |
| `platform-linux.o` | 21,632 | `stack_trace_posix.o` | 19,952 |
| `bignum.o` | 19,880 | `random-number-generator.o` | 18,560 |
| `bounded-page-allocator.o` | 14,504 | `page-allocator.o` | 14,208 |
| `virtual-address-space-page-allocator.o` | 13,136 | `emulated-virtual-address-subspace.o` | 12,616 |
| `synchronization-point-support.o` | 12,320 | `time.o` | 11,056 |
| `memory-protection-key.o` | 10,992 | `ieee754.o` | 9,760 |
| `lsan-page-allocator.o` | 8,440 | `stack_trace.o` | 7,824 |
| `fast-dtoa.o` | 7,792 | `lsan-virtual-address-space.o` | 7,768 |
| `bignum-dtoa.o` | 7,600 | `fixed-dtoa.o` | 7,472 |
| `platform.o` | 6,264 | `cpu-x86.o` | 6,112 |
| `division-by-constant.o` | 5,080 | `mutex.o` | 3,720 |
| `platform-posix-time.o` | 3,600 | `bits.o` | 3,544 |
| `semaphore.o` | 3,280 | `condition-variable.o` | 3,152 |
| `cached-powers.o` | 3,104 | `cpu.o` | 2,640 |
| `dtoa.o` | 2,632 | `thread-id.o` | 2,248 |
| `sys-info.o` | 2,112 | `strings.o` | 1,984 |
| `vlq-base64.o` | 1,824 | `file-utils.o` | 1,600 |
| `once.o` | 1,240 | `abort-mode.o` | 696 |
| `diy-fp.o` | 560 | | |

`libv8_libbase.a` needs nothing beyond libc, pthreads and `-ldl`, so the layer
never has to carry Chromium's `//base`.

## `libv8_libplatform.a` (10 members, 173.1 KiB)

`default-foreground-task-runner.o` 42,752, `default-platform.o` 41,392,
`default-job.o` 21,552, `default-worker-threads-task-runner.o` 18,568,
`tracing-controller.o` 16,160, `delayed-task-queue.o` 10,952, `task-queue.o`
8,584, `trace-config.o` 7,032, `default-thread-isolated-allocator.o` 5,864,
`worker-thread.o` 4,408.

`snapshot_blob.bin` (345,816 B) is produced by `mksnapshot` from the same objects,
so the layer ships a start-up-ready isolate.

## KEEP

| Path | Objects | Bytes |
| --- | ---: | ---: |
| `src/objects`, `src/builtins`, `src/heap`, `src/runtime`, `src/interpreter`, `src/execution`, `src/ic`, `src/json`, `src/parsing`, `src/ast`, `src/regexp`, `src/snapshot`, `src/codegen` | 491 | 40,495,960 |
| `src/compiler` (Turbofan, without Turboshaft) | 122 | 15,366,200 |
| `src/compiler/turboshaft` | 67 | 37,752,256 |
| `src/maglev` | 29 | 15,785,808 |
| `src/wasm` (+ `baseline`, `fuzzing`) | 49 | 8,646,880 |
| `src/torque` | 23 | 4,438,816 |
| `src/inspector` + `third_party/inspector_protocol/crdtp` | 45 | 3,152,968 |
| `src/base` + `src/libplatform` | 55 | 1,031,824 |
| Torque-generated (`-tq`, `-tq-csa`, `embedded.o`) | 528 | 46,579,352 |
| cppgc, diagnostics, deoptimizer, flags, api, debug, init, logging, tracing, tasks, bigint | 119 | 1,765,432 |

## OPTIONAL: measured cost of each diet knob

| Knob | Cuts | Objects | Bytes saved |
| --- | --- | ---: | ---: |
| `v8_enable_turboshaft=false` | Turboshaft-only phases and pipelines | 67 | 37,752,256 |
| `v8_enable_maglev=false` | `src/maglev` (29 objects including `turbolev-escape-analysis.o`; 27 sit in the `src/maglev` directory, 2 are `maglev-*` files listed under `src/compiler`) | 29 | 15,785,808 |
| `v8_enable_webassembly=false` | `src/wasm` (45), `src/wasm/baseline` (3), `src/wasm/fuzzing` (1), Turboshaft wasm reducers | 49 + ~12 | 8,646,880 + ~2,000,000 |
| `v8_enable_inspector=false` | `src/inspector`, `crdtp` | 45 | 3,152,968 |
| `v8_enable_i18n_support=false` | `intl-objects`, `js-collator`, `js-date-time-format`, `js-number-format`, `js-segmenter`, `js-display-names`, `js-list-format`, `js-relative-time-format`, `js-duration-format`, `js-locale`, `js-break-iterator`, `js-plural-rules`, `language-tag` | 40 | 2,515,800 |
| `v8_enable_temporal_support=false` | `js-temporal-*`, `builtins-temporal.o` | 6 | 1,108,776 |
| drop `test-torque.tq` from `torque_files` | `test-torque-tq.o`, `test-torque-tq-csa.o` | 2 | 862,056 |
| exclude `src/wasm/fuzzing` and `test/fuzzer` | fuzzer harness objects | 2 | 748,520 |
| keep the Torque compiler out of `v8_objects` | `torque-*`, `implementation-visitor.o`, `ls/json-parser.o` | 7 | 2,666,800 |
| keep tool objects out (`mksnapshot`, `snapshot-empty`, `generate_bytecode_builtins_list`) | tool objects | 4 | 89,960 |
| `v8_enable_wasm_gdb_remote=false` / `v8_enable_webassembly=false` extras | wasm debug and interpreter helpers | 12 | ~950,000 |

These are object bytes, so each saving is an upper bound; `-ffunction-sections`
makes the link delta close to the object delta. Dropping every row would remove
about 68 MB of the 175 MB, at the price of no wasm, no JIT tiers, no DevTools and
no ICU. The sensible first diet is the tooling leak plus the test objects (4.4 MB,
zero functional loss), then Maglev (15.8 MB) and Inspector (3.2 MB), which are
flags rather than patches.

## DROP: present in `v8/` but producing zero objects

| Path | Why it can go |
| --- | --- |
| `test/` | no build-time need; `test-torque.tq` is the one file that leaks into the library |
| `benchmarks/`, `samples/`, `fuzzers/`, `docs/`, `infra/`, `test262/` | no objects |
| `tools/` | no objects; `tools/code_coverage/js_source_maps/*.gni` matter only to Chromium's graph |
| `third_party/` | `v8_libbase` and `v8_libplatform` need nothing from it |
| `src/arm`, `src/arm64`, `src/ia32`, `src/mips64`, `src/riscv`, `src/s390`, `src/ppc`, `src/loong64` | zero objects on x64; the x64 code lives in `src/codegen/x64`, `src/compiler/backend/x64`, `src/diagnostics/x64`, `src/heap/base/asm/x64`, `src/base/cpu-x86.cc` |
| `src/base/platform/platform-*.cc` for win32, macos, freebsd, aix, fuchsia, openbsd, solaris, zos | zero objects; only `platform-posix`, `platform-linux` and `platform-posix-time` compile |
| per-arch `src/diagnostics/*`, `src/wasm/baseline/*`, `src/compiler/backend/*`, `src/maglev/*-{arm,arm64,riscv,s390,ppc,loong64}` | zero objects |
| `src/trap-handler/handler-inside-win.cc`, `handler-outside-win.cc` | zero objects; the POSIX handler is used |
| `include/` | headers only, but required: it is V8's public API |
| `BUILD.gn`, `*.gni`, `gni/` | required: the standalone gn graph |

Verified: the archive holds exactly one architecture family (x64). No `arm64`,
`riscv`, `ppc`, `s390`, `loong64` or `mips` object appears, and
`push_registers_asm.o` resolves to `src/heap/base/asm/x64`; the ARM names only
clash by basename.

## External dependencies for a standalone build

| Dependency | Needed by | How Chronion supplies it |
| --- | --- | --- |
| `gn` v2614, `git_revision:ed7fee04cb30b96ed40ef188acfad5417349e399` | generating `out/*` | CIPD `gn/gn/linux-amd64` in `setup_env.sh` |
| clang and libc++ (`-std=c++23`) | everything | `third_party/llvm-build/Release+Asserts` from the pruned tree |
| Rust and cargo, only with `enable_rust` | `third_party/rust/chromium_crates_io` | `setup_env.sh`; `v8_enable_rust=false` removes the need |
| `fp16` (`third_party/fp16/src`) | float16 builtins in `src/objects` and `src/wasm` | restored by `restore_deps.sh` |
| `highway` (`third_party/highway/src`) | SIMD builtin paths | restored by `restore_deps.sh` |
| `llvm-libc` shared math | 18 `LIBC_NAMESPACE::shared::*` double symbols | `shims/llvm_libc_shared_math.h` installed as `shared/math.h` |
| `llvm-libclang` (GCS tarball) | `metagen`, host byte-order generator | restored by `restore_deps.sh`; needs a sanitized `LD_LIBRARY_PATH` |
| `zlib` | snapshot compression in `mksnapshot` | Chromium `third_party/zlib`, or system `-lz` |
| `icu` | only with `v8_enable_i18n_support=true` | `third_party/icu`, or turn the flag off |
| `abseil` | `v8_abseil` for `cppgc` in this tree | `third_party/abseil-cpp` |
| `inspector_protocol` (python3, jinja2) | `inspector_protocol_generate` | shipped in `third_party/inspector_protocol` |
| node and tsc | nothing in V8 itself | Chromium webui targets only |

## Blueprint for `chronion-dev/v8`

```
chronion-dev/v8/
├── README.md                     # provenance, gn args, artifact layout
├── LICENSE                       # BSD-3-Clause, V8's own
├── args/v8.gn                    # audited arg set plus the v8_enable_* knobs
├── shims/llvm_libc_shared_math.h # 18 shared::* double symbols
├── deps/deps.txt                 # pinned fp16, highway, libclang revisions
├── scripts/
│   ├── setup_env.sh              # gn v2614, clang, ninja, optional rust
│   ├── restore_deps.sh           # fp16, highway, libclang, llvm-libc math
│   ├── apply_patches.sh          # libstdc++ gaps, torque test cut
│   └── build_v8.sh               # gn gen + ninja v8 v8_libbase v8_libplatform
└── .github/workflows/build.yml   # artifact plus release upload
```

Arg set for the standalone repository, starting from the audited values and
adding the V8 knobs the Chromium tree sets implicitly:

```gn
is_debug = false
symbol_level = 0
v8_symbol_level = 0
is_component_build = false
use_custom_libcxx = false
v8_enable_sandbox = false
v8_enable_webassembly = true
v8_enable_maglev = true
v8_enable_i18n_support = false
v8_enable_temporal_support = true
v8_enable_inspector = true
v8_monolithic = false
v8_use_external_startup_data = true
treat_warnings_as_errors = false
```

Publishing checklist for the first release: `libv8_objects.a`,
`libv8_libbase.a`, `libv8_libplatform.a`, `snapshot_blob.bin`, `v8config.h` and
the `include/` tree, plus a `manifest.txt` carrying the same fields the layer
manifest already records (targets, gn args hash, ninja status, elapsed seconds).

## Method

1. `gh run download 50870306178 -R M5Devs/Chronion -D /tmp/v8_artifact`.
2. `ar t` and `ar tv` for member lists and sizes; `ar x` into `/tmp/v8objs` for
   per-object measurement (172 MiB on disk).
3. Source mapping from `v8/BUILD.gn`, `src/inspector/BUILD.gn` and
   `test/BUILD.gn` at V8 `13c7e313`, fetched as base64 from gitiles; 44 basenames
   placed through `nm --defined-only -C` namespaces.
4. `nm --defined-only` on the archive for the symbol count.
5. No `gn`, no `ninja`, no compilation: the audit is pure archive inspection.
