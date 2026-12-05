---
slug: gpu-sharing
title: Textures shared between GPU device connections
status: draft
created: 2026-12-05
authors: [progrium]
depends: [gpu-device]
areas: [kern, gfx]
branch: [gpu-spike]
---

# Proposal: Textures shared between GPU device connections

[Sign here once you've reviewed the whole doc and take responsibility for it, by hand, with `zig build design -- sign gpu-sharing`, or with a `/sign gpu-sharing` comment on the PR, as described under Signature in README.md. Agents never sign.]

## Abstract

One `#G` connection can hand a texture to another without a copy, as Linux programs hand a compositor a dmabuf. The exporting connection asks h9 for a shared texture, and h9 makes it in host-shareable memory and injects it behind a handle the client reserved, and gives back a token. Another connection in the same machine imports the token, and gets the same memory as a texture on its own device. h9 hands access back and forth with the host's fences on each connection's kproc, so neither guest program ever sees a fence. This is what lets a guest WebGPU program's frames reach a guest compositor ([wayland-compositor](wayland-compositor.md)).

## Background

- **Connections don't share devices.** [gpu-device](gpu-device.md) gives each connection its own Dawn device, so a texture made on one can't be used on another.
- **Dawn's shared texture memory.** `SharedTextureMemory` wraps host-shareable memory (an IOSurface on macOS, a DXGI shared handle on Windows, a dmabuf or a Vulkan opaque FD on Linux) so several devices can make textures from it. Access is bracketed: `BeginAccess` waits on the fences given to it, and `EndAccess` returns a `SharedFence` (an MTLSharedEvent, a D3D12 fence, a sync FD, or a Vulkan semaphore) that the next user waits on. These features are native-only: they aren't carried over Dawn Wire, and the wire's `SupportedFeatures` says embedders enable them on the server side for the devices they make, as Chrome does.
- **Reserve and inject.** A client reserves a texture handle with `ReserveTexture`, and the server puts its own texture behind it with `InjectTexture`.

## Proposal

h9 adds the shared texture memory and shared fence features for the host's backend to every device a connection makes, in its `adapterRequestDevice` wrapper. The guest can't call them; only h9 does. Four `ctl` commands:

| Command | Does |
| --- | --- |
| `export ID GEN DEVICE DEVGEN W H FORMAT` | Makes a texture in host-shareable memory (`rgba8unorm` or `bgra8unorm`) on the client's device whose wire handle is DEVICE DEVGEN, injects it behind the reserved handle, and gives the exporter access. The next read of `ctl` returns a token: 32 random bytes, in hex |
| `import TOKEN ID GEN DEVICE DEVGEN` | Makes a texture from the same memory on the device DEVICE DEVGEN, and injects it behind the reserved handle. Only a connection of the same machine can import a token |
| `end ID GEN` | Ends this connection's access, after the work written before it: the kproc calls `EndAccess`, and keeps the fence it returns |
| `begin ID GEN` | Starts this connection's access, waiting on the GPU (not the CPU) for the fence of the last `end` on any connection. It fails with "in use" while another connection has access and hasn't ended it |

Textures are injected against a device's wire handle, as gpu-screen's `ring` does, since a connection can have several devices. The guest library has the calls to reserve a texture with its handles and to write `ctl` and read its reply (`h9gpuReserveTexture` and `h9gpuCtl` in `src/gpu/client/h9gpu_client.h`).

`begin` and `end` go through the connection's ordered stream, so an `end` follows the rendering written before it, and a `begin` precedes what's written after. A texture is created in use by its exporter, as a Wayland client's buffer is its own until it commits it. The memory is counted against `--gpu-memory` once, for the machine, and is freed when every connection that exported or imported it has released it.

## Rationale

- **h9 allocates, and holds the fences.** The guest can't be given host handles or fences, and doesn't need them: the token names the memory, and `begin` and `end` are the handover, which is what a compositor's protocol (attach and commit, then release) already says.
- **Exclusive access rather than readers and writers.** One device at a time is the simplest rule that's always correct. Concurrent readers can come later if a compositor and an encoder both need to sample one texture.
- **Per machine.** Tokens are a capability within one machine; sharing across machines would need both machines' grants, and nothing needs it yet.

## Compatibility

`#G` gains four `ctl` commands. Nothing else changes.

## Security

A token is a capability to read and write a texture. It's unguessable, only accepted from the same machine, and leaks only through the guest's own programs. Access is exclusive, so an importer can't watch an exporter's texture while it's being drawn unless the exporter ends its access.

## Done criteria

- [x] Integration: "a texture exported by one connection and imported by another shows the exporter's color": one renders, ends access, and the other begins access and reads it back.
- [x] Integration: "begin fails with in use until the other connection ends access".
- [ ] Integration: "an import from another machine's token fails" (with `--children`).
- [x] Integration: "the memory is freed when the last connection releases it", by `status`'s bytes in use.
- [ ] By hand on macOS (IOSurface) and Windows (DXGI); in CI on Linux, if lavapipe supports a shareable memory type, and otherwise waived with the reason.

## Implementation

1. The features on every device, and host-shareable allocation per backend.
2. `export` and `import`, with tokens per machine.
3. `begin` and `end` through the ordered stream, with the fences.

## Open issues

- **Linux without a GPU.** Whether lavapipe offers a memory type Dawn can share (opaque FD), or the Linux cases need a real driver.
- **Formats.** Which formats each host can share; `export` may need to fail for some, and report which work in `status`.

## Updates

- 2026-12-05: On `gpu-spike`, the Dawn backend's side is `src/gpu/dawn/sharing.cpp`. On Linux, h9 allocates the memory itself as a Vulkan image with exportable opaque-FD memory, on a short-lived VkDevice on the adapter's physical device, keeps the FD, and each connection imports it with `SharedTextureMemoryOpaqueFD`; a handover exports the fence `EndAccess` returns (a VkSemaphore opaque FD or a sync FD) and imports it on the next device for `BeginAccess`, along with the image layouts. The memory is charged once, to the exporter, and moves to a connection that still has it if the exporter closes first. `#G` gained `h9gpu_conn_reply` (a backend command's reply, read once from `ctl`) and the machine in `h9gpu_conn_config`. The open issue on Linux without a GPU is answered: lavapipe shares opaque-FD memory but exports no semaphores, and Dawn's Vulkan backend can't end access without one, so `export` fails there with that reason; SwiftShader does both, and the cases run on it. The case for another machine's token isn't written yet, and macOS (IOSurface) is still to do.
- 2026-12-05: macOS is written. On macOS, h9 makes an IOSurface for each export, and each connection imports it with `SharedTextureMemoryIOSurface`; a handover keeps the ending device's MTLSharedEvent and the value `EndAccess` signals, and the next device's `BeginAccess` waits for that value on the GPU. The Vulkan image layouts are chained only on Linux, since Metal's `BeginAccess` and `EndAccess` take no chained state. On an M4 with Metal, the gpu-sharing case and h9wl's `h9_gpu_buffer_v1` case run and pass, along with `gpu-dawn-test`, `gpu-client`, and `present` (20 of 20). Windows (DXGI) is still to do.

