---
slug: gpu-device
title: A GPU device over Dawn Wire (--gpu)
status: draft
created: 2026-12-05
authors: [progrium]
depends: []
areas: [kern, build, cli, sandbox, linux, gfx]
branch: [gpu-spike]
---

# Proposal: A GPU device over Dawn Wire (--gpu)

[Sign here once you've reviewed the whole doc and take responsibility for it, by hand, with `zig build design -- sign gpu-device`, or with a `/sign gpu-device` comment on the PR, as described under Signature in README.md. Agents never sign.]

## Abstract

`--gpu` gives a machine the host's GPU as WebGPU, through a new device, `#G`, bound on `/dev`. A guest program links a `webgpu.h` library whose calls are Dawn Wire's client: they're serialized into commands, written to `/dev/gpu/N/wire`, and run in the h9 process by Dawn's wire server on a real Dawn device, on Metal, D3D12, or Vulkan. Return commands (callbacks, mapped data, and errors) are read back from the same file. Guest and host share no memory: every byte crosses as a read or a write. Linux programs reach the device as `/9/dev/gpu`. This proposal is compute and offscreen rendering only. Showing a guest's textures in the window is [gpu-screen](gpu-screen.md), and sharing textures between connections is [gpu-sharing](gpu-sharing.md).

## Background

- **h9 has no GPU path.** Graphics is drawterm's devdraw, devmouse, and devkbd (`#i`, `#m`, and `#b`), masked unless the machine has `--gfx`, and devdraw draws with memdraw on the CPU. A Linux program that wants a GPU finds no driver in its root and falls back to Mesa's llvmpipe or lavapipe, or fails.
- **Devices that talk to the host.** `#ℓ` ([dotl](epoch-0/dotl.md)) and `#ℏ` (host streams) are conversation directories in the style of `/net`: `clone` makes a conversation, and its files carry the bytes. `#ℓ` runs a kproc per conversation, and a guest reading `data` sleeps on a Rendez until its kproc has bytes, so a note interrupts it. Kprocs run on host threads of their own and wait in `procsleep` (spec/kernel.md), so a kproc blocked in a host call doesn't hold an executor.
- **Writes are split at 1 MiB.** A guest's write of more than 1 MiB reaches a device as several writes, through the bounce buffer (spec/kernel.md, #384). A device can't take a write as a message boundary.
- **The Linux view has `/9`.** `src/policy.zig` binds the namespace's `/` at the Linux view's `/9` whenever there's a Linux tree, and `/` always has a root under it (the built-in root by default). It's bound from `/` itself, so `/9/dev` is the namespace's `/dev`, with every device bound on it. An integration case in `tests/integration.zig` already runs h9's own command as `/9/bin/h9` from a Linux shell, and only `#H/bin`'s bind puts it there.
- **Dawn Wire.** Dawn's `dawn::wire` serializes `webgpu.h` calls on a client into command buffers, which a `WireServer` deserializes and runs on a real Dawn instance. Chrome uses it between its renderers and its GPU process, so the server is built and fuzzed to take commands from an untrusted client. The parts this proposal uses, from `include/dawn/wire/`:
  - `CommandSerializer` (`GetCommandSpace`, `Flush`, and `GetMaximumAllocationSize`) is the transport, which the embedder writes. A command larger than the maximum allocation is split into chunks by `ChunkedCommandSerializer`, and `HandleCommands` must be given whole chunks.
  - `WireServerDescriptor` takes a `DawnProcTable`, the table of every `webgpu.h` call the server makes, so an embedder can wrap any call.
  - The client reserves an instance with `ReserveInstance`, and the server puts its own instance behind the handle with `InjectInstance`. Devices aren't injected: a client makes its own with `adapter.RequestDevice`, which the server runs through its proc table.
  - Without a `MemoryTransferService`, both sides use the inline one, which carries `MapAsync` data and `writeBuffer` and `writeTexture` contents inside the command stream, so no shared memory is needed.
  - Callbacks reach the client when the server's instance processes events, or at once with `useSpontaneousCallbacks`.
  - The wire format isn't stable between Dawn revisions, so the client and server must be built from the same one.
- **Dawn releases.** Dawn is C++20, with Abseil, Tint, and SPIRV-Tools, built with GN or CMake. It publishes dated binary releases on GitHub. h9 has no C++ today.
- **Linux releases are static musl.** Dawn's Vulkan backend loads `libvulkan.so.1` at run time, which a static musl binary can't do. The X11 GUI and PipeWire audio ([audio](audio.md)) have the same need, and build against a glibc target.

## Proposal

### The device, `#G`

A conversation directory, bound after the console on `/dev`, so a 9front program opens `/dev/gpu` and a Linux program `/9/dev/gpu`:

| File | What it does |
| --- | --- |
| `clone` | Opening it makes a connection N and opens its `ctl`. A read gives N |
| `N/ctl` | Text commands, below. Reads give N |
| `N/wire` | Dawn Wire, as framed messages, below. Writes carry the client's commands, and reads return the server's |
| `N/status` | Text: the Dawn revision, the adapter's backend and name (as `adapter` allows, below), the bytes in use and the limit, and the connection's state (`new`, `ready`, `lost REASON`) |

A connection ends when the last of its `ctl` and `wire` is closed. Its device, and every object made on it, is released.

**`ctl` commands.** A connection starts `new` and takes only these until it's `ready`:

| Command | Does |
| --- | --- |
| `version REV` | REV is the client's Dawn revision, as the library was built. A mismatch fails with "dawn revision REV, want REV2", and the connection stays `new`. It must come first |
| `instance ID GEN` | Injects h9's Dawn instance behind the handle the client reserved with `ReserveInstance`. The connection is then `ready`, and `wire` can be opened |

[gpu-screen](gpu-screen.md) and [gpu-sharing](gpu-sharing.md) add commands of their own.

**Framing.** `wire` is a byte stream of frames in both directions: a 4-byte little-endian length, then that many bytes of whole commands, which is what one `Flush` holds. A write can hold any part of the stream, so the 1 MiB split and short writes don't matter; the device reassembles frames and hands each whole one to `HandleCommands`. A read returns whatever bytes are waiting, up to its count, and sleeps only when none are, so the client reassembles return frames the same way: h9 hands a long read that isn't contiguous in host memory to the device in pieces of at most 1 MiB, the same as a write, so a frame can't be promised to fit one read. A frame is at most 16 MiB, set by the library's `GetMaximumAllocationSize`; a larger length is a protocol error, which ends the connection as `lost`. The client's own chunking keeps larger commands, such as a big `writeTexture`, under it.

### One Dawn device per connection, and a kproc for each

h9 makes one Dawn instance per process, with the toggles below. Each connection has its own `WireServer` over that instance, and the client makes its own device with `RequestDevice`, as a renderer does in Chrome. Connections share no objects, error scopes, or device-lost callbacks, so one process's `device.Destroy()` or uncaught error affects only its own connection.

A kproc per connection runs everything that calls into Dawn for it:

- A write to `wire` appends to the connection's input queue, and returns once its bytes are queued. A writer that would push the queue over its limit (4 MiB) sleeps on a Rendez until the kproc drains it; a note interrupts the wait.
- The kproc takes whole frames off the queue in order and runs `HandleCommands` on each. Shader and pipeline compiles block in Dawn on the kproc's host thread, not on an executor, and one connection's slow compile doesn't hold up another's.
- Between frames, and on a timer while the connection has work outstanding (a `MapAsync`, an `OnSubmittedWorkDone`, or a pipeline being compiled), it calls the instance's `ProcessEvents`, so callbacks reach the client when no command comes in. The server is made with `useSpontaneousCallbacks` off, so callbacks only run on the kproc.
- Return commands go into the connection's output queue, framed, which `wire` reads drain. When the output queue is over its limit (also 4 MiB), the kproc stops taking frames until the reader catches up, so a guest that never reads can't grow h9's memory.

A connection's input and output are one ordered stream: anything another proposal adds to `ctl` that must follow GPU work (a present, an export) is queued to the same kproc, behind the frames written before it.

### Treating the client as untrusted

Dawn's validation covers WebGPU's API. The rest is set by the embedder, as Chrome's GPU process does, and h9 does the same:

- **The instance** is made with the toggles that turn off unsafe APIs, SPIR-V shader modules, and the Dawn-only chained structs the wire would otherwise carry (internal usages, the WGSL blocklist override).
- **The proc table** wraps `instanceRequestAdapter` to offer only the adapter h9 picked (the default high-performance one, or `--gpu=low-power`'s), with no fallback adapter unless the build has no other; `adapterRequestDevice` to keep the features to an allowlist (WebGPU's, and the ones [gpu-sharing](gpu-sharing.md) adds on the server side itself) and clamp the limits; and the create and release calls for buffers, textures, and query sets, for the accounting below.
- **Adapter info.** `adapter` in the plan (below) decides what `status` and `GetInfo` say about the host's GPU: `generic` by default (the backend and vendor family only, as browsers report), or `full`.

### Memory

GPU memory isn't guest memory, so `--memory` doesn't count it. `--gpu-memory SIZE` (default: a quarter of the adapter's reported memory, or 1 GiB if it reports none) caps the bytes a machine's connections hold in buffers, textures, and query sets, together. The wrapped create calls add each object's size (its descriptor's size, or for a texture its format's bytes per block times its blocks, mips, and layers, times the sample count) before calling Dawn, and fail as an out-of-memory error, which WebGPU reports through the device's error scopes, when it would go over. The release and destroy calls subtract it. No wire parsing is needed, so the accounting doesn't change with Dawn's format. The queues above are bounded, and a frame is at most 16 MiB, so what a connection holds in h9's memory is bounded too.

### The flag, the plan, and child machines

| Flag | Plan line | Meaning |
| --- | --- | --- |
| `--gpu[=low-power]` | `gpu [low-power] [adapter=generic\|full] [memory=SIZE]` | Binds `#G` on `/dev` and unmasks it |
| `--gpu-memory SIZE` | `gpu ... memory=SIZE` | The cap above |

Without `--gpu`, `G` is in the device mask, so a guest can't attach it. A child machine ([child-machines](child-machines.md)) gets `#G` only if its plan has the line and its parent's does, and its `memory` comes out of what's left of its parent's. `Machine.Options` gains `gpu: ?Gpu = null`, where `Gpu` is `struct { power: enum { high, low } = .high, adapter: enum { generic, full } = .generic, memory: ?u64 = null }`. `Machine.init` fails with `GpuNotBuilt` (exit 125, "the GPU device isn't built into this h9") or `GpuUnavailable` (exit 125, with Dawn's reason, such as no Vulkan driver), which `--check` also reports. `--print` lists `#G` among the caveats: the guest reaches the host's GPU driver through Dawn's validation.

Device loss (a GPU hang, a driver reset, an unplugged eGPU) is reported to the client by Dawn, and h9 marks every connection on that device `lost`; reads of `wire` then return 0 and writes fail. h9 itself keeps running, and a new `clone` makes a fresh device.

### The guest library

`libwebgpu_h9.so` is a `webgpu.h` implementation: Dawn's wire client from the same revision, with a `CommandSerializer` that frames and writes to `wire`, and a thread that reads it and calls `HandleCommands`. `wgpuCreateInstance` opens `clone` (`$H9_GPU`, then `/dev/gpu`, then `/9/dev/gpu`), sends `version`, reserves the instance, and sends `instance`. Programs written against Dawn's `webgpu.h` link it as they would `libwebgpu_dawn.so`, and a symlink by that name lets a prebuilt one load it.

It's built from Dawn's source at the pinned revision by `zig build gpu-client`: the wire client, Dawn's common code, and Abseil, with libc++ linked statically, for amd64 and arm64, against glibc and musl. That's four builds, small since the client has no Tint or backends. It's shipped as an archive, `gpu-client-REV.h9a`, that a machine mounts as a layer on its Linux root (`--archive gpu-client-REV.h9a:#L/usr/local:up`), not in the h9 binary and not under `#H`, which holds h9's rc scripts. 9front has no C++, so `#G` has no 9front client; a 9front program can still drive it with hand-written frames, which the tests' fixtures do.

### Build

`-Dgpu=dawn|none` (default `none`) builds `#G` and links Dawn's native library and wire server. h9 doesn't build Dawn: `scripts/pins.sh` pins one Dawn release, `scripts/fetch.sh dawn` fetches its prebuilt libraries for the host and its source (for `gpu-client`), and `build.zig` links them. Nothing is added to `third_party/`.

| Host | Backend | Notes |
| --- | --- | --- |
| macOS | Metal | Links the Metal and QuartzCore frameworks, with the macOS SDK, as the Cocoa GUI does |
| Windows | D3D12 | Links Dawn's DLL, shipped beside `h9.exe` |
| Linux | Vulkan | Needs a glibc target, as X11 and PipeWire do, since Dawn loads `libvulkan.so.1` at run time. A Linux desktop build passes `-Dgfx=x11 -Dgpu=dawn` |
| web | none | `#G` is masked on the web host; see Rationale |

`--version` prints `gpu: dawn REV (BACKEND)` or `gpu: none`. Upgrading Dawn is a pin change, which also makes a new `gpu-client` archive; the revision check on `version` turns a stale library into a clear error rather than a misparsed stream.

## Rationale

- **Dawn Wire rather than a protocol of h9's own.** It's WebGPU, so it runs on Metal, D3D12, and Vulkan hosts and matches what a web host could offer later. It's built and fuzzed for untrusted clients, which h9's sandbox needs from anything it exposes. A new protocol would need all of that written and hardened again.
- **A device per connection rather than one per machine.** Dawn Wire has no way to inject a device: each client makes its own. Forcing one shared device behind every connection, by intercepting `RequestDevice`, would let one process's `Destroy`, error scopes, and lost callbacks reach another's. Separate devices isolate processes as Chrome isolates pages, and sharing textures between them is [gpu-sharing](gpu-sharing.md)'s job, through the host's shared texture memory.
- **Framed bytes rather than a write per message.** h9 splits writes over 1 MiB, and Dawn's chunks can be larger than any one write h9 would pass whole. Framing makes the device indifferent to how the guest's writes are cut.
- **A kproc per connection rather than one GPU kproc.** Dawn's server isn't free-threaded, and per connection it doesn't need to be. One kproc for all would let one slow compile stall every connection.
- **Accounting in the proc table rather than in the wire.** The table is part of Dawn's API, stable across revisions in a way the wire format isn't.
- **The client as a root layer rather than a guest tool.** `#H` serves rc scripts to every machine; the client is a native library per architecture and libc, wanted only by Linux roots that use the GPU.
- **Venus or virgl.** Both serialize Vulkan or GL to the host, but assume virtio-gpu and shared memory, which h9 doesn't have.
- **The web host, later.** It's wasm32-wasi built by Zig, split into a host Worker and an executor Worker (spec/host-web.md). Dawn's browser port, emdawnwebgpu, targets Emscripten, so it doesn't link into that build, and a server there would have to run on the host Worker against the page's WebGPU. That's its own proposal, and the device's files and framing are meant to carry over to it unchanged.

## Compatibility

New flags `--gpu[=low-power]` and `--gpu-memory`, the plan line `gpu`, `Machine.Options.gpu`, and the errors `GpuNotBuilt` and `GpuUnavailable` (exit 125). Nothing changes without `--gpu`: `G` is masked. The build gains `-Dgpu`, default `none`, so default builds are unchanged. `third_party/` is unchanged; Dawn is a fetched, pinned prebuilt. The Linux view's tree is unchanged: `/9/dev/gpu` comes from the existing `/9`.

## Security

- **The host's GPU driver becomes reachable** from guest code, through Dawn's validation. That's the surface a web page has in Chrome, with the same class of bugs, and h9 sets the same restrictions Chrome does (no unsafe APIs, no SPIR-V, an allowlist of features). `--print` says so as a caveat, and the device is masked unless the plan grants it.
- **Information.** By default the guest learns the backend and the GPU vendor's family, not the exact model or driver version. `adapter=full` is an explicit grant.
- **Resources.** GPU memory is capped by `--gpu-memory`, and h9's own memory for each connection by bounded queues. GPU time isn't capped: a guest can keep the GPU busy, as a page can. A shader that hangs the GPU makes the driver reset it, which Dawn reports as device loss; h9 ends that machine's connections and keeps running.
- **Children** get the GPU only through their plan, narrowed by their parent's.

## Done criteria

- [x] `h9 --gpu --plan ... --print` shows `#G` bound on `/dev` and the caveat, and `h9 --print` without it shows `G` masked.
- [x] Integration: "a Linux WebGPU program clears a texture, copies it to a buffer, maps it, and reads the color back" through `/9/dev/gpu`, with `gpu-client` mounted.
- [x] Integration: "a Linux WebGPU program runs a compute shader and reads the result".
- [x] Integration: "a write over 1 MiB to wire is one frame", with a `writeTexture` of 8 MiB checked by reading it back.
- [ ] Integration: "a client with another Dawn revision is refused by version", from a 9front fixture writing `ctl` by hand.
- [ ] Integration: "a buffer over --gpu-memory fails as out of memory, and the connection keeps working".
- [ ] Integration: "two connections don't share a device": one's `device.Destroy()` leaves the other's work running.
- [x] Integration: "a note interrupts a writer blocked on a full wire queue".
- [ ] Integration: "G is masked without --gpu", and "a child without the gpu line has no #G".
- [ ] The cases run in CI on Linux with Mesa's lavapipe as the Vulkan driver, and by hand on macOS (Metal) and Windows (D3D12).

## Implementation

1. Pin a Dawn release in `scripts/pins.sh`, fetch it, and link it under `-Dgpu=dawn` on each host, with `--version` reporting it.
2. `#G` in `src/kern/dev/gpu.zig`, a native device: `clone`, `ctl`, `status`, and `wire` with its framing and queues, and a Dawn-free test backend that echoes frames, so the device's own cases run in every build.
3. The Dawn side in `src/gpu/` (C++ behind a C ABI): the instance and its toggles, a `WireServer` per connection, the proc table wrappers, and the accounting.
4. The kproc per connection, `ProcessEvents`, and device loss.
5. `--gpu`, the plan line, `Machine.Options.gpu`, the mask, children, and `--print`.
6. `zig build gpu-client` and its archive, and the integration cases.

## Open issues

- **The default memory cap.** A quarter of the adapter's memory is a guess; integrated GPUs report shared system memory, which may make it too generous.
- **Callbacks on a timer.** How often the kproc processes events while work is outstanding, against the latency a `MapAsync` sees.
- **Dawn's release cadence.** How often to move the pin, given that each move needs a new client archive in every root that uses the GPU.

## Updates

- 2026-12-05: On `gpu-spike`: `#G` in `src/kern/dev/gpu.zig`, with its backend behind `src/gpu/h9gpu.h` and the echo backend in `src/gpu/echo.c` (`-Dgpu=echo`, the default for now); `--gpu`, `--gpu=low-power`, `--gpu-memory`, the plan line, narrowing, the mask, child machines, and the `--print` caveat. Ctl commands `#G` doesn't know go to the backend in the connection's order, through `h9gpu_conn_ctl`, which [gpu-screen](gpu-screen.md) and [gpu-sharing](gpu-sharing.md) build on, and backend events through its `event` callback. The `[gpu-device]` cases run on echo, from the Linux fixture `tests/fixtures/linux/gpu.c`; the Dawn ones wait on the Dawn server.
- 2026-12-05: `scripts/llama-gpu-demo.sh` runs llama.cpp's WebGPU backend in a Linux guest on `#G`, against the guest's CPU. It needed two things of `libwebgpu_h9`: Dawn's toggle descriptors taken out of instance, adapter, and device requests, and `ImplicitDeviceSynchronization` reported, which Dawn Wire never passes through. On lavapipe, `test-backend-ops -b WebGPU` passes 15,025 cases in the guest, with one tolerance failure (ELU near zero).
- 2026-12-05: On an M4 Mac (arm64 on HVF, Dawn on Metal), the demo runs after four fixes to the script for macOS: empty arrays expanded under bash 3.2's `set -u`, CMake told the guest build is for Linux (or it passes `-arch` and `-isysroot`), zig's `ar` and `ranlib` for the ELF archives, and `--memory 4G` (`MEMORY`), since the model didn't fit the default 1 GB. Its completion takes `-c 2048`, as the model's 32,768-token KV cache with the weights is over the default 1 GiB `--gpu-memory`, and the table finds llama-bench's columns by name. Qwen2.5-0.5B Q8_0, llama-bench `-p 128 -n 64`, prompt and generation tokens per second: the guest's CPU 1,726 and 158; the guest on `#G` 929 and 38; the same llama.cpp on the host with WebGPU on the same Dawn, without h9, 2,393 and 123; and on Metal, 3,745 and 157. So `#G` costs about 2.6 times in prompt processing and 3.2 in generation, where each token is a round of small submissions and a readback over the wire. On a g6.xlarge (NVIDIA L4, sud, 4 threads): the guest's CPU 165 and 65; the guest on `#G` 1,327 and 33; and llama.cpp on Vulkan without h9, 12,328 and 316.
