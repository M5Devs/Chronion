# Why the blink layer fails

> **Historical.** This post-mortem was written against the pruned
> `webgtk_core_draft` archive, where the tree's build files came from several
> revisions and the restores were tag-pinned. Chronion now builds from
> `chromium_143_diet.tar.gz` (`e51718ab88`), whose `BUILD.gn`, `*.gni` and
> `DEPS` are all from one revision, so the revision skew described below (and
> the `refs/heads/main` `.mojom` merge it motivated) no longer exists.

Evidence base: run 51432660120 (`blink` job), 23 failed ninja edges, 166 483 log
lines, plus the `blink-preflight` run 51385427759. Numbers below come from those
two logs.

## Summary

`blink` does not fail on one bug. Its closure is not "the renderer", it is most
of Chromium: ANGLE, Dawn, WebRTC, TFLite, Perfetto, Vulkan/XCB surfaces, viz and
the WebUI TypeScript toolchain all come in through `blink/renderer/core:core`
and `blink/renderer/platform:platform`. The pruned archive plus tag-pinned
restores cannot supply a *coherent* version of that closure, so the build fails
in six independent ways at once.

The preflight hides the problem: it reported

```
graph inputs: 0 missing in the closure of third_party/blink/renderer/core:core third_party/blink/renderer/platform:platform
round 2: 0 missing
```

and the build then failed. The check only walks inputs **declared by gn**
(`build.ninja` order-only inputs). A header reached through `#include` from a
dependency's include path is invisible to it, which is why
`spirv-tools/libspirv.hpp` and `dawn/webgpu.h` were missing in a closure the
preflight called complete.

## Failure taxonomy

| Count | Category | Examples |
| --- | --- | --- |
| 14 | `obj/third_party/*` targets | ANGLE Vulkan backend, WebRTC overrides, TFLite |
| 3 | `gen/third_party/*` | `web_idl_database.pickle`, devtools grit stamp, `tflite_support` proto |
| 2 | `obj/services/*` | `on_device_model` |
| 1 each | `obj/crypto`, `obj/components`, `gen/ui`, `gen/components` | `StartsWith`, TFLite op resolver, composebox tsc, autocomplete proto |

Grouped by cause:

1. **Pruned third-party sources whose headers are not gn inputs** (5 edges).
   `spirv-tools/libspirv.hpp` (x2, ANGLE translator), `dawn/webgpu.h`,
   `third_party/dawn/include/dawn/dawn_proc_table.h`,
   `partition_alloc/pointers/raw_ptr_exclusion.h`. The directories survive as
   `BUILD.gn`-only placeholders, so gn generates the targets and ninja then
   fails on the include.

2. **Platform headers for ANGLE's Vulkan backend** (8 edges).
   `unknown type name 'xcb_window_t'`, `xcb_get_geometry`,
   `XCB_MAP_STATE_VIEWABLE`, `VK_KHR_XCB_SURFACE_EXTENSION_NAME`,
   `vkCreateWaylandSurfaceKHR`, `vkCreateXcbSurfaceKHR`,
   `VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME` in
   `DisplayVkXcb/DisplayVkWayland/WindowSurfaceVk*`. `third_party/vulkan-headers`
   is pruned and the runner has no libxcb development headers.

3. **libstdc++ instead of Chromium's libc++** (7 edges).
   `unknown type name 'nullptr_t'; did you mean 'std::nullptr_t'?` in
   `third_party/webrtc/rtc_base/ssl_stream_adapter.h:132`, plus
   `no viable conversion from 'const webrtc::Location' to 'const Location'` and
   `redefinition of 'LoggingSeverity' / 'LogErrorContext' / 'LogMessage'` and
   `typedef redefinition with different types` in
   `third_party/webrtc_overrides`. libc++ declares `::nullptr_t` in the global
   namespace; libstdc++ does not. `use_custom_libcxx = false` (set in
   `args/core.gn`) means every such assumption breaks, and the overrides layer
   was written against a different webrtc revision than the one restored.

