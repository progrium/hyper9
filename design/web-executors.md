---
slug: web-executors
title: The web host on several Workers, with a host Worker and executors
status: draft
created: 2026-12-03
authors: [progrium]
depends: [scheduler]
areas: [web, kern, build, tests]
branch: [web-executors]
---

# Proposal: The web host on several Workers, with a host Worker and executors

## Abstract

Today a machine on the web host is one Worker that does everything: it runs the kernel, every guest process, the JIT's compiles, the WebSockets and ports, the console, and the canvas, all on one event loop. When guest code is busy, the canvas stops painting, and a multi-threaded guest (Bun, Node, a parallel `make`) gets one CPU's worth of time.

This proposal splits a machine into a **host Worker**, which owns the JavaScript objects (WebSockets, MessagePorts, the OffscreenCanvas, and credentials) and never runs guest code, and one or more **executor Workers**, which run h9.wasm's executor loop, the kernel and guest code. Ops (the imports that wait on JavaScript) become messages between them. It comes in two modes:

- **Split mode**, on every page. One executor Worker with its own memory. It posts the screen's changed rectangles to the host Worker, which paints them on its own animation frames. This removes the freeze class, and needs nothing from the page.
- **Shared mode**, on a cross-origin isolated page. N executor Workers share one `WebAssembly.Memory`, as the native scheduler's executors share a process's memory on host threads. The host Worker paints straight from the shared memory. This adds N CPUs.

In both, the kernel isn't a place: it's code and data in the executors' memory, and whichever executor a process is on runs its system calls in place, as on native hosts. `createMachine` picks shared mode when `crossOriginIsolated` is true, and split mode otherwise, from the same h9.wasm.

## Background

### What runs where today

`createMachine` starts one Worker (`src/web/worker.js`), which instantiates h9.wasm and calls `_start`. h9's executor (`src/kern/sched/web.zig`) is the [scheduler](scheduler.md)'s design with one executor: every kernel process and every h9 thread is a task, an Asyncify continuation, and the loop runs them in turn. When nothing is runnable it calls `idle`, the one JSPI `Suspending` import, so the Worker's event loop can deliver op results. A long run of tasks calls `idle(0)` every 10 ms (`turn_ms`), which resolves on a `MessageChannel` message (`nextTask`), and hcpu's budget makes a guest CPU give up the executor every 2 ms.

On that one event loop, in that one Worker, are:

- the kernel and every guest process;
- the JIT's `WebAssembly.compile` callbacks and table installs (`wasmJit`);
- WebSocket and MessagePort events, the static tree's `fetch`es, and credentials requests;
- console input, signals, and output;
- `GfxHost`, which paints the screen's dirty rectangle from wasm memory onto the OffscreenCanvas in `requestAnimationFrame`, and queues the page's input events for `gfx_wait`.

The build is `single_threaded`, its memory isn't shared, `src/kern/os-wasm.c`'s locks rely on nothing preempting them, and 64-bit atomics are plain values (`web.Atomic`).

### The freeze

