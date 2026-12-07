---
slug: gpu-dmabuf
title: A render node and dmabufs for Linux guests over the GPU device
status: draft
created: 2026-12-05
authors: [progrium]
depends: [gpu-device, gpu-sharing, vulkan-driver, wayland-compositor]
areas: [linux, kern, gfx, sandbox]
branch: [claude/project-thread-bz57zh]
---

# Proposal: A render node and dmabufs for Linux guests over the GPU device

[Sign here once you've reviewed the whole doc and take responsibility for it, by hand, with `zig build design -- sign gpu-dmabuf`, or with a `/sign gpu-dmabuf` comment on the PR, as described under Signature in README.md. Agents never sign.]

## Abstract

With `--gpu`, a Linux guest gets `/dev/dri/renderD128`, a render node whose buffers are [gpu-sharing](gpu-sharing.md)'s shared textures, and whose PRIME fds are dmabufs that pass between processes like any fd. A GBM backend, `h9_gbm.so`, allocates through it; the Vulkan driver ([vulkan-driver](vulkan-driver.md)) imports and exports dmabufs; and h9wl ([wayland-compositor](wayland-compositor.md)) takes them through `zwp_linux_dmabuf_v1`. Then a program that presents the way Linux desktops do, through GBM and dmabufs, shows its frames in the window with no copy: Chrome and Electron, which can't composite on the GPU in a guest without it, and also Vulkan programs presenting on Wayland through Mesa's WSI.

## Background

- **Chrome on Wayland needs GBM.** Chrome's GPU process has no Wayland connection. It draws its window into buffers it allocates from a GBM device (`GbmSurfacelessWayland`), and sends their dmabufs to the browser process, which attaches them through `zwp_linux_dmabuf_v1`. Without a render node it has no surface for the window, so it composites on the CPU and uses the GPU only for WebGL. Moving the GPU into the browser process (`--in-process-gpu`) doesn't help with Chrome 142: it doesn't give ANGLE's Vulkan display a native platform type, and ANGLE makes an offscreen display that can't make a window surface.
- **Chrome on X11 copies.** Through Xwayland, Chrome composites on the GPU over the Vulkan driver's X11 WSI (vulkan-driver's Updates), but each frame is read back from the GPU and put with `xcb_put_image`, then uploaded again by h9wl.
- **How Linux programs find the GPU.** libdrm's `drmGetDevices2` lists the character devices in `/dev/dri` with DRM's major (226), and describes each from `/sys/dev/char/226:N/device` (its `drm` directory, its `subsystem` link, which names the bus, and its `uevent`). Chrome picks the first render node that isn't `vgem`, or the one `--render-node-override` names, and opens it. `drmGetVersion` (`DRM_IOCTL_VERSION`) names the driver.
- **GBM backends.** Mesa's `libgbm` loads a backend by the driver's name: `<name>_gbm.so` from `$GBM_BACKENDS_PATH` (by default `/usr/lib/gbm`), else its own `dri` backend, which needs a Mesa GL driver for the device. NVIDIA's driver ships `nvidia-drm_gbm.so` this way. A backend implements `gbm_backend_abi.h`: devices, buffer objects with formats and modifiers, their fds, and optional CPU maps.
- **What a dmabuf is to its users.** A file descriptor that names a buffer: it passes over Unix sockets (`SCM_RIGHTS`), is imported by drivers with `VK_EXT_external_memory_dma_buf` and `EGL_EXT_image_dma_buf_import`, and carries implicit synchronization, which `DMA_BUF_IOCTL_EXPORT_SYNC_FILE` and `DMA_BUF_IOCTL_IMPORT_SYNC_FILE` turn into explicit fences. Its layout is a format (a DRM fourcc) and a modifier (`DRM_FORMAT_MOD_LINEAR`, or a vendor's tiling).
- **What h9 has.** [gpu-sharing](gpu-sharing.md) makes textures in host-shareable memory, names them with tokens a connection of the same machine can import, and hands access between connections with `begin` and `end` on the host's fences. The Linux layer serves `/dev` and `/sys` itself, and its fds already pass over Unix sockets.

## Proposal

### The render node

With `--gpu`, the Linux view's `/dev` has `dri/renderD128`, a character device (226,128) served by `#G`. Its ioctls:

| ioctl | Does |
| --- | --- |
| `DRM_IOCTL_VERSION` | Names the driver `h9`, with the version of the wire protocol |
| `DRM_IOCTL_GET_CAP` | `DRM_CAP_PRIME` (import and export), and `DRM_CAP_ADDFB2_MODIFIERS`; everything else is 0 |
| `DRM_IOCTL_H9_CREATE` | Makes a buffer: width, height, DRM format, and modifier. h9 allocates a shared texture as gpu-sharing's `export` does, but in h9's own name rather than on a connection's device, and returns a GEM handle, its stride, and its size |
| `DRM_IOCTL_PRIME_HANDLE_TO_FD` | Gives a dmabuf fd for a handle |
| `DRM_IOCTL_PRIME_FD_TO_HANDLE` | Gives the handle for a dmabuf fd, made by this machine |
| `DRM_IOCTL_GEM_CLOSE` | Releases a handle |
| `DRM_IOCTL_H9_TOKEN` | Gives a handle's gpu-sharing token, so a `#G` connection can `import` it |

Other DRM ioctls fail with `EINVAL`, as an unknown one does on Linux. `/sys/dev/char/226:128/device` describes it as a platform device (`subsystem` naming `platform`, and a `uevent` with `DRIVER=h9` and `OF_FULLNAME=/h9-gpu`), with a `drm` directory listing `renderD128`, so `drmGetDevices2` finds it. There's no primary node (`card0`): the guest has no display to set modes on.

### Dmabufs

A dmabuf fd is a file of its own in the Linux layer, which holds a reference to the shared texture: it dups, passes over Unix sockets, and is closed like any fd, and the memory is freed when the last fd, handle, and importing connection are gone. `fstat` gives a size, and `lseek(SEEK_END)` the same, as drivers use to check an import. `mmap` maps a copy: h9 reads the texture into guest memory at the map, and writes it back when it's unmapped or `DMA_BUF_IOCTL_SYNC` ends a write, which is slow but correct, for programs that touch pixels with the CPU (GBM's `gbm_bo_map`, and Chrome's shared images for video and canvas). `DMA_BUF_IOCTL_EXPORT_SYNC_FILE` gives a sync file that's already signaled, and `DMA_BUF_IOCTL_IMPORT_SYNC_FILE` accepts one and does nothing, since the handover below orders access. Chrome's browser process imports a sync file into each buffer it attaches, every frame.

A sync file is a file of its own too, which polls readable once signaled and answers `SYNC_IOC_FILE_INFO` (Chrome checks each one it's given with it) and `SYNC_IOC_MERGE`. The Vulkan driver finishes each submit before `vkQueueSubmit` returns, so every sync file h9 gives is already signaled; one that waits on the GPU comes with a driver that submits without waiting.

Formats are `DRM_FORMAT_ARGB8888`, `XRGB8888`, `ABGR8888`, and `XBGR8888` (the `bgra8unorm` and `rgba8unorm` textures gpu-sharing makes), with one modifier, `DRM_FORMAT_MOD_LINEAR`. The layout is a fiction kept for the APIs: the texture lives on the host in whatever layout its GPU wants, and only `mmap` sees the linear one.

### Access

A dmabuf has gpu-sharing's single holder. Each user ends its access when it hands the buffer on and begins it when it takes it back, and a `begin` waits on the GPU, behind the holder's `end`, instead of failing with "in use" (this changes gpu-sharing's `begin`). So a handover needs no CPU wait and no fence in the guest, and whatever order the processes' writes reach h9 in, the work runs in the order the buffer was handed over.

- **The Vulkan driver** ends access when it releases an image to `VK_QUEUE_FAMILY_FOREIGN_EXT` or `VK_QUEUE_FAMILY_EXTERNAL`, and begins it when it acquires one back, which is what Vulkan programs do around a dmabuf (ANGLE does, for Chrome's buffers). An image imported without those barriers is begun at its first use in a submit and ended at the end of that submit.
- **h9wl** begins access when it composites a committed buffer and ends it before `wl_buffer.release`, as for `h9_gpu_buffer_v1`.
- **The CPU** begins and ends access around an `mmap`'s read and write-back.

### The GBM backend

`h9_gbm.so`, installed in `/usr/lib/gbm`, so `libgbm` loads it for a device named `h9`. It implements devices, buffer objects (with and without modifiers, for scanout, rendering, and linear use), `gbm_bo_get_fd`, `gbm_bo_import` of dmabufs, and `gbm_bo_map` over the dmabuf's `mmap`. Surfaces (`gbm_surface`) aren't needed by Chrome, which manages its own buffers, and are left out. It's built with the Vulkan driver, for amd64 and arm64 against glibc and musl, and shipped in the same layer.

### The Vulkan driver

The driver adds `VK_KHR_external_memory_fd` and `VK_EXT_external_memory_dma_buf` for images and buffers, `VK_EXT_image_drm_format_modifier` with the linear modifier, `VK_EXT_queue_family_foreign`, and `VK_KHR_external_semaphore_fd` and `VK_KHR_external_fence_fd` with sync files (`SYNC_FD`), which it exports signaled and waits on at import. Importing a dmabuf asks the render node for its token and imports it on the driver's `#G` connection; exporting allocates through the render node. With these, Mesa's Wayland WSI takes its dmabuf path, and Vulkan programs present to h9wl through `zwp_linux_dmabuf_v1` with no copy. ANGLE's dmabuf import, which Chrome's GPU process uses for its window's buffers, needs the same extensions for `EGL_EXT_image_dma_buf_import`, and the sync-file ones for `EGL_ANDROID_native_fence_sync`: on ANGLE's Vulkan backend, Chrome takes buffers that both GL and the compositor use only with GPU fences, and without them it finds no way to make its window's buffers and falls back to the CPU.

### h9wl

h9wl offers `zwp_linux_dmabuf_v1` (version 4, with feedback naming the render node as its main device, and the formats above; Chrome needs only version 3's format and modifier events), imports each dmabuf's token on its own connection once, and composites the texture as it does an `h9_gpu_buffer_v1` buffer. `h9_gpu_buffer_v1` stays, for WebGPU programs, which have no render node to allocate from.

## Rationale

- **A render node rather than Chrome speaking `h9_gpu_buffer_v1`.** Chrome, Electron, GTK, and every Vulkan WSI already present through GBM and dmabufs, and none of them can be taught another protocol without rebuilding them. A render node is the one interface they all use, so one implementation gives all of them zero copy.
- **Our own GBM backend rather than Mesa's `dri` one.** The `dri` backend needs a Mesa GL driver for the device. Zink over the Vulkan driver would be one, but it needs much of Vulkan that WebGPU can't express, and the backend needs only to allocate and pass fds, which is a few hundred lines.
- **h9 allocates, not the driver.** Buffers outlive the process and the `#G` connection that made them (Chrome's GPU process allocates them, and its browser process and h9wl use them), so they belong to the machine, as gpu-sharing's memory does.
- **A waiting `begin` rather than explicit fences in the guest.** Chrome and Mesa's WSI can use explicit sync (`linux-drm-syncobj-v1`), but all of them fall back to implicit sync, and gpu-sharing already orders access on the host's GPU. Syncobjs can come later if a program needs them. Chrome does insist on sync files existing, as GPU fences between GL and its compositor, so they exist, but signaled, which is true of them while the driver finishes each submit before returning.
- **Only linear modifiers.** The modifier describes memory the guest never sees except through `mmap`. Advertising one keeps every consumer's checks simple; the host is free to tile.
- **Virtio-gpu and Venus.** They give a guest kernel a real DRM device over shared memory, which h9's guests don't have, and pass the host's Vulkan through unfiltered (see vulkan-driver's Rationale).

## Compatibility

With `--gpu`, the Linux view gains `/dev/dri/renderD128` and its `/sys` entries; without it, nothing changes. Programs that look for a render node now find one: Mesa's own GL and Vulkan loaders find no driver named `h9` and fall back to llvmpipe and lavapipe as they do without one, and Chrome takes its GBM path. The Vulkan driver's layer gains `h9_gbm.so`. `third_party/` is unchanged.

## Security

The render node is reachable only from a machine with `--gpu`, and allocates only what gpu-sharing's `export` can, counted against `--gpu-memory`. A dmabuf fd is a capability to the texture, like a token, and moves only between the machine's processes; `PRIME_FD_TO_HANDLE` and `H9_TOKEN` refuse fds and handles another machine made. `mmap`'s copies are guest memory, counted against `--memory`.

## Done criteria

- [ ] Integration: "drmGetDevices2 finds the h9 render node, and drmGetVersion names it h9".
- [ ] Integration: "a dmabuf created by one process and passed over a Unix socket imports in another, and shows the first one's color".
- [ ] Integration: "a GBM buffer mapped with gbm_bo_map reads back what the GPU drew".
- [ ] Integration: "a dmabuf's memory outlives the process that made it while another process holds its fd".
- [ ] Integration: "vkcube presents to h9wl through zwp_linux_dmabuf_v1, with no upload".
- [ ] By hand: Chromium on Wayland under h9wl, with `--use-angle=vulkan`, shows "Compositing: Hardware accelerated" in `chrome://gpu`, and its frames reach h9wl as dmabufs.
- [ ] By hand on macOS and Windows: the same, in the window.

## Implementation

1. gpu-sharing's waiting `begin`, and allocation in h9's own name.
2. The render node, its ioctls, its `/sys` entries, and dmabuf fds with `mmap`.
3. `h9_gbm.so`.
4. The Vulkan driver's external memory and modifier extensions, and the foreign-queue handover.
5. `zwp_linux_dmabuf_v1` in h9wl.
6. Chromium on Wayland.

## Open issues

- **What else Chrome asks of the node without `--render-node-override`.** The spike passed it, so `drmGetDevices2` and the `/sys` entries are untried; so is `DRM_IOCTL_GET_CAP`, which the spike's stand-in node (`/dev/null`) failed with no harm, so Chrome works without syncobjs.
- **Formats beyond RGBA.** Video decode and camera capture want NV12 and P010, which gpu-sharing can't make yet.
- **Xwayland.** Its zero-copy path for X11 programs (DRI3 with glamor) needs a GL driver on the node, which this doesn't give. X11 programs keep copying.
- **The CPU path's cost.** How often Chrome maps its buffers with the CPU, and whether a copy at each map is fast enough. Chrome mapped none in the spike (its window, a CSS animation, the new tab page, and `chrome://gpu`); video and canvas are where it would.
- **Frame rate on a real GPU.** The spike ran on SwiftShader, where Chrome's CPU compositing beats any GPU path; the numbers that matter are on a host GPU.

## Updates

- 2026-12-05: A spike of the whole path, with stand-ins for the parts of the Linux layer (patch in the project files, `gpu-spike/dmabuf`). A "dmabuf" was a memfd whose first bytes name a gpu-sharing token; the render node was `/dev/null` (libgbm takes only a character device) named with `--render-node-override`, with an `LD_PRELOAD` shim answering `drmGetVersion`; `h9_gbm.so` made buffers by gpu-sharing's `export` on its own `#G` connection; the driver imported them and exported signaled sync files; and h9wl took them through `zwp_linux_dmabuf_v1` version 3. Chromium 142 on Wayland under h9wl, on SwiftShader, then showed "Compositing: Hardware accelerated" (with rasterization, canvas, and WebGL) in `chrome://gpu`, and its window's frames reached h9wl as dmabufs and were shown with no copy. A CSS animation ran at 33 frames a second, against 4 over X11 through Xwayland, which copies each frame; Chrome's CPU compositing on Wayland ran it at 67, as SwiftShader is itself the CPU. What it found, now in the proposal:
  - Chrome exits at startup if `drmGetVersion` fails on the node, so `DRM_IOCTL_VERSION` is needed even with `--render-node-override`.
  - On ANGLE's Vulkan backend, Chrome makes its window's buffers only with `EGL_EXT_image_dma_buf_import` and `EGL_ANDROID_native_fence_sync`, so the driver needs sync-file semaphores and fences as well as the dmabuf extensions. Without the fences it finds no backing for them, its GPU process crashes, and it falls back to software.
  - Chrome's browser process runs `DMA_BUF_IOCTL_IMPORT_SYNC_FILE` on each buffer and `SYNC_IOC_FILE_INFO` on each sync file every frame. On the stand-ins both fail, which it logs and survives.
  - Chrome destroys buffers it has handed to the compositor before the compositor imports them (its menus' first buffers), so a buffer's memory has to live while any fd does, as proposed, not while its maker's texture does. The spike kept the last few destroyed buffers alive to get by.
  - The driver can't begin every imported image at each submit, as the spike first did: one the compositor is showing then waits for the compositor, and Chrome stalls for seconds a frame. It has to begin only what a submit uses, as proposed; the spike skipped images another connection held.
  - Chrome asks GBM for `ABGR8888` buffers with the linear modifier, for scanout, at its window's size, at the largest display size (1280 by 1024 here), and 1 by 1, and never calls `gbm_bo_map` or makes a `gbm_surface`.
  - Some of ANGLE's shaders fail in the driver's translation (`fwidth` in non-uniform control flow, which WGSL rejects), as they do over X11, a driver issue apart from this.
