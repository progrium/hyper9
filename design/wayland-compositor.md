---
slug: wayland-compositor
title: Linux windows through a guest Wayland compositor on the GPU device
status: draft
created: 2026-12-05
authors: [progrium]
depends: [gpu-screen, gpu-sharing]
areas: [linux, gfx, build, tests]
branch: [gpu-spike]
---

# Proposal: Linux windows through a guest Wayland compositor on the GPU device

[Sign here once you've reviewed the whole doc and take responsibility for it, by hand, with `zig build design -- sign wayland-compositor`, or with a `/sign wayland-compositor` comment on the PR, as described under Signature in README.md. Agents never sign.]

## Abstract

Graphical Linux programs get windows from `h9wl`, a small Wayland compositor that runs in the guest, with Xwayland for X11 programs. It renders with WebGPU over `#G` and shows its output in the `--gfx` window through scanout ([gpu-screen](gpu-screen.md)), so it composites on the host's GPU and its frames never pass through guest memory. Programs that draw on the CPU hand it `wl_shm` buffers, whose damaged rows it uploads; programs that render with WebGPU hand it shared textures ([gpu-sharing](gpu-sharing.md)) through a small protocol, `h9_gpu_buffer_v1`, with no copy. Input comes from `/dev/mouse` and `/dev/kbd`, and the clipboard is `/dev/snarf`.

## Background

- **Linux programs have no display.** A Linux root in h9 has no X or Wayland server, and h9 has no DRM, framebuffer, or input devices in the Linux view. [wine-draw](wine-draw.md) gives Wine a display driver over devdraw, but other toolkits (GTK, Qt, SDL, and so on) need X11 or Wayland.
- **What gpu-screen gives a compositor.** A `#G` connection can claim the window, render into a ring of textures, and present them with damage, and it reads input from the window's Plan 9 files.
- **How Linux programs draw.** Most Wayland clients draw on the CPU into `wl_shm` buffers, shared memory between two processes, which h9 supports with `MAP_SHARED` and memfds. GPU clients use EGL or Vulkan, which without a GPU driver in the root fall back to Mesa's llvmpipe and lavapipe, which present through `wl_shm` too.

## Proposal

### h9wl

A compositor written in C on `libwayland-server`, with its renderer on `webgpu.h` through [gpu-device](gpu-device.md)'s `libwebgpu_h9.so`. It's built by `zig build h9wl` and shipped in the same kind of archive as the GPU client, a layer for Linux roots. At startup it opens a `#G` connection, claims scanout, makes its ring, and listens on `$XDG_RUNTIME_DIR/wayland-0`. It starts Xwayland on demand, when an X11 client connects to `:0`.

It offers `wl_compositor`, `wl_subcompositor`, `wl_shm`, `wl_seat`, `wl_output`, `wl_data_device_manager`, `xdg_wm_base`, `xdg-decoration` (server-side decorations), `wp_viewporter`, `wp_presentation`, and `h9_gpu_buffer_v1`. Each frame it composites the surfaces that changed into the next ring texture, with a render pass, and presents it with the damage. `wl_output`'s mode and scale follow scanout's `size` events, and `wl_surface.frame` callbacks and `wp_presentation` feedback follow its `frame` events.

Windows float, with a title bar each, and the pointer focuses the window it clicks, as rio does. A Linux program run under rio sees h9wl only when h9wl holds the window, so in practice a machine runs h9wl or rio, not both.

### `wl_shm` clients

h9wl keeps a texture per surface. On commit, it uploads the damaged rows of the client's buffer with `queue.writeTexture`, which Dawn Wire carries in the command stream: one copy through a `#G` write, proportional to damage, and the buffer is released at once. A blinking cursor costs a few kilobytes; a full 1080p frame from a software-rendered video, about 8 MB, is the worst case.

### WebGPU clients: `h9_gpu_buffer_v1`

A guest program rendering with WebGPU exports its texture with [gpu-sharing](gpu-sharing.md) and makes a `wl_buffer` from the token with `h9_gpu_buffer_v1.create_buffer(token, width, height, format)`. Before committing a buffer it writes `end` for it; h9wl imports the token once, writes `begin` before compositing it, and `end` before sending `wl_buffer.release`, after which the client writes `begin` and draws again. The protocol's XML ships with the client library, for toolkits and programs to use.

### Input and the clipboard

h9wl reads `/9/dev/mouse` and `/9/dev/kbd` and delivers them through `wl_seat`: absolute pointer motion, buttons, scroll from buttons 4 and 5, and keys through xkbcommon with a US keymap, each of `kbd`'s runes mapped to the key that types it on that layout, as [wine-draw](wine-draw.md)'s driver does. `/9/dev/snarf` is the clipboard, offered as `text/plain;charset=utf-8` and read on selection changes. The cursor is the host's, through `/9/dev/cursor`, for the shapes Plan 9's cursor format can hold.

### Vulkan and OpenGL programs

They run on Mesa's llvmpipe and lavapipe, which present through `wl_shm`. A Vulkan or GL driver over `#G` would let them render on the host's GPU, but WebGPU isn't a superset of either, and no such driver exists in usable form; it would be its own proposal.

## Rationale

- **A compositor in the guest rather than in h9.** Wayland is a Linux protocol between Linux processes, over a Unix socket and shared memory that h9 already serves. Keeping it in the guest keeps h9's boundary at `#G`, and the compositor can be replaced by another one that speaks the same files.
- **A small compositor rather than wlroots or Weston.** Both render through EGL or Vulkan on a DRM device. h9wl renders through `webgpu.h`, which neither has a backend for, and needs only the protocols above.
- **Wine.** It can keep `winedraw.drv` on devdraw ([wine-draw](wine-draw.md)), or run as a Wayland client through `winewayland.drv`; that's for wine-draw to decide, and both can exist.

## Compatibility

Nothing in h9 changes: h9wl is a guest program on [gpu-screen](gpu-screen.md) and [gpu-sharing](gpu-sharing.md). The build gains `zig build h9wl` and its archive.

## Security

None beyond its dependencies: h9wl is an ordinary guest program, and reaches only what `--gfx` and `--gpu` already grant the machine.

## Done criteria

- [x] Integration: "a wl_shm client's window shows in the headless screen through h9wl".
- [x] Integration: "an X11 program's window shows through Xwayland".
- [x] Integration: "Xwayland's root follows the screen when it resizes".
- [x] Integration: "a WebGPU client's frames reach h9wl through h9_gpu_buffer_v1, with no upload".
- [x] Integration: "a key and a click injected by the headless hooks reach a Wayland client".
- [x] Integration: "the clipboard passes between a Wayland client and /dev/snarf".
- [ ] By hand: a GTK 4 program and an SDL game on llvmpipe in the window on macOS, Windows, and Linux.

## Implementation

1. h9wl's core: the globals, `wl_shm` uploads, scanout, and the frame loop.
2. Input, the cursor, and the clipboard.
3. Xwayland.
4. `h9_gpu_buffer_v1`.
5. `zig build h9wl`, its archive, and the cases.

## Open issues

- **The language.** C on libwayland-server is the default; Zig, as the rest of h9 is, needs bindings for libwayland-server and the protocols.
- **Window management.** Floating windows with server-side decorations is the minimum. Whether h9wl should follow rio's look and mouse chords, or a desktop's.
- **Running h9wl automatically**, from a plan line or a flag, when a Linux program asks for a display.

## Updates

- 2026-12-05: On `gpu-spike`, h9wl's core, input, clipboard, and Xwayland are in `src/h9wl/`, built by `zig build h9wl` against a pinned Alpine root from `scripts/fetch.sh gui`. The four checked cases are engine cases in `tests/engines.zig`, run by `zig build present` on a `-Dgpu=dawn` build, since only the in-process headless hooks can read the screen and inject input; they pass on SwiftShader. Xwayland runs rootful and fullscreen with `-shm` (the root has no GL driver), not rootless, so h9wl needs no X11 window manager. Running h9wl in h9 needed the Linux fixes from the desktop-gaps work (`recvmsg` with `MSG_DONTWAIT` on a blocking socket, `mremap` of shared file mappings). `h9_gpu_buffer_v1` and the archive aren't built yet.
- 2026-12-05: `h9_gpu_buffer_v1` is built (`src/h9wl/gpubuf.c`, the XML in `src/h9wl/protocol/`), with the `wlgpu` client and its engine case, which passes on SwiftShader (lavapipe exports no semaphores). `zig build h9wl` also makes the layer, `zig-out/h9wl/h9wl-amd64-musl.tar.gz`. By hand, in h9 on Linux with Mesa's llvmpipe in the guest and h9wl offscreen: GTK 4's `gtk4-demo` and the SDL 2 game `lbreakouthd` render. The window runs on macOS and Windows are still to do; on an Intel Mac, the four first cases pass on Metal's headless screen.
- 2026-12-05: h9wl builds for arm64 musl too, against `gui-arm64` (`GUI_ARM64_PKGS`, the same packages from v3.22's aarch64 indexes), and its cases run arm64 on the hypervisor on arm64 hosts. On an M4 Mac (HVF, Metal), `zig build present -Dgpu=dawn` passes 19 cases, with the `h9_gpu_buffer_v1` case skipped, since macOS has no texture sharing (IOSurface) yet.
- 2026-12-05: In a real window on an M4 Mac (`h9 --gfx --gpu`, arm64 on HVF), h9wl shows wlfill's window and an xterm on Xwayland's black root. Resizing h9's window made h9wl re-send `wl_output`'s name, which Xwayland refuses ("An output named 'h9' already exists"), and fullscreen and maximized windows weren't told the new size. Now the name and description go out once, on bind, and those windows get a `configure` with the new size. Xwayland acks it but keeps its root at the size `-geometry` gave it at start, so the X root doesn't follow a resize yet. The root also covers Wayland windows opened before it, since it is a fullscreen toplevel that opens last.
- 2026-12-05: Chromium 142 (Alpine's package) runs under h9wl on the headless screen with `--ozone-platform=wayland --no-sandbox`, compositing on the CPU through `wl_shm` (its GPU process finds no GL or Vulkan and exits), on sud with SwiftShader. Its UI, pages, and JavaScript render; clicks, typing, the cursor's shapes, and its menus work through `/9/dev/mousein` and `/9/dev/kbdin`. Chromium draws its own frame, so h9wl now honors `xdg-decoration`'s client-side mode, which it used to override with its title bar, and implements `xdg_toplevel.resize` (an interactive resize from the frame's edges) and the positioner's constraint adjustments (flip, slide, and resize), so its menus stay on the screen. On the headless screen, `/dev/screen` now reads the presenter's last frame ([gpu-screen](gpu-screen.md)), which is how a script in the guest takes a screenshot of h9wl. The engine cases "a client that draws its own frame gets no title bar from h9wl", "an interactive resize from a client's frame resizes its window", and "/dev/screen in the machine shows h9wl's frames on the headless screen" cover them, with wlfill's new `-csd` and `-resize`.
- 2026-12-05: Xwayland's root now follows a resize. A `-fullscreen` root keeps its first size and Xwayland only scales it to the output, so h9wl starts Xwayland rootful without it, and treats Xwayland's toplevel as the desktop: fullscreen, and kept under the Wayland windows (so it no longer covers windows opened before it). A windowed root takes the size of each `configure`, and `output_resized` sends one, so the X screen grows and shrinks with h9's window and X11 programs see the new size through RandR. The headless screen gains a test hook, `h9.gfx.headless.resize`, which resizes it as a window's corner would, and the engine case "Xwayland's root follows the screen when it resizes" uses it: an xterm placed past the 1024x768 root's corner shows once the screen grows to 1600x1000. It passes on SwiftShader and fails on the old h9wl.
- 2026-12-05: Chromium 142 runs under h9wl in a real window on an M4 Mac (`h9 --engine hvf --gfx --gpu`, arm64 Alpine on HVF, Metal), from a root of `gui-arm64` with Alpine v3.22's aarch64 `chromium`, Mesa, and fonts unpacked over it. A local page and Wikipedia over the network render; clicks, typing in the address bar and in a page's field, a `<select>`'s popup, the context menu, the app menu, Chromium's maximize, scrolling, and moving and resizing h9's window all work, at scale 1 and on a 2x display mode. Three things broke and are fixed. Clicks whose button was up again before AppKit handed the view the press (a trackpad's tap, Screen Sharing's clicks) were lost, since drawterm's Cocoa view reads the buttons held then (`[NSEvent pressedMouseButtons]`), not the event's: `src/host/gfx-cocoa.m` now keeps the buttons from the events in a local event monitor, and the window's pointer events take those. Cocoa's and Win32's wheels press 8 or 16 and never release it, so steps the same way after the first were lost: `src/kern/input.c` releases each step right after it (the integration case "each scroll step is released after it, so steps the same way each count"). And on a scale-2 output Chromium attaches buffers twice its window's size at scale 1, with a viewport's destination the window's size, and damages the window in surface coordinates; h9wl scaled that damage by the buffer's scale alone, so only the buffer's top-left quarter was uploaded. Surface damage now goes through the viewport's source and destination too (the engine case "damage in a window's coordinates covers a buffer scaled by a viewport", with wlfill's new `-vp`). Chromium's GPU process still finds no GL or Vulkan and exits, so it composites on the CPU.
- 2026-12-05: `h9_gpu_buffer_v1` is at version 2, which adds the formats `bgrx8unorm` and `rgbx8unorm`: the same textures, with alpha ignored, for clients whose buffers are opaque, as `wl_shm`'s XRGB formats are. The guest Vulkan driver's swapchains use them ([vulkan-driver](vulkan-driver.md)).