While guest code is busy, the executor yields to the event loop only through `idle(0)`, a `MessageChannel` task every 10 ms. rio and acme stopped repainting in Chrome until the guest blocked (#400): animation frames weren't delivered to the Worker while it was busy, so `#frame` never ran. #401 paints on the animation frame or a 32 ms timer, whichever comes first, as a short-term fix.

That fix keeps painting alive, but the class stays: anything the Worker's event loop does (a frame, a WebSocket message, a port message, a JIT install, or a keystroke) waits behind up to 10 ms of guest code, and anything the browser schedules at low priority for a busy Worker may wait longer. Headless Chromium 158 here delivered 119 frames in 2 s to a Worker yielding every 10 ms, against 121 idle, so the starvation depends on the browser's frame scheduling, not on the loop alone, which is another reason not to paint from the executor's event loop at all.

### One CPU

The web host reports one CPU to the guest, and runs everything on it. Measurements of Claude Code's boot to its first screen, on ha64 (fastclaude at f83dded, a 4-CPU x86_64 VM), show what that costs:

| | Native, 4 vCPUs | Native, `--cpus 1` | Chromium |
| --- | --- | --- | --- |
| default | 15.7 to 17.2 s | 36 to 41 s | 96 s |
| `BUN_JSC_useConcurrentGC=0` | 15.5 s | 19.7 to 21.0 s | 64 to 68 s |

On native hosts, one CPU instead of four makes the boot 2.4 times slower, almost all of it because JavaScriptCore's concurrent GC threads compete with the main thread for one CPU. The browser shows the same 30 s penalty. The rest of the browser's gap is the emulator's speed on wasm, which this proposal doesn't change.

### The native design already has N executors

[scheduler](scheduler.md) runs processes on executors, one per core, with a run queue each, stealing, slices, and a monitor (`src/executor.zig`). Its Proposal says the web host is "this design with one executor". The kernel, hcpu, and its CPUs already run on several host threads at once natively, so the locks, the atomics in the emulated CPUs, and the continuation hand-off between executors exist and are tested. What the web host lacks is threads to run them on, and Workers with shared memory are those threads.

### Measured here

In headless Chromium 158 on a 4-vCPU cloud VM, with cross-origin isolation:

| | Round trip |
| --- | --- |
| `postMessage` between the page and a Worker | 44 µs |
| `Atomics.notify` and `Atomics.wait` between two Workers | 29 µs |

Without cross-origin isolation, `new WebAssembly.Memory({ shared: true })` still works in that Chromium, and gives a `SharedArrayBuffer` buffer, but posting it to a Worker fails ("SharedArrayBuffer transfer requires self.crossOriginIsolated"). So a shared-memory build can run in one Worker on any page, and needs isolation only to add Workers.

## Proposal

### The shape

A machine is:

- **The page**, unchanged: `createMachine` and its API, its terminal, and the canvas element's events.
- **The host Worker**: today's `worker.js`, which stops running h9.wasm's executor. It owns the JavaScript objects a machine uses (WebSockets, MessagePorts, the static trees' `fetch`es, credentials requests, the console, and the OffscreenCanvas), does the ops on them, and paints the canvas. Its event loop only ever runs short handlers, so its animation frames, messages, and sockets are never behind guest code.
- **Executor Workers** (`executor.js`, new), started by the host Worker. Each instantiates the compiled h9.wasm module and runs an executor's loop: it takes a runnable task, runs it (kernel code and guest code alike) until it parks or yields, and takes the next.

### Two modes

`createMachine` checks `crossOriginIsolated`:

| | Split mode | Shared mode |
| --- | --- | --- |
| When | always available; used without isolation | the page is cross-origin isolated |
| Executor Workers | one | N |
| Memory | the executor's own | one shared `WebAssembly.Memory`, posted to every executor |
| Painting | the executor posts changed rectangles; the host Worker paints them | the host Worker paints from the shared memory |
| The JIT | in the executor, as today | compiled in the host Worker, installed in every executor |
| The WASI tree | in the executor, as today | in a `SharedArrayBuffer`, indexed by every executor |
| CPUs the guest sees | 1 | N |

N is `--cpus`, or by default `navigator.hardwareConcurrency` less one (the page's thread), capped at 8 until there are measurements above that. `createMachine({ cpus })` above 1 in split mode is an error that says the page isn't cross-origin isolated. `machine.cpus` and `machine.shared` report what the machine got.

Ops, and the host Worker's side of everything but painting, are the same code in both modes, so split mode isn't a second design: it's shared mode with one executor and no memory to share.

### The kernel isn't a Worker

Every executor runs the kernel. A system call is a call within the executor's own instance, as it is natively, with the kernel's state in the executors' memory. There's no kernel Worker for system calls to cross to.

### Ops are messages

An op today is a JavaScript function that `startOp` calls, which resolves later and writes its result into wasm memory. Under this proposal it runs in the host Worker:

- **Starting one.** The import, now a stub in the executor's instance, posts a request to the host Worker: the op, its id, and its arguments, with the bytes it sends (a WebSocket message, say) copied out of wasm memory.
- **Doing it.** The host Worker calls the same op functions as today, but they return bytes instead of writing into wasm memory: the console read, `gfx_wait`, `ws_recv`, `port_accept`, and `ws_cred`.
- **Ending it.** The host Worker posts (id, result, bytes) to the executor that started the op. That executor writes the bytes where the task asked for them and unparks it, as `idle` and `ops_done` do now. In shared mode the task then resumes on whichever executor the run queues give it.

The imports that are synchronous today and touch a JavaScript object (`ws_open`, `ws_send`, `ws_close`, `ws_free`, `port_open`, `gfx_cursor`, `gfx_snarf`, `set_raw`, and console output) become requests that don't wait: what they return now (a socket's id, say) is decided in the executor, which allocates the ids. Those that read a JavaScript object's state (`ws_status`, `port_aname`, `port_serving`) read a copy the executor keeps from the host Worker's messages, or become ops.

An executor takes the host Worker's messages when it turns its event loop, at `idle`, as today. In shared mode, ops could later move to rings in the shared memory with `Atomics.notify`, if measurements show the messages' cost matters.

### Graphics

The screen image is in the executor's memory, and `gfx_flush` only marks a rectangle. In both modes the host Worker has the OffscreenCanvas and paints on its own animation frames, so painting never waits on guest code, on any browser.

- **Split mode.** The executor keeps the dirty rectangle. When 16 ms have passed since its last post, checked where hcpu's budget already ends a guest run every 2 ms and in `idle`, it copies the rectangle's pixels into a buffer and posts it, transferred, to the host Worker, which paints the latest it has on the next frame. A busy guest costs one copy of what it changed every 16 ms.
- **Shared mode.** `gfx_flush` widens a dirty rectangle in the shared memory with atomic min and max, and the host Worker takes it, clears it, and copies from the shared memory once a frame. No executor does anything to paint.

Input is the host Worker's `gfx_wait` op in both modes: the page's events still go to the host Worker, which completes the waiting op. In split mode a key or click reaches the guest at the executor's next turn of its event loop, at most 10 ms, as today.

A frame may copy a rectangle that's being drawn into. That's what the native backends do too, since `flushmemscreen` reads the screen while other processes draw, and the next frame repaints it.

### The executors, in shared mode

`src/kern/sched/web.zig` becomes the web branch of `src/executor.zig`'s design:

- **Run queues.** A queue per executor and one for the machine, in the shared memory, with stealing, as natively. A task an unpark makes runnable goes back to the executor that last ran it.
- **Hand-off.** A parked task's Asyncify buffer and its shadow stack are in the shared memory, and every executor's instance is of the same module, so any executor can rewind it. Its saved per-thread state (errno, h9's Zig threadlocals, and drawterm's `up`) moves with it, as `switchIn` does today.
- **Slices.** hcpu's budget already ends a guest run every 2 ms, and the executor yields the task when others are queued. There's no monitor Worker: on the web host nothing blocks in the host (every wait is an op), so the native monitor's blocked-executor detection has nothing to find, and slices need no kick.
- **Idle.** An executor with nothing to run waits on its queue's futex word with `Atomics.waitAsync` under JSPI's `idle`, so its own event loop can take the host Worker's messages (op results and the JIT's modules), with a timeout for its earliest timer. An unpark from another executor notifies it.

### The JIT, in shared mode

In split mode the JIT is as today, in the executor. In shared mode a wasm function table can't be shared between Workers, so each executor's instance has its own, and a region's slots must be filled in each before any executor may branch to them.

- The host Worker compiles each batch once (`WebAssembly.compile`, off every executor) and posts the `WebAssembly.Module` to each executor Worker, which instantiates it into its own table at the batch's base.
- A batch's status word becomes a count of the executors that installed it; h9 uses a batch's regions once all N have, and interprets until then, as it does today until one has.
- A drop (`jit_drop`) unlinks the batch's chain cells in the shared memory first, as now, and the slots go back for reuse only once every executor has nulled them and acknowledged it. A guest page's invalidation already stops entries to its regions through the chain cells and the jump cache, which are in the shared memory, so a late null in another executor's table is never reached.

### The WASI tree

WASI calls are synchronous, so the executors can't ask the host Worker for a file. In split mode the executor fetches and holds the tree, as `worker.js` does today. In shared mode the archives' bytes are fetched into a `SharedArrayBuffer`, and each executor parses its own index of them (`parseRoot`), which shares the file data. A `put` after start goes to every executor. Under Node, each `worker_thread` makes its own `fs` calls on the same preopened directories.

### The build

`zig build web` builds one h9.wasm for both modes, with the `atomics` and `bulk-memory` features, a shared imported memory, and `single_threaded` off, so std's atomics, the 64-bit ones included, are real, and LLVM's thread-local storage is per instance. `web.Atomic` goes. `os-wasm.c`'s locks become `src/kern/sync.zig`'s, with a futex wait (`memory.atomic.wait32`) where natively they'd sleep; a lock is held only across short kernel sections, so blocking an executor's event loop for it is fine. Asyncify still leaves the CPUs and the JIT alone.

Split mode runs that build on a shared memory it never posts, which a page without isolation can make (Background, "Measured here"). Until the shared-memory build lands, split mode runs today's build.

## Rationale

**Why not the kernel in its own Worker.** Every system call would cross Workers. That's a 29 µs round trip on `Atomics` here and 44 µs on `postMessage`, against well under a microsecond for a call within an instance; for a workload that makes 100,000 system calls (not measured; an illustration of scale), it adds about 3 s, on a host where each process already runs several times slower than native. It also makes one Worker the bottleneck for every process's kernel work, and the kernel's code assumes it runs on its callers' threads, as drawterm's and the native executors' do. What's right about the idea is that one Worker should own the boundary to JavaScript, and that's the host Worker, where calls are already asynchronous ops.

**Why not a Worker per process.** A process is a continuation that blocks and moves, and the native design spent a proposal getting away from a thread per process. A Worker per process would cost a Worker's start, an instance, and a copy of every JIT table for each `fork`, and many processes on few cores gain nothing; the kernel's state would still be shared, so its locks would still have to be real. N executors with processes moving between them gives the parallelism, at a fixed cost.

**Why the host Worker rather than the page.** The page could paint and own the sockets, but a page's main thread runs the embedder's code and layout, and its stalls would then stall the machine's I/O. A Worker that only does the machine's JavaScript is never busy for long. The page's API, and the messages it sends today, don't change.

**Why not paint from the page out of the shared memory.** It would work, and could come later as an option. But `putImageData` copies, `ImageData` can't view a `SharedArrayBuffer`, and moving the canvas would change the page's side of [browser-gfx](epoch-0/browser-gfx.md). The host Worker paints from the same memory, with the same code it has now.

**Why `Atomics.waitAsync` under JSPI and not `Atomics.wait`.** An executor that waits synchronously can't take messages, and it needs the JIT's modules, which only arrive by `postMessage`. A synchronous wait would be faster to wake; if the measurements show wake latency matters, an executor can spin briefly, then wait synchronously when no JIT batch is pending.

**Why split mode, and not today's one Worker, without isolation.** Many embedders (GitHub Pages, for one) can't set the headers, and a machine that works everywhere matters more than one that's fast in some places. Today's one Worker would keep the freeze class there; split mode removes it, with the host Worker's code shared with shared mode. Its cost is a copy of the changed pixels every 16 ms while the screen changes, and a message, not a call, for each op, which today already waits for the event loop.

**What split mode can't do.** Without shared memory, Workers can only post messages. A process could still run in a Worker of its own, with its address space in that Worker's memory and system calls posted to a kernel Worker with each buffer copied, but that's the kernel-in-a-Worker design above, at about 44 µs a call plus copies. Threads of one process (Bun's GC threads, say) share an address space, so they'd stay on one Worker anyway: it would help `make -j` and pipelines, and not the Claude Code boot. Split mode gives up parallelism without isolation rather than build that.

