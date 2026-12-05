---
slug: gpu-screen
title: The window presented on the GPU, and scanout from the GPU device
status: draft
created: 2026-12-05
authors: [progrium]
depends: [gpu-device]
areas: [kern, gfx, build, linux]
branch: [gpu-spike]
---

# Proposal: The window presented on the GPU, and scanout from the GPU device

[Sign here once you've reviewed the whole doc and take responsibility for it, by hand, with `zig build design -- sign gpu-screen`, or with a `/sign gpu-screen` comment on the PR, as described under Signature in README.md. Agents never sign.]

## Abstract

In a build with the GPU device ([gpu-device](gpu-device.md)), the `--gfx` window is presented through Dawn. devdraw still draws the screen with memdraw on the CPU, but a flush uploads the damaged rows into a texture on h9's own Dawn device, and a Dawn surface on the backend's window presents it, in place of each backend's own drawing code. A `#G` connection can then take the window over: it claims **scanout**, renders into a ring of textures h9 makes for it, and presents them with damage, and the window shows them instead of devdraw's screen until it lets go. Input keeps coming from `/dev/mouse` and `/dev/kbd`. This is the display a guest compositor needs ([wayland-compositor](wayland-compositor.md)), with no copy through guest memory, and the presented frame is the capture source a later telecons proposal shares remotely.

## Background

- **How the window is drawn today.** devdraw composites into `gscreen`, a memimage in host memory, and calls `flushmemscreen(r)` with what changed. `src/kern/gfx.c` wraps drawterm's screen interface (`h9_gui_*` for the window backend, `h9_hl_*` for the headless screen) and forwards the flush, and each backend copies the rectangle to its window its own way: Cocoa through a `CAMetalLayer`, X11 through `XPutImage` or shared memory, Win32 through GDI, and the web host through a canvas ([browser-gfx](epoch-0/browser-gfx.md)). The backends also own the window, its input, the cursor, and the clipboard. `src/host/gfx-gui.h` renames their side of the interface so the vendored files compile unmodified.
- **The headless screen** ([headless-screen](epoch-0/headless-screen.md)) is the same interface over memory, and `src/gfx.zig`'s `headless` hooks inject input and read the pixels back, which is how the gfx cases run in CI.
- **One screen per process.** A machine with `--gfx` claims it, and every other machine has `#i`, `#m`, and `#b` masked.
- **`#G` has no way to show anything.** [gpu-device](gpu-device.md) gives each connection its own Dawn device, and a connection's textures can only be read back through `MapAsync`.
- **WebGPU surfaces.** A `WGPUSurface` is made from a native window (a `CAMetalLayer`, an HWND, an X11 window, or a Wayland surface), configured with one device at a time, and can be unconfigured and configured again with another. `GetCurrentTexture` gives the texture to draw this frame into, and `Present` shows it.
- **Dawn Wire's reserve and inject.** A client reserves a texture handle on its device with `ReserveTexture`, and the server puts a texture it made itself behind that handle with `InjectTexture`. Chrome hands canvases and video frames across this way.

## Proposal

### The presenter

With `-Dgpu=dawn`, `src/kern/gfx.c`'s flush goes to the presenter, `src/gpu/present.zig`, instead of the backend's flush, for the window and for the headless screen alike. The presenter has a Dawn device of its own, the screen device, on the same adapter `#G` uses, and:

- **The screen texture.** A `bgra8unorm` texture the size of `gscreen` (drawterm's screens are `XRGB32`, the same bytes), recreated when the screen is resized.
- **Flushes.** `flushmemscreen(r)` adds `r` to the pending damage. The presenter's kproc takes the damage once per frame, uploads those rows with `queue.writeTexture` (one copy, proportional to what changed), and draws the screen texture to the surface's current texture with a blit pass, then presents. A flush never waits on the GPU, and several flushes in one frame are one upload.
- **The surface.** The window backends keep their windows, input, cursors, and clipboards, and hand the presenter their native window: on macOS a `CAMetalLayer` that `src/host/gfx-cocoa.m` adds over drawterm's own layer, found through AppKit's window list; on X11 and Win32 the window from the backend's globals. The vendored backends don't change. Their own flush isn't called.
- **The headless screen.** There's no surface: the presenter draws into an offscreen texture of the headless size, and `gfx.headless.pixels` reads it back, so the cases below run anywhere Dawn runs, including CI's lavapipe.
- **Fallback.** If Dawn has no adapter when the screen opens, the presenter isn't used and the backend's own flush is, as in a build without `-Dgpu`. `--check` says which.

The web host is unchanged: its canvas keeps the browser-gfx path, and scanout isn't offered there.

### Frames

Whatever the window shows, the presenter handles it as a **frame**: a texture, the damage since the last frame, a capture time, and a sequence number. devdraw's frames are the screen texture; a scanout client's are its ring's. The presenter passes each frame to its sinks, in order, on the queue that rendered it. The window's surface is the only sink in this proposal. A later telecons proposal adds a second, the host encoder for `--share`, without changing anything a guest sees; that's why every frame has damage, a capture time, and a sequence number, the fields telecons's frame descriptors carry, and why the textures a frame names are made by h9 (below), so h9 can allocate them as host-shareable memory (an IOSurface, a D3D12 shared handle, or a dmabuf) when an encoder needs to import them.

### Scanout

A `#G` connection takes the window with three `ctl` commands and a new file, `N/scanout`:

| Command or file | Does |
| --- | --- |
| open `N/scanout` | Claims scanout for the connection. It fails with "screen in use" when another connection holds it, and "no screen" when the machine has no `--gfx`. One open at a time; closing it, or ending the connection, lets the screen go back to devdraw |
| `ring K FORMAT DEVICE GEN` | With scanout claimed, makes K textures (2 to 4) at the screen's current size in pixels, in `bgra8unorm` or `rgba8unorm`, on the client's device whose wire handle is DEVICE GEN (a connection can have several devices, and Dawn Wire injects a texture against a device's handle), usable as render attachments, copy sources, and textures to sample |
| `slot I ID GEN` | Injects ring texture I behind the handle the client reserved for it with `ReserveTexture` |
| `present I [X0 Y0 X1 Y1]...` | Shows ring texture I, with the damaged rectangles, all of it if none are given |
| read `N/scanout` | Events, a line each: `size W H SCALE` when the claim starts and when the window is resized; `frame SEQ NS` after each present reaches the screen, for pacing; `lost` when the screen is taken away (the window closed) |

Ring textures are made on the connection's own device, so the client renders into them like any texture. A `present` goes through the connection's ordered stream ([gpu-device](gpu-device.md)): the connection's kproc runs it after every wire frame written before it, so the rendering it shows has been submitted on the same queue, and no fence is needed. For the present, the kproc configures the window's surface with the connection's device (once, when the claim starts), blits the slot into the surface's texture on that device's queue, and presents. A slot can be rendered into again at once: anything submitted after the blit runs after it on the same queue.

After a `size` event, the client makes a new ring with `ring`; until it does, a present of an old slot is scaled to fit the window. When the claim ends, the presenter configures the surface with the screen device again and draws devdraw's whole screen. devdraw keeps drawing into `gscreen` the whole time, so rio's windows are as they were.

A scanout client has the window's input as any program does, from `/dev/mouse`, `/dev/kbd`, and `/dev/cursor` (or `/9/dev/...` from Linux), and the clipboard from `/dev/snarf`.

### Input

The window backends, and the headless hooks, already turn host events into `#m`'s and `#b`'s messages. That moves behind one queue of input events (key down and up with the rune and the key's scan code, absolute pointer position, buttons, scroll steps), which the backends post to and `#m` and `#b` read from. The files' formats don't change. A later telecons proposal posts remote input to the same queue, and can add what Plan 9's formats don't carry (gamepads, scroll deltas finer than a wheel step) as new files beside them.

## Rationale

- **Keep devdraw on the CPU.** devdraw's operations are memdraw's, on memimages in host memory; moving them to the GPU is a port of memdraw, not a presenter change, and draw clients like rio and acme gain little from it. What changes is only how the finished screen reaches the window, which makes every backend's presentation one path and puts devdraw's screen in a texture that a GPU sink can use.
- **Scanout of the whole window rather than overlays in devdraw.** Placing GPU textures inside devdraw's layers would need devdraw to composite GPU textures with its CPU images, or the presenter to clip them to each draw window's visible region. A whole-window owner is how a display server works on Linux (a DRM master), it's all a compositor needs, and it keeps devdraw unchanged.
- **The connection's device presents its own frames.** A surface can be configured with any device, so presenting on the scanout connection's queue needs no shared memory or fences between devices. Sharing between devices is [gpu-sharing](gpu-sharing.md)'s, for guest programs handing textures to a compositor.
- **h9 makes the ring.** With reserve and inject, h9 decides how ring textures are allocated, so a later encoder can import them, and the guest's protocol stays the same.
- **Input stays in Plan 9's files.** A compositor reads them as rio does, and the queue behind them is where telecons's richer input joins later.

## Compatibility

No new flags: scanout needs `--gfx` and `--gpu`. In a `-Dgpu=dawn` build, the window is presented through Dawn where an adapter is found, which should look the same; the backend's own flush is the fallback. Builds without `-Dgpu` are unchanged. `#G` gains `scanout` and three `ctl` commands. `third_party/drawterm` is unchanged.

## Security

A machine with both `--gfx` and `--gpu` can replace what its window shows with any image, which a machine with `--gfx` can already do through devdraw. Scanout is claimed only through `#G`, so it needs both grants, and it never reaches outside the window the machine was given: the surface is h9's, and the client never gets a handle to it.

## Done criteria

- [x] Integration: "with -Dgpu=dawn, devdraw's screen reaches the headless screen through the presenter": a draw fixture fills a rectangle, and `gfx.headless.pixels` reads it back.
- [ ] Integration: "a Linux WebGPU program claims scanout, renders a color into its ring, presents it, and the headless screen shows it".
- [ ] Integration: "scanout ends when the claim closes, and devdraw's screen is shown again".
- [x] Integration: "a second claim fails with screen in use", and "scanout without --gfx fails with no screen".
- [ ] Integration: "present follows the rendering written before it": a client renders and presents in a loop without waiting, and every frame read back is complete.
- [ ] Integration: "a scanout client reads /dev/mouse and /dev/kbd events injected by the headless hooks".
- [ ] By hand: rio and a scanout program in the window on macOS (Metal), Windows (D3D12), and Linux X11 (Vulkan), and a window resize while scanout is held.

## Implementation

1. The screen device, the screen texture, flushes through the presenter, and the headless screen's readback from it.
2. Surfaces for the Cocoa, X11, and Win32 windows, and the fallback.
3. Frames and the sink list, with the surface as the one sink.
4. `scanout`, `ring`, `slot`, and `present`, through the connection's ordered stream, and the events.
5. The input queue behind `#m` and `#b`.

## Open issues

- **Pacing.** Whether `frame` events follow the display's refresh (CVDisplayLink on macOS, DXGI's frame statistics on Windows), or only the presents, and whether a present that arrives before the last one reached the screen replaces it or waits.
- **HiDPI.** `SCALE` reports the backing scale. Whether scanout always renders in backing pixels, as `--gfx-scale 0` does for devdraw.
- **Several windows.** One claim takes the whole window, as one screen per process is the rule today. A seamless mode, a host window per guest surface, would need several screens per process first.

## Updates

**2026-12-05, the presenter on the gpu-spike.** Steps 1, 3, and 5 of the Implementation, and the code for step 2's Cocoa surface, are on `gpu-spike`:

- **The presenter is C**, `src/gpu/present.c`, not `present.zig`, since it works on drawterm's `gscreen`, `drawlock`, and `Rectangle` and runs as a kproc. Devices sit behind `H9pdev` in `src/gpu/present.h`: Dawn's, `present-dawn.c`, through `webgpu.h`'s C API, and a reference device, `present-ref.c`, which keeps the texture in host memory, so the damage tracking, frames, sinks, and readback are tested in builds without Dawn. `H9_PRESENT` (`dawn`, `ref`, or `off`) picks one.
- **Uploads copy from `gscreen` under `drawlock`.** The kproc takes `drawlock` for the copies, once per frame, so a flush only records its rectangle, and no shadow copy of the screen is kept. Up to 16 rectangles are uploaded separately, and more than that become their union.
- **The headless screen's readback waits for every flush so far** to be presented. `gfx.headless.pixels` reads it from the presenter when the presenter has the screen, so every `[gfx]` case also checks the presenter. `zig build present` runs them through it. With Dawn, they pass on SwiftShader and lavapipe; Dawn's Null backend doesn't execute, so its readback is empty.
- **The input queue** is `src/kern/input.c`. `gfx-gui.h` renames the backends' `kbdkey`, `absmousetrack`, and `mousetrack` to post to it, and the headless hooks, `/dev/mousein`, `/dev/kbdin`, and the web host's events post to it too.
- **The Cocoa surface** is `src/host/present-cocoa.m`: a `CAMetalLayer` added as the top sublayer of drawterm's view's layer, found through `[NSApp windows]`. A resize that changes `gscreen`'s size is picked up by the presenter even when the backend doesn't call `screensize` through `gfx.c`. It hasn't run on a Mac yet.
- **Scanout's side of the presenter** is `h9_present_claim`, `h9_present_release`, `h9_present_native`, and `h9_present_frame` in `src/gpu/present.h`, for `#G`. Since each `#G` connection has a Dawn instance of its own, the connection makes its own surface on the window's native handle, and the presenter unconfigures its surface for the claim and configures it again at the release. The headless screen has no surface, so a connection hands its frames in as pixels, and the presenter presents them as frames.
- **The screen device has its own Dawn instance and adapter**, not the one `#G` uses; sharing them waits for the Dawn server's instance.

**2026-12-05, scanout on the gpu-spike.** `N/scanout` in `src/kern/dev/gpu.zig` claims the screen through the backend's `h9gpu_conn_scanout`, in the connection's order, and ring, slot, and present go to the backend through `h9gpu_conn_ctl`. On Dawn they're `src/gpu/dawn/scanout.cpp`: the ring is made on the client's device and injected behind its reserved handles, and a present blits into a surface made on the connection's own instance from the window's `CAMetalLayer`, or reads the slot back and hands it to the presenter as a frame on the headless screen. The presenter's side is `h9_present_claim`, `h9_present_release`, `h9_present_native`, and `h9_present_frame`. While scanout is held, the connection's kproc ticks, so a resize reaches the client as a `size` event. The Dawn host test "scanout presents the ring in order" passes on lavapipe; the window path waits on the Mac.

**2026-12-05, /dev/screen on the headless screen.** With the presenter active on the headless screen, `/dev/screen` reads the presenter's last frame (`h9_present_readback`) instead of `gscreen`, since a scanout client's frames never reach `gscreen`; a guest's `cat /dev/screen` then shows what `gfx.headless.pixels` does. On a window, it still reads `gscreen`.
