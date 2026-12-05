---
slug: vulkan-driver
title: A guest Vulkan driver over the GPU device
status: draft
created: 2026-12-05
authors: [progrium]
depends: [gpu-device, gpu-sharing, wayland-compositor]
areas: [linux, gfx, build, tests]
branch: [gpu-spike]
---

# Proposal: A guest Vulkan driver over the GPU device

[Sign here once you've reviewed the whole doc and take responsibility for it, by hand, with `zig build design -- sign vulkan-driver`, or with a `/sign vulkan-driver` comment on the PR, as described under Signature in README.md. Agents never sign.]

## Abstract

Linux programs that render with Vulkan run on the host's GPU through `libvulkan_h9.so`, a Vulkan driver (an ICD) in the guest that translates Vulkan to WebGPU and sends it as Dawn Wire to `/9/dev/gpu` ([gpu-device](gpu-device.md)). Its swapchains on Wayland are shared textures ([gpu-sharing](gpu-sharing.md)) handed to h9wl through `h9_gpu_buffer_v1` ([wayland-compositor](wayland-compositor.md)), so a frame goes from the program to the window without leaving the host GPU. It's a subset of Vulkan 1.1, the part WebGPU can express, aimed at what ANGLE, toolkits, and simpler games need. With ANGLE's Vulkan backend, it also gives OpenGL ES, which is how Chrome and Electron draw, and with Zink, desktop OpenGL.

## Background

- **Linux programs render with Vulkan or GL, not WebGPU.** GTK 4, Qt Quick, SDL, Godot, and most games use Vulkan or GL. Chrome's GPU process draws through ANGLE, on Vulkan or GL. In a root without a GPU driver they all fall back to Mesa's llvmpipe and lavapipe, on the CPU, and present through `wl_shm` ([wayland-compositor](wayland-compositor.md)).
- **The Vulkan loader** (`libvulkan.so.1`) finds drivers through JSON manifests in `/usr/share/vulkan/icd.d/` (or `VK_ICD_FILENAMES`), each naming a shared library that implements `vk_icdGetInstanceProcAddr`. A driver doesn't need a kernel device: lavapipe has none.
- **Mesa's Vulkan runtime** (`src/vulkan/runtime/` and `src/vulkan/wsi/`) gives a driver its dispatch tables, object bookkeeping, render pass emulation over dynamic rendering, command buffer recording helpers, and WSI for Wayland, X11, and headless surfaces. Lavapipe, Venus, and the hardware drivers are built on it.
- **Tint**, Dawn's shader compiler, reads SPIR-V and writes WGSL. Its SPIR-V reader handles the SPIR-V that GLSL and HLSL compilers produce for Vulkan, within what WGSL can express.
- **The wire server refuses SPIR-V.** [gpu-device](gpu-device.md) turns off SPIR-V shader modules for guests, so shaders must cross as WGSL.
- **How far WebGPU reaches into Vulkan.** WebGPU was designed to run on Vulkan, so most of Vulkan's core maps onto it, but not all of it. The table under Proposal lists what doesn't.

## Proposal

### The driver

A Mesa Vulkan driver, `h9`, built in Mesa's tree on its runtime, as `libvulkan_h9.so` with its manifest, `h9_icd.json`. It's built by `zig build vulkan-driver` from a pinned Mesa release, for amd64 and arm64 against glibc and musl, and shipped in the same kind of archive layer as the GPU client, which it links. A root with the layer and a Vulkan loader gets the driver; `VK_ICD_FILENAMES` picks it when the root has others.

The driver opens one `#G` connection per `VkInstance`, and maps:

| Vulkan | WebGPU |
| --- | --- |
| `VkPhysicalDevice` | The adapter `#G` offers, with Vulkan's features and limits computed from WebGPU's |
| `VkDevice`, `VkQueue` | A device and its one queue. One queue family, with graphics, compute, and transfer |
| `VkBuffer`, `VkImage`, `VkImageView`, `VkSampler` | Buffers, textures, views, and samplers, made when memory is bound |
| `VkDeviceMemory` | See Memory, below |
| `VkShaderModule` | SPIR-V translated to WGSL by Tint, in the guest, when a pipeline is made (so specialization constants are known) |
| Descriptor set layouts, sets, and pipeline layouts | Bind group layouts, bind groups (made at first use after an update), and pipeline layouts |
| Push constants | A uniform buffer per command buffer, bound at a reserved group, written with `writeBuffer` before each draw that changed them |
| Graphics and compute pipelines | Render and compute pipelines; dynamic state is folded into a pipeline variant per combination used, cached |
| Render passes and dynamic rendering | Render passes; a subpass is its own pass, and input attachments are sampled textures |
| Command buffers | Recorded in the guest, encoded into a command encoder at `vkQueueSubmit` |
| Barriers and image layouts | Nothing: WebGPU tracks usage itself |
| Fences, binary and timeline semaphores | Tracked in the guest, signaled from `OnSubmittedWorkDone`; one queue makes semaphore waits within the device trivial |
| Queries | Occlusion and timestamp query sets |

### Memory

Vulkan lets a program map device memory persistently and write it directly, which WebGPU can't: buffers are mapped asynchronously, and only while the GPU isn't using them. The driver backs every host-visible `VkDeviceMemory` with guest memory, and keeps device-local memory on the GPU:

- **Host-visible, host-coherent memory** is a guest allocation. The driver tracks which ranges have changed (by `vkFlushMappedMemoryRanges` where the program calls it, and by write-protecting the mapping and taking faults where it doesn't), and uploads them with `writeBuffer` at the next `vkQueueSubmit`, ahead of the commands.
- **Host-visible, cached memory** read by the program (readbacks) is filled by a copy to a staging buffer and a `MapAsync` once the fence of the submit that wrote it signals.
- **Device-local memory** is a WebGPU buffer or texture, made at bind time from the resource's size, since WebGPU has no memory objects to suballocate from. Aliasing two resources in one allocation isn't supported.

### Surfaces and swapchains

| Surface | Swapchain images |
| --- | --- |
| `VK_KHR_wayland_surface` | Textures exported with [gpu-sharing](gpu-sharing.md), attached with `h9_gpu_buffer_v1`; acquire and present follow `begin`, `end`, and `wl_buffer.release` |
| `VK_EXT_headless_surface` | Plain textures, for tests and offscreen programs |
| `VK_KHR_xcb_surface`, `VK_KHR_xlib_surface` | Read back and put with `xcb_put_image` through Xwayland, a copy per frame, as Mesa's software drivers do |

The WSI is Mesa's, with a buffer path for `h9_gpu_buffer_v1` beside its `wl_shm` and dmabuf paths.

### What it doesn't support

Reported as absent through features and extensions, so programs that check fall back:

- **Geometry and tessellation shaders**, which WGSL has no stages for. DXVK, and with it most Wine Direct3D 10 and 11 games, needs geometry shaders, so it won't run.
- **Sparse resources**, memory aliasing, and **descriptor indexing** (bindless): WebGPU has fixed bind groups.
- **64-bit floats and integers in shaders**, subgroup operations beyond WebGPU's subgroups feature, and image atomics on most formats.
- **Polygon modes other than fill**, wide lines, logic ops, and pipeline statistics queries.
- **Multiple queues.** One family with one queue.
- **Shaders Tint can't translate**, which fail at pipeline creation with the reason.

What it does report depends on the adapter's WebGPU features: BC, ETC2, and ASTC compression, depth clamping, dual-source blending, clip distances, indirect first instance, and timestamp queries are each exposed only when the host's adapter has them.

### ANGLE and Chrome

ANGLE's Vulkan backend needs Vulkan 1.1 and a set of features of its own; the first milestone is the subset that covers them for OpenGL ES 3.0. Then a program that uses ANGLE as its GL (Chrome, Electron, and anything built with them) runs with `--use-angle=vulkan` on this driver, and its compositor's frames reach h9wl with no copy. Chrome's WebGPU in such a guest runs on Dawn's Vulkan backend over this driver, a translation from WebGPU to Vulkan and back that works but costs a layer.

## Rationale

- **A Vulkan driver rather than a GL one.** ANGLE and Zink already turn GL into Vulkan, so one Vulkan driver gives GL ES and desktop GL too; a GL driver over WebGPU would cover only GL.
- **Built on Mesa's runtime rather than from scratch.** The runtime gives dispatch, WSI, render pass emulation, and the object model that every Mesa driver shares, and its WSI already speaks Wayland and X11. What's left is the translation.
- **ANGLE's WebGPU backend instead.** It would put GL ES on `#G` with one fewer layer, but it's experimental, and it covers only programs that use ANGLE, not Vulkan programs or desktop GL.
- **Venus.** It serializes Vulkan fully to a host Vulkan driver, so it covers everything this doesn't, but its transport needs virtio-gpu and memory shared with the host, which h9 doesn't have, and it gives the guest the host's Vulkan driver unfiltered, rather than WebGPU's validated subset.
- **Translating shaders in the guest.** Tint runs in the driver, so the guest pays for translation and the host only ever sees WGSL, which [gpu-device](gpu-device.md)'s restrictions require.

## Compatibility

Nothing in h9 changes: the driver is a guest library on [gpu-device](gpu-device.md), [gpu-sharing](gpu-sharing.md), and [wayland-compositor](wayland-compositor.md)'s protocol. The build gains `zig build vulkan-driver` and its archive.

## Security

None beyond `#G`'s: the driver is guest code, and everything it sends is WebGPU through the wire server's validation and h9's restrictions.

## Done criteria

- [ ] Integration: "vkcube renders in the headless screen through h9wl on the h9 driver".
- [ ] Integration: "vulkaninfo lists the h9 driver with the adapter's features".
- [ ] Integration: "a compute program's results match lavapipe's".
- [ ] Integration: "a GL ES program on ANGLE's Vulkan backend renders through the driver".
- [ ] The dEQP-VK cases for the supported subset run, with the pass rate recorded; the failures are listed by cause (translation, a missing feature, or a driver bug).
- [ ] By hand: Chrome with `--use-angle=vulkan` and a GTK 4 program on its Vulkan renderer, in the window on macOS, Windows, and Linux.

## Implementation

1. The driver skeleton in Mesa's tree: instance, physical device from `#G`'s adapter, device, and queue.
2. Resources, memory with change tracking, and transfers.
3. Shaders through Tint, descriptors, push constants, and pipelines with their variant cache.
4. Command buffers, render passes, submission, fences, and semaphores.
5. WSI for headless, Wayland through `h9_gpu_buffer_v1`, and X11.
6. ANGLE on the driver, and the dEQP-VK subset.

## Open issues

- **ANGLE's needs.** Which of the features ANGLE's Vulkan backend requires, or emulates when absent, fall outside WebGPU, and whether ES 3.1's compute and ES 3.2 are reachable.

- **Write tracking.** Write-protecting mapped memory to find changed pages costs a fault per page per frame; whether flushes alone are enough for the programs that matter.
- **Pipeline variants.** How many dynamic-state combinations real programs use, and whether a variant cache stays small.
- **Mesa upstream.** Whether the driver can live in Mesa's tree upstream, or stays a patch set h9 carries against a pinned release.

## Updates

- 2026-12-05: On `gpu-spike`, the driver in `src/gpu/vulkan`, built against native Dawn on the Linux host by `scripts/vulkan-driver.sh` (Implementation steps 1 to 4, and X11 through Mesa's software WSI path). `vulkaninfo` lists it, `vkcube` renders the same as on lavapipe, and `src/gpu/vulkan/test/compute` matches lavapipe. Refinements found on the way:
  - Push constants are WebGPU immediates (`var<immediate>` and `setImmediates`), not a uniform buffer, so they take no bind group. Dawn allows 64 bytes of them where Vulkan's minimum is 128; shaders with more fail at pipeline creation for now.
  - Buffers and textures are made at `vkCreateBuffer` and `vkCreateImage`, not at bind time, since their sizes and usages are known there.
  - Bind group layouts come from Tint's reflection of the pipeline's shaders, not from the descriptor set layouts, since WebGPU's must match what the shaders use.
  - Vulkan's y-down clip space is flipped in the vertex shader by a Tint pass, and a negative-height viewport (`VK_KHR_maintenance1`) uses a second, unflipped variant of the vertex shader.
  - Uniform buffers past WebGPU's 12 per stage become read-only storage buffers in the shader and its layout, so the driver reports 16 uniform buffers and 4 fewer storage buffers.
  - Dawn's Vulkan backend can't share a Vulkan loader with a driver that calls into it, since the loader holds a lock while creating an instance; the host build gives Dawn a loader of its own. In the guest, Dawn is on the host and the question doesn't arise.
- 2026-12-05: ANGLE's needs, from its `getMaxSupportedESVersion`: for OpenGL ES 3.0, two were outside WebGPU. ANGLE needs `VK_EXT_provoking_vertex` with the last vertex provoking, where WebGPU's flat interpolation takes the first. The driver now has it: for pipelines that need it (the last vertex provoking and a fragment shader with flat inputs), a compute pass rewrites the draw's indices so each primitive starts with its provoking vertex, splitting the render pass around it, and triangle fans, which WebGPU lacks, take the same path. Primitive restart in rewritten strips and fans, and indirect draws through them, aren't handled. Transform feedback needs `VK_EXT_transform_feedback`, or `vertexPipelineStoresAndAtomics` for ANGLE's emulation, and WebGPU allows no storage writes from vertex shaders; the driver could run the vertex shader as a compute shader for pipelines that capture. That remains the ES 3.0 blocker. Everything else ANGLE checks for 3.0 holds on Dawn: 13 uniform buffers per stage (with the change above), 120 vertex output components, standard sample locations, independent blending, and its required formats. ES 3.1 also needs `vertexPipelineStoresAndAtomics`, for atomic counters and images in vertex shaders.
- 2026-12-05: First dEQP-VK subset run (`src/gpu/vulkan/test/deqp-subset.py`, 2,587 cases sampled across 17 groups): 307 pass, 266 fail, and 2 crash of the 575 the driver supports (53%), where lavapipe passes all but one of its 1,762. The failures, by cause: 83 in translation (input attachments, arrays of buffers and textures, std140 alignments WGSL's uniform rules reject, integer textures sampled with samplers, and clip distances read in fragment shaders), 65 in occlusion queries, which are still stubs, 118 driver bugs in rendering results, and 2 crashes.
- 2026-12-05: After fixes found by the subset (occlusion queries, partial attachment clears, attributes past their stride, copies with any row pitch and into depth, padded uniform bindings, and others), it passes 424 of the 566 cases the driver supports (75%). Of the 142 left, 82 fail in translation and 59 are driver bugs or WebGPU gaps spread thin; one crashes. Transform feedback, the remaining ES 3.0 blocker, is being built separately.
- 2026-12-05: `VK_EXT_transform_feedback`, one stream and four buffers, in `driver/h9_xfb.c` and `tint/h9_xfb.cpp`. While a capture is active, each direct draw first runs the pipeline's vertex shader as a compute shader: Tint turns the entry point into a function, a generated `h9_xfb_main` pulls the vertex attributes from the vertex buffers bound as storage (every format WebGPU has, unaligned reads included), walks the topology in Vulkan's capture order (strips and fans included), and writes the captured outputs at their `Offset`s, flattened to words. A one-invocation pass then advances the byte counts, kept in a storage buffer so captures resumed from counter buffers continue on the GPU, and a primitive that doesn't fit in every buffer is written to none. The render pass is split around both, as for rewritten indices; the graphics shader has the decorations stripped. Pipelines that discard rasterization draw nothing and still capture. `src/gpu/vulkan/test/xfb` matches lavapipe on lists, strips, lines, points, indexed and instanced draws, push constants, a uniform buffer, resumed captures, and an overflowing buffer. Transform feedback stream queries (`VK_QUERY_TYPE_TRANSFORM_FEEDBACK_STREAM_EXT`, which ANGLE uses for `GL_TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN`) count in the same pass, into a slot per query read back after the submit. Not handled yet: indirect draws during a capture (drawn without capturing), `vkCmdDrawIndirectByteCountEXT`, and copying stream query results with `vkCmdCopyQueryPoolResults`.
- 2026-12-05: Three translation gaps that ANGLE's dEQP-GLES3 runs hit, fixed in Tint, which h9 now patches (`src/gpu/vulkan/tint/tint.patch`, applied by `scripts/vulkan-driver.sh`): flat integer arrays as shader inputs and outputs (Tint's validator dropped the array's interpolation for its elements), varyings packed into one location with `Component` decorations, and `gl_PointSize` written with values other than a constant 1.0 (dropped, since the driver's point size range is 1 to 1). For packed varyings, the reader carries each variable's component in its location, and an h9 pass makes every vertex output and fragment input location a `vec4` of its scalar type, with each variable at its components. That also makes the two stages agree on component counts, which WebGPU requires and Vulkan doesn't. Components in block members and in fragment outputs aren't handled.
- 2026-12-05: ANGLE's Vulkan backend (at 7b4cc5650b13, headless) creates an OpenGL ES 3.1 context on the driver, over native Dawn on lavapipe, once `maxVertexInputAttributes` is capped at the bindings (ANGLE gives each attribute its own). All 1,320 of dEQP-GLES3's transform feedback cases pass through it, and a 1-in-40 sample of all of dEQP-GLES3 (1,122 cases) passes 940 (84%); what fails is mostly translation (arrays of buffers, integer textures sampled with samplers, and uniform layouts) and fragment outputs narrower than their attachments. Capturing for ANGLE took capturing arrays and matrices as the consecutive locations Tint splits them into, `gl_PointSize` (copied to an output of its own for the capture, since WGSL has none), and transform feedback buffers bound by their ranges, since ANGLE suballocates them from one buffer and WebGPU forbids overlapping writable bindings.
- 2026-12-05: `zig build vulkan-driver` cross-compiles `libh9_tint.so` for amd64 and arm64, glibc and musl, from Dawn's source with Zig (`src/gpu/vulkan/build.zig`): the 643 files Dawn's CMake build compiles for it, listed in `tint/sources.txt`, with SPIRV-Tools' generated tables and `tint/tint.patch`. Each is about 5 MB, with libc++ linked in. Mesa and the driver aren't cross-compiled yet.
- 2026-12-05: `zig build vulkan-driver` now cross-compiles the driver too: Mesa at the pin, by Meson with zig cc (`src/gpu/vulkan/mesa-cross.sh`), headless and without libdrm, zlib, zstd, Expat, or LLVM. `mesa.patch` drops DRM from builds of the h9 driver alone with no platforms. Each `libvulkan_h9.so` is about 3 MB stripped, needs only libc, `libwebgpu_h9.so`, and `libh9_tint.so`, found through `$ORIGIN`, and installs its manifest naming `/usr/lib/libvulkan_h9.so`. The amd64 glibc build loads under the host's Vulkan loader and reaches `libwebgpu_h9.so`, which reports no GPU device outside a guest; it hasn't run in a guest yet. WSI (Wayland) for guests is still to come.
- 2026-12-05: The musl guest builds have Wayland WSI, against the libwayland-client of h9wl's Alpine roots, presenting through Mesa's software path over `wl_shm`. In an amd64 guest (sud, `--gpu`, lavapipe under Dawn on the host), vulkaninfo lists the h9 device, and vkcube renders its cube in an h9wl window through `libvulkan_h9.so`. `mesa.patch` now drops DRM from builds of the h9 driver alone without X11.
- 2026-12-05: From ANGLE's dEQP-GLES3 runs: integer textures sampled through a sampler, which WGSL can't do, read the texel the coordinates fall in with `textureLoad` instead (Vulkan filters integer formats only with nearest), clamped to the edge, at the rounded explicit level of detail or level 0; cube maps aren't handled. Fragment outputs are widened to four components, as WebGPU wants at least as many as the attachment and four to blend. Buffer copies at offsets or sizes that aren't multiples of 4 go through the repacking shader instead of being rounded, and copies within one buffer, which WebGPU refuses, go through a staging buffer.
- 2026-12-05: Arrays of uniform and storage buffers, which WebGPU lacks, become a variable per element: element 0 at the array's binding and the rest at bindings past the set's own, which the driver maps back to the descriptors. Indices must be constant, as in OpenGL ES 3.0's uniform blocks. All 288 of the dEQP-VK `binding_model.shader_access` array cases the driver supports pass. Also found: `libh9_tint.so` exported its copy of Tint's symbols, so in the driver's process the unpatched copy in Dawn's library took their place, and the Tint patches had no effect unless Dawn was built with them. It now keeps them to itself. The dEQP-VK subset passes 442 of the 566 cases the driver supports (78%).
- 2026-12-05: More from ANGLE's dEQP-GLES3 runs, which now pass 90% of a 1-in-40 sample. Integer cube textures are read as 2D arrays of six layers per cube: the translated shader picks the face by Vulkan's rules, and the driver binds a 2D-array view of the cube view. Row-major matrices transposed into a type of larger alignment, such as a `mat3x2` into a `mat2x3`, take that alignment. WebGPU has no constant-alpha blend factor: pipelines whose color factors use only the constant's alpha get it in all four of the constant's channels; a blend state using both the constant's color and its alpha in color factors is still wrong. The dEQP-VK subset passes 450 of the 566 cases the driver supports.
- 2026-12-05: Vulkan has a stencil compare mask, write mask, and reference per face, and WebGPU one for both. The driver takes, for each, the front face's, or the back face's where the front's makes no difference (its compare is always or never, its operations keep, or the face is culled), and draws twice, once per face with the other culled, where both faces need different values. ANGLE sets per-face masks this way.
- 2026-12-05: Push constants that WebGPU's immediates can't hold (past its 64 bytes, up to Vulkan's 128, or blocks with arrays, which WGSL doesn't allow as immediates) are a read-only storage buffer in the bind group after the layout's sets, where the layout leaves one free. Each draw's copy goes in its own slot of a buffer per submit, bound with a dynamic offset. Clears of color formats WebGPU can't render to (the snorm formats among them) copy the packed value in instead.
- 2026-12-05: Primitive restart in list topologies (`VK_EXT_primitive_topology_list_restart`, which ANGLE uses for OpenGL ES's restart in every topology), and in the fans and strips that index rewriting turns into lists: one shader invocation walks the indices, assembling primitives anew after each restart index, and the draw is made indirectly with the count it found. Strips with restart disabled still restart at the all-ones index, as WebGPU always does. 56 of the 58 supported dEQP-VK `input_assembly` restart cases pass.
- 2026-12-05: From dEQP-VK's `glsl.texture_functions`, which now passes 1,324 of the 2,487 cases the driver supports, where before 668 passed and the run crashed partway. 1D images, whose WebGPU textures have no levels, layers, or depth form, are 2D textures one texel high, and the translated shader samples their middle row. Array layers are rounded to the nearest, as Vulkan does, instead of truncated. Integer textures sampled implicitly in fragment shaders take the level their derivatives give, clamped to the view's levels. WGSL compares depth only at level 0 or with implicit derivatives, so depth comparisons with an explicit level, gradients, or a bias take level 0 or drop the bias, and `textureQueryLod`, which WGSL lacks, is computed from derivatives, cubes aside. A comparison sampler bound where the shader only queries the image takes a twin without the comparison, and a multisampled image combined with a sampler, for size queries, translates. Still failing: integer textures sampled with wrapping other than clamping to the edge (the shader can't see the sampler's address mode), multisampled arrays, which WebGPU lacks, and the LOD queries' nearest-mipmap rounding.
- 2026-12-05: Integer textures sampled through a sampler, which read texels with `textureLoad`, now apply the sampler's address modes and integer border color in the shader instead of always clamping to the edge. The shader can't see the sampler, so the driver keeps a uniform array per descriptor set at binding 999 with a word per sampler binding (each axis's mode and the border color), written when the set's bind group is made, and the translated shader reads the word for the sampler it uses. dEQP-VK's `glsl.texture_functions` passes 1,845 of the 2,487 cases the driver supports. What's left there is mostly float textures sampled with clamping to the border or mirroring once, which WebGPU lacks, depth comparisons at levels other than 0, and integer textures sampled at an explicit level that varies within a quad, which lavapipe under Dawn gets wrong for some pixels.
- 2026-12-05: The 16-bit packed formats Vulkan requires (`R5G6B5`, `B5G6R5`, `R5G5B5A1`, `B5G5R5A1`, `A1R5G5B5`, `R4G4B4A4`, and `B4G4R4A4`), which WebGPU lacks and ANGLE's OpenGL ES formats need, are RGBA8 textures whose copies to and from buffers convert the texels in a shader. They support sampling, filtering, rendering, and blending, but not linear tiling or storage. Image views apply their component mapping through Dawn's texture component swizzle feature, used for sampling only, since attachments have render views of their own. Clears of attachment layers past the first, by the render pass's load operation or by `vkCmdClearAttachments`, run in passes of their own on each layer, since WebGPU renders to one layer; drawing to several layers is still unsupported. dEQP-VK's `api.image_clearing` attachment clears pass 1,030 of the 1,536 the driver supports, up from 568.
- 2026-12-05: Blits draw for every kind of format: float formats sample the source, integer formats read the texel the destination pixel falls in, depth writes `frag_depth`, and stencil, which WebGPU can't export from a shader, is written a bit a draw through the stencil write mask, after a draw that zeroes it. 3D sources are sampled at each destination slice's depth, and 3D destinations are drawn a slice at a time. Copies of parts of depth and stencil images, which WebGPU copies only whole, draw the same way, copies between formats of one texel size go through a buffer, and depth24 images, whose depth WebGPU won't copy to buffers, are read by a compute shader that writes Vulkan's 24-bit layout. Depth and stencil formats are no longer reported for 3D images, which WebGPU lacks. The dEQP-VK subset passes 482 of the 575 cases the driver supports (84%).
- 2026-12-05: Vertex bindings whose stride or buffer offset isn't a multiple of 4, which Vulkan allows and WebGPU refuses, draw from a copy: before the draw, the render pass is ended, a shader copies the binding's bytes into a buffer at offset 0 with the stride rounded up to 4, and the pass restarts, loading what it drew. The copy lasts until the binding changes or the next render pass begins. The `USCALED` vertex formats are no longer advertised, since nothing translated their shader inputs, so ANGLE converts them itself.
- 2026-12-05: Shader translation now takes switch cases that fall through into the next case, which WGSL can't express: before the reader builds its IR, each branch that falls into a case goes instead to a copy of that case, which falls through again into a copy of the next, and so on. `IsNan` and `IsInf`, which the reader refused because WGSL has no NaNs or infinities, test the bits of 32-bit floats, which pass through WGSL unchanged. Compute shaders' read-only storage buffers are bound read-write, since WebGPU refuses a buffer bound both ways in one dispatch and ANGLE's conversions read one range of a buffer while writing another.
- 2026-12-05: Integer textures sampled with explicit gradients take their level from those gradients, where they took it from the coordinates' own derivatives, which passes 11 more `texture_functions` cases. Those cases still fail in vertex shaders, as integer `textureLod` does, where a level that varies between invocations reads wrong texels; this looks like lavapipe's texel fetch under Dawn rather than the translation, which is the same in both stages.
- 2026-12-05: Depth and stencil formats advertise blits, which now draw, so ANGLE blits them with `vkCmdBlitImage` instead of its fallback shader, which samples a depth view as a float texture, and WebGPU refuses that. A blit of equal sizes copies directly only when it covers both the whole source and the whole destination, since WebGPU copies depth and stencil only by whole subresources.
- 2026-12-05: The driver reports 16 vertex bindings and 16 attributes, which OpenGL ES 3.0 needs, where WebGPU has 8 vertex buffers. A pipeline with more bindings than that draws its last ones from copies: before the draw, a shader interleaves each such binding's elements into one buffer per step mode, at the binding's place in the merged element, and the pipeline's layout reads them from there. The copies last until the bindings, the pipeline, or the render pass change. `test/attribs.c` draws 16 bindings, including one with a stride of 0, one with a stride of 3, and one at the instance rate, the same as lavapipe does.
- 2026-12-05: Chromium in an amd64 Linux guest, on Wayland under h9wl, runs WebGL and WebGL 2 through ANGLE on the driver. The driver now reports Mesa's version as its driver version, where it reported 0.0.1: Chrome's GPU driver bug list took that for an old Mesa and applied `disable_texture_storage`, which turns WebGL 2 off. With `H9VK_DEBUG` set, `vk_error` messages print too. Clears and readback work, but draws read zeros from their vertex buffers: WebGL contexts are robust, so ANGLE binds each vertex buffer through a second `VkBuffer` of the exact size, bound to the same memory, and the driver gives that buffer storage of its own. Buffers that share memory need to share storage.
- 2026-12-05: Buffers bound to one memory share bytes, as Vulkan's do. Each buffer has a WGPUBuffer of its own, so a buffer bound within the range of another, on the same memory and with no usage the other lacks, takes the other's WGPUBuffer and reads and writes it from its offset there. ANGLE's robust contexts, which every WebGL context is, need this: they copy vertices and indices into a large buffer and draw from an exact-size buffer bound over the same bytes, which read zeros before. `test/alias.c` draws that way and matches `provoking.c`'s image. A buffer bound before the one it lies within still has bytes of its own.
- 2026-12-05: Swapchains on Wayland share their images with h9wl through `h9_gpu_buffer_v1`, with no copy. `mesa.patch` gives Mesa's Wayland WSI a buffer path for it, beside `wl_shm` and dmabuf, with a new image type for device-local images and three hooks in `wsi_device` that the driver fills when `libwebgpu_h9` can share: `export_image` replaces a swapchain image's texture, before anything uses it, with one made by gpu-sharing's `export`, whose token goes to `create_buffer`; `end_access` writes `end` at present, after the present's submit, since the queue submits immediately; and `begin_access` writes `begin` when an image h9wl has released is acquired. The CPU wait Mesa makes for software drivers before each present is skipped for these images. Swapchains fall back to `wl_shm` where the compositor lacks the protocol, for formats other than 8-bit BGRA and RGBA, for usages shared textures lack (storage), or with `H9VK_NO_SHARE=1`. sRGB swapchains draw through the shared texture's sRGB view, which h9 now gives every shared texture, and opaque swapchains use the protocol's new `bgrx8unorm` and `rgbx8unorm` formats, so h9wl ignores their alpha. In an amd64 guest on SwiftShader, `vkcube --c 300` takes 4.1 seconds through shared textures and 12.5 through `wl_shm`, and h9wl uploads nothing. `test/wlvk.c` is a Vulkan Wayland client linked to the driver with no loader, built by `zig build vulkan-driver` beside it; two engine cases run it on h9wl, for UNORM and sRGB swapchains, and check its color on the screen and that h9wl uploaded nothing.