**Making isolation easier, rather than avoiding it.** Chrome's `Document-Isolation-Policy` header isolates one document without COOP and COEP's effects on popups and cross-origin resources, but it's still a header and Chromium-only. A service worker can add the COOP and COEP headers on hosts that can't, such as GitHub Pages, at the cost of a reload on the first visit.

**Why cap N.** Each executor is an instance and a table copy, and an executor more than the host's free cores only adds hand-offs. The cap is a guess until measured.

## Compatibility

- **`createMachine`.** Takes `cpus`, which becomes `--cpus`, and defaults as above, and the machine reports `cpus` and `shared`. Everything else, and the page-to-Worker messages, are unchanged.
- **Embedders.** Multiple executors need `Cross-Origin-Opener-Policy: same-origin` and `Cross-Origin-Embedder-Policy: require-corp` (or `credentialless`) on the page and its Workers' scripts; cross-origin archives then need CORS or `Cross-Origin-Resource-Policy`. WebSockets are unaffected. Pages without them get split mode. The demo's GitHub Pages deployment can't set headers, so it gets split mode unless it uses a service worker that adds them.
- **`h9-node`.** Runs executors on `worker_threads`, which always share memory, so the integration suite can run either mode: shared by default, and split with a flag, so both are tested.
- **The guest.** Sees N CPUs in shared mode, as natively, and one in split mode, as today.
- **`spec/host-web.md`.** Its Threads, OS layer, `std.Io`, and Hosts rows change.
- **The namespace kernel** (`h9ns.wasm`) is untouched; it keeps its own Worker and build.