4. **Schema skew between restored and archive files** (6 edges).
   `use of undeclared identifier 'TensorType_UINT4' / 'TensorType_FLOAT8_E5M2' /
   'TensorType_FLOAT8_E4M3FN'` and `no member named ... in ...` in
   `tflite_op_resolver`, `flatbuffer_conversions`, `mmap_allocation`: the TFLite
   flatbuffer schema in the tree is older than the code in
   `third_party/tflite_support`. Same shape in
   `gen/.../autocomplete_scoring_model_metadata.pb.h` and
   `base_options.pb.h`, where `stub_missing_protos.py` wrote empty stubs
   ("proto stubs: 2 created") that generate headers with no fields.

5. **Restore revision skew, mojom vs TypeScript** (1 edge, 68 outputs).
   `gen/ui/webui/resources/cr_components/composebox/tsconfig_build_ts.json`
   fails with `TS2305: Module ... has no exported member` for
   `TabAttachmentSource`, `DriveUploadError`, `ContextUploadErrorType` and
   `ContextUploadStatus`. Verified against gitiles: at
   `refs/tags/143.0.7499.0` neither
   `components/omnibox/browser/searchbox.mojom` nor the tag's own
   `composebox/common.ts` mentions `TabAttachmentSource`; `main`'s
   `searchbox.mojom` does. The archive's TypeScript is main-era, the restored
   mojom was tag-era, so the two halves of one interface disagree.

6. **Base API drift** (3 edges).
   `no matching function for call to 'StartsWith'` in
   `crypto/unexportable_key_software_unsecure.cc:300`, `use of undeclared
   identifier 'CheckedInt'`, `use of undeclared identifier 'perfetto'` — code in
   the archive compiled against a newer/older `//base` than the headers present.

## What this means

The blink layer as currently defined is the wrong unit of work for a pruned
tree: it drags in every heavyweight third-party project Chromium has. Two
directions are possible.

**Narrow the layer.** Build a target that does not pull ANGLE/Dawn/WebRTC/WebUI
at all, for example `blink/renderer/platform:platform` alone, or
`blink/renderer/core:core` with `blink_enable_generated_code_formatting = false`
and the GPU/media deps cut. Cheap to try, and it produces a genuinely useful
artifact (Blink's platform layer) without pretending the whole renderer builds.

**Make the closure coherent.** That means restoring, at one revision:
`third_party/spirv-tools`, `third_party/dawn`, `third_party/vulkan-headers`,
`partition_alloc` headers, a `tflite` schema matching `tflite_support`, real
`.proto` files instead of stubs, and either in-tree libc++ or a webrtc revision
that builds against libstdc++.

## Changes made from this analysis

* `restore_deps.sh` now reads the `.mojom` files from `refs/heads/main` first
  and falls back to `refs/tags/143.0.7499.0` (`CHRONION_MOJOM_REF` overrides),
  which removes the skew behind failure 5. Plain files still come from the tag:
  the archive's own DEPS pins fork revisions, so pulling main-era headers would
  break the layers that are green today.
* `blink_preflight.py` gained a compile round (`--compile <seconds>`, run by the
  workflow when `check_headers` is set): it builds with `ninja -k 0` for a
  bounded time and reports every `fatal error: '...' file not found` with a hint
  pointing at the checkout to restore. Replayed against the run 51432660120 log
  it reports exactly the four headers listed in cause 1.

## Next steps, in order of cost

1. Extend the preflight with a compile round and feed `file not found` paths into
   `restore_deps.sh`; that alone would have caught failures 1 and 2.
2. Restore `third_party/{spirv-tools,dawn,vulkan-headers}` at the DEPS pins and
   install `libxcb1-dev`, `libxcb-shm0-dev`, `libxcb-keysyms1-dev`,
   `libxkbcommon-dev` on the runner.
3. Decide the libc++ question: if `buildtools/third_party/libc++` survives in the
   archive, set `use_custom_libcxx = true`; otherwise pin webrtc to the revision
   the overrides were written for.
4. Stop stubbing `.proto` files; restore them, or drop the targets that need
   them from the closure.