## Security

None for the guest's reach: the policy, the namespace, and the WebSocket and port paths are the same, and the JavaScript objects stay in one Worker. Cross-origin isolation is a stricter page, not a looser one. Shared memory between Workers of one machine is the shared memory the native executors already have, and the scheduler's hand-off test (a process resumed with another's registers or address space) covers the same failure here.

## Done criteria

- [ ] In split mode, rio and acme repaint while a guest process spins (`while(){}` in rc), in headed Chrome, on a page without cross-origin isolation.
- [ ] `zig build integration -Dweb` passes in split mode, and in shared mode with one executor and with four.
- [ ] In shared mode, rio and acme repaint and take input while a guest process spins, in headed Chrome, with four executors.
- [ ] Claude Code's boot to "Not logged in" (the fastclaude harness) in Chromium, in split mode and in shared mode with four executors, with `BUN_JSC_useConcurrentGC` on and off.
- [ ] One h9.wasm runs a machine in split mode on a page without isolation and in shared mode on one with it.
- [ ] A case that runs many processes on four executors, each checking its own registers and memory after every system call `[web-executors]`.
- [ ] A JIT case that invalidates a page with a hot region while another executor is running it `[web-executors]`.

## Implementation

1. **Split mode, on today's build.** The host Worker and one executor Worker: ops as messages, the non-waiting requests, posted dirty rectangles, and `GfxHost` in the host Worker. The JIT and the WASI tree move to the executor unchanged. This removes the freeze class on every page, and replaces #401's timer.
2. **The shared-memory build**, run in split mode: real atomics and locks, and the integration suite green. This changes no behavior, and is the riskiest step for LLVM's TLS, Asyncify, and wasm exception handling together.
3. **Shared mode with one executor**: the posted memory, painting from it, and the WASI tree in a `SharedArrayBuffer`.
4. **N executors**: run queues in the shared memory, stealing, and the JIT's install count and drop acknowledgments. `h9-node` on `worker_threads`.
5. **Measure** (the fastclaude boot, a shell loop, and a `make -j`), set the default N and the cap, and update `spec/host-web.md`.

## Open issues

- **Wake latency.** `Atomics.waitAsync` resolves through the event loop, so a cross-executor unpark costs more than the 29 µs measured with synchronous waits. How much, and whether a pipe ping-pong between two processes on two executors is slower than on one, needs a measurement after step 4; keeping a woken task on the waker's executor may be the answer.
- **Memory.** Each instance has its own globals, TLS block, and table, and each executor Worker its own V8 heap. The per-executor cost needs measuring, and so does growing a shared memory toward 4 GiB on 32-bit browsers or with many machines on a page.
- **JIT drops under pressure.** If one executor is slow to acknowledge drops, slots aren't reused; the table may need to grow more than it does today.
- **Browsers.** JSPI is the existing requirement. Chromium has `Atomics.waitAsync`; where an engine with JSPI lacks it, an executor can fall back to a synchronous wait with a short timeout and turn its event loop between waits.
- **The demo.** Whether the GitHub Pages demo should take a header-adding service worker, or move to a host that sets the headers.

## Updates

**Dec 3, 2026.** Step 1, split mode on today's build, is on `web-executors`. The executor posts the dirty rectangle from `gfx_flush`, from a timer, and from `idle`, which a busy guest calls every `turn_ms`, rather than from hcpu's budget check, so h9.wasm doesn't change; a guest that draws once and then spins has its change posted within about 10 ms of the 16 ms mark. `h9-node` keeps the host side and the executor in one thread by default, joined by calls through the same `HostLink`, and runs the executor in a `worker_threads` Worker with `H9_NODE_SPLIT=1` (`zig build integration -Dweb -Dweb-split`), so the integration suite covers the messages before shared mode lands.
