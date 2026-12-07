# Developing h9

Building, testing, and releasing h9, and where things are in the tree. The
[manual](MANUAL.md) is for using h9, [SPEC.md](SPEC.md) describes how it
works, and [design/](design/README.md) is how changes to it are proposed.
[AGENTS.md](AGENTS.md) has the conventions for changing the code.

## Setup (macOS arm64)

Requires Zig 0.17.x and Xcode (for the macOS SDK and `codesign`).

```sh
. scripts/env.sh               # Zig cache and tools live in .local/ (gitignored); puts zig-out/bin (h9) on PATH
./scripts/fetch.sh             # 9front source at the pinned release, 9front arm64 image, prebuilt Unicorn (zig build lockstep's oracle), and the Alpine roots into .local/ (or name parts: fetch.sh iso386, fetch.sh alpine-amd64)
zig build mkroot               # extracts the 9front root tree into .local/9front/root (~1 min, ~250 MB)
```

`zig build mkroot` ([tools/mkroot.zig](tools/mkroot.zig)) boots the pinned
image headless in QEMU (`brew install qemu`), tars the file system out onto a
scratch disk, and unpacks it into `.local/9front/root-<release>`, with
`.local/9front/root` linked to it. The image itself isn't modified. It's the
host-tree root h9 serves as `/`. Boot kernels, `/sys/doc`, and `/sys/src` are
left out; pass `--src` to keep `/sys/src`, which
[self-hosting](design/epoch-0/self-host.md) needs. Options go after `--`:
`zig build mkroot -- --src`.

The tree has the host's architecture's binaries unless `--arch` names
others (`--arch arm64`, `--arch 386,amd64`). The image's binaries are arm64;
`/386` and `/amd64` are filled by cross-compiling `/sys/src` inside h9
(`objtype=386 mk install`), which takes a built `zig-out/bin/h9` (or `$H9`).
Each architecture takes a few minutes on an arm64 hypervisor, but about an
hour on the emulator, which x86\_64 hosts need because the compilers are
arm64. On an existing tree it builds the host's architecture only if it's
missing, and what `--arch` names again. `zig build integration -Darch=386`
then runs the integration cases with the 386 binaries on the emulator.

Pinned upstream versions are in [scripts/pins.sh](scripts/pins.sh).

drawterm is committed under `third_party/drawterm` as a squashed git subtree,
so a fresh checkout builds without network access. To move to a new upstream
revision, bump `DRAWTERM_REV` and run `./scripts/vendor-drawterm.sh` on a
clean tree; it merges upstream into the subtree and keeps our local changes.

### Linux (KVM)

On Linux, h9 uses KVM ([kvm](design/epoch-0/kvm.md)) on arm64 and x86\_64. It
needs read and write access to `/dev/kvm`, usually through the `kvm` group
(`sudo usermod -aG kvm $USER`, then log in again), and inside a VM, nested
virtualization. `h9 --check` says which is missing. `zig build mkroot` needs
`qemu-system-aarch64`, `qemu-img`, and `bsdtar` (Debian and Ubuntu:
`qemu-system-arm qemu-utils libarchive-tools`). KVM runs the host's
architecture, so on x86\_64 the root needs `/amd64`, which `zig build mkroot`
builds there by default, with h9's emulator running the tree's arm64
compilers:

```sh
zig build                              # h9, with hcpu built in
zig build mkroot                       # /amd64 on x86_64 hosts
zig build integration -Darch=amd64     # the cases on KVM and hcpu
```

The KVM engine blocks `SIGRTMIN + 1` in the threads that run vCPUs and uses
it to kick them; an embedder must leave it to h9.

### Linux without KVM (sud)

On x86\_64 and arm64 Linux hosts without a usable KVM (containers, CI, and
cloud VMs without nested virtualization), h9 can run binaries of the host's
architecture on the sud engine
([native-backend](design/epoch-0/native-backend.md)): guest code runs
directly on the host CPU in a small stub process per address space (with a
thread per thread of a Linux program), and the kernel turns every guest
syscall into a signal the stub hands to h9. On x86\_64 that's Syscall User
Dispatch (Linux 5.11 or later), with a seccomp filter behind it; arm64
Linux has no Syscall User Dispatch, so there the seccomp filter traps them
itself, and the host needs 4 KiB pages and 48-bit addresses. It's built into
every Linux x86\_64 and arm64 `h9`, but since it shares h9's process and
isn't a security boundary, `auto` never picks it: it takes an explicit
`--engine sud`. Compute runs at native speed, many times faster than the
emulator. Before using it, h9 checks that a guest syscall traps with each
of a list of syscall numbers (in AX, or X8 on arm64), and `h9 --check` says
why it can't run where it can't. A root built on such a host (or unpacked
from the release's amd64 ISO) runs the integration cases quickly:

```sh
zig build integration -Darch=amd64 -Dengines=sud   # -Darch=arm64 on an arm64 host
```

`-Dengines` picks the engines the cases run on (by default every one built
in that runs here), and the Go cases run on sud when it's among them.

## Build

```sh
zig build          # builds and ad-hoc signs zig-out/bin/h9 with h9.entitlements
zig build test     # unit tests, and the engine tests on every engine built in (not the integration cases)
zig build kern     # compiles drawterm's kern and the libraries it uses, with the parts ported to Zig (src/kern/port.zig)
zig build kern-test  # the ported kernel's own cases (src/kern/*.zig), on the native namespace kernel; zig build test runs them too
zig build sched-test  # the scheduler's kernel stacks and park and resume (src/kern/sched/), with no kernel or engine; compiled only for a -Dtarget the host can't run, and for wasm32 run through Asyncify under Node if Binaryen's wasm-opt is on PATH; zig build test runs them too
zig build embed    # builds docs/embedding/embed.zig, the embedding guide's example, as zig-out/bin/embed
zig build integration  # real 9front binaries from the root tree through the h9 CLI
zig build proposal -Dp=baseline  # one proposal's demos, web cases, and integration cases, by slug
zig build conformance            # tests/conformance/ns.rc on h9, against 9front's transcript; -- --oracle records that under QEMU
zig build design -- check        # validate design/, the test tags, and links to design/ (also list, ready, new, propose, log, sign, archive)
zig build mkroot -- --src        # build the root tree from the pinned image (also --force, --arch arm64,386,amd64)
zig build slim     # 9box, 9front's commands as one multi-call binary, and a slim root around it in .local/9front/slim-<release>-<arch>
zig build web      # the web host into zig-out/web (h9.wasm, h9-web.js, h9-node, the demo page)
zig build integration -Dweb   # the integration cases through h9-node on h86 (Node 24 or later); -Darch=arm64 for ha64
zig build integration -Dweb -Dweb-split  # the same, with h9-node's executor in its own Worker and ops as messages (split mode)
zig build web-test # the demo page, the canvas cases (tests/web/gfx.mjs), and the namespace kernel's machine cases (tests/web/nskernel-browser.mjs), in Chromium with Playwright, and hcpu-web
zig build nskernel # the namespace kernel into zig-out/nskernel (h9ns.wasm, h9ns.js, libh9ns.a, h9ns.h); -Dnskernel-hostfs keeps #U natively
zig build nskernel-test  # its cases: tests/nskernel.zig on the native library, then tests/web/nskernel.mjs under Node 24 or later (skipped on an older Node)
zig build libh9     # libh9, h9 behind a C ABI, into zig-out/libh9 (libh9.so, .dylib, or h9.dll, and h9.h)
zig build libh9-example  # docs/embedding/hello.c on libh9, as zig-out/bin/libh9-hello; zig build test runs it
zig build hcpu-web # the wasm emitter's suite (tests/jit/suite.mjs) in Chromium
zig build x86-jit  # h86's [hcpu] cases (tests/x86.zig) on T0 and T1; zig build hcpu runs them too
zig build x64-jit  # hx64's [hcpu] cases (tests/x64.zig) on T0 and T1; zig build hcpu runs them too
zig build -Dhcpu-debug  # src/engine/hcpu/interp and src/engine/hcpu/jit built Debug too (by default they're ReleaseFast in a Debug h9)
zig build clean    # removes zig-out and .zig-cache (not the fetched .local tree)
```

`zig build slim` builds [9box](design/epoch-0/multicall.md) inside the h9 it
just built, against the root tree: 9front's own commands, compiled from the
pinned source with their globals renamed so they share one link, chosen by
the name they run as: the 44 commands basic operation needs.
`-Dslim-links=hard` (hard links to `9box`, the default) or `stub`
(`#!/bin/9box -!` files, for trees without hard links), and `-Darch`;
`-Dslim-links=copy` builds nothing and makes `slim-copy-*` with the same
commands copied from the root, to measure the box against
([tests/fixtures/multicall/execloop.rc](tests/fixtures/multicall/execloop.rc)).
It needs `/sys/src`, from `zig build mkroot -- --src` or the checkout
`fetch.sh` makes, and takes a few minutes on the emulator. The tree is
`9box`, its links, `rcmain`, and the mount points, and runs with
`h9 --dir .local/9front/slim-11952-arm64`. The `[64]` cases use it, and skip
without it.

`zig build` embeds the same trees as h9's
[built-in root](design/epoch-0/builtin-root.md), `#Hroot`, which h9 uses when it
finds no root tree, so `h9 --rc 'ls'` works with nothing but the binary. It
takes `slim-<release>-<arch>` for each architecture the build runs (the
target's, `amd64`, and `386`) from
`-Dbuiltin-root` (default `.local/9front`). An architecture without a tree
for the pinned release gets the built-in root's directories only, and
`zig build` warns; `-Drelease` fails instead.

h9's own guest commands, the rc scripts in [src/guest/](src/guest), are
embedded in the binary and served by `#H`. Only rc scripts and data go there:
the build fails on an executable that doesn't start with `#!/bin/rc`. Debug
builds also serve the test-only scripts in `tests/fixtures/guest/` for the
integration cases; release builds don't (`-Dguest-test` overrides it).

### The emulator, and Windows

The hcpu engine is h9's own CPUs ([hcpu](design/epoch-0/hcpu.md)): ha64
for arm64, h86 for 386, and hx64 for amd64, each with a JIT (T1) and an
interpreter (T0). It's MIT and always built in on arm64 and x86-64
targets, so every `h9` has it, and `-Dno-jit` builds the interpreter
alone. There's no other emulator to build ([retire-unicorn](design/epoch-0/retire-unicorn.md)). `H9_HCPU_TIER=t0` or `t1` picks a
tier at run time, for tests:

```sh
zig build                                        # h9, with hcpu
zig build -Dtarget=aarch64-linux-musl            # Linux arm64 (also x86_64-linux-musl, and the Windows targets)
zig build test                                   # tests/engines.zig on T1 and on T0, and the CPUs' own cases
zig build integration -Dengines=hcpu             # the integration cases on hcpu
zig build integration -Dengines=hcpu -Djit-check # every compiled region checked against T0
zig build bench                                  # compute and syscall speed, hcpu against the hypervisor
zig build bench -- syscall --engine hcpu --arch arm64  # only those system call rows (also compute, loop, linux, --repeat N)
zig build bench -- linux --json out.json         # the Linux system call rows, and every row's median as JSON
```

`zig build bench` also runs `tests/bench/linux.c`, a static Linux program,
on every engine that runs Linux programs: start time, `getpid`, open and
close, `stat` of a host file and of a path in memory and the difference
between them (the policy check, with 64 more rules than the default),
file creation, pipe and futex ping-pong, fork and wait, fork and
exec, and thread start. `--json FILE` writes each row's median and fastest
run. The [bench workflow](.github/workflows/bench.yml) runs it by hand, and
its comments say how to run it daily on dedicated hosts and keep the
results on a `bench-results` branch.

The Linux releases are built for musl, so check a change to the host's
C, or to what translate-c sees of it (`src/host/libc.h` and
`src/kern/port.h`), on a musl build too: `zig build test
-Dtarget=x86_64-linux-musl`, then `zig build integration
-Dtarget=x86_64-linux-musl -Darch=amd64 -Dengines=sud -Dfilter=linux`
for the Linux cases in the Alpine root. The
[ci workflow](.github/workflows/ci.yml)'s `musl` job runs both.

Unicorn is kept as a test oracle only: `zig build lockstep`
([tools/lockstep.zig](tools/lockstep.zig)), and the fuzzers' lockstep
mode, check T0 against it an instruction at a time. They link the
prebuilt library that `scripts/fetch.sh unicorn` fetches, for macOS arm64
and Linux arm64 and x86\_64 (built for musl there), and `zig build
lockstep` fails with that hint without it. It's GPLv2, so nothing else
links it. kern builds for Windows with drawterm's win32 files, so h9.exe
runs programs on the emulator, and host paths are `/C:/...` in `#U`. On
Windows x86\_64, h9.exe also has the WHP engine ([whp](design/epoch-0/whp.md)):
it needs the Windows Hypervisor Platform feature (Settings >
Optional features, or `DISM /Online /Enable-Feature
/FeatureName:HypervisorPlatform`, then restart), and loads
`WinHvPlatform.dll` only when it's used, so h9.exe still starts, and `auto`
falls back to the emulator, without it.

### Graphics

`-Dgfx` picks the GUI backend for `--gfx` ([gfx](design/epoch-0/gfx.md)):
drawterm's Cocoa on macOS and Win32 on Windows by default, `headless` on
Linux. `-Dgfx=x11` builds the X11 backend for Linux, which links the host's
libX11 (and needs the libXt headers), so it builds natively against glibc,
not for a musl target. The headless screen, a screen in memory for
`--gfx=headless` ([headless-screen](design/epoch-0/headless-screen.md)), is linked
into every build with graphics; `-Dgfx=headless` is a build with only it.
`-Dgfx=none` leaves graphics out. The engine tests use the `-Dgfx` build's
headless screen, or a headless-only build with `none`, so `zig build test
-Dgfx=x11 -Dtarget=x86_64-linux-gnu` runs the `[gfx]` cases beside a
window backend. `zig build web`
always builds `web`, the web host's canvas backend
([browser-gfx](design/epoch-0/browser-gfx.md)), unless `-Dgfx=none` leaves it
out.

On the native screens, devdraw's flushes can go through the presenter
([gpu-screen](design/gpu-screen.md)), which uploads the damaged rows into a
GPU texture and presents it. `H9_PRESENT` in the environment picks its
device: `ref`, the reference device, which keeps the texture in host
memory and needs no GPU; `dawn`, Dawn's device, in a build linked with Dawn;
or `off`. Unset is Dawn where it's built and finds an adapter, and the
backend's own flush otherwise. `zig build present` runs the screen's engine
cases through it, on Dawn's device when Dawn is linked in and on the
reference device otherwise. Without a GPU, Dawn runs on Vulkan through
SwiftShader or lavapipe (`VK_ICD_FILENAMES`), and `H9_GPU_BACKEND` (`vulkan`,
`metal`, or `null`) picks the backend. The step uses SwiftShader from
`/opt/swiftshader-llvm-fast` when nothing else is named, since lavapipe's
adapter prints warnings that fail a test run. `-Dgpu=dawn` builds in the
presenter's Dawn device with the GPU device's Dawn, below.

### GPU

`-Dgpu` picks the backend behind the GPU device, `#G`
([gpu-device](design/gpu-device.md)), whose C interface is
`src/gpu/h9gpu.h`. `echo` (the default) is `src/gpu/echo.c`, which needs no
Dawn and hands every frame back, so the device's own cases (tagged
`[gpu-device]`, with the Linux fixture `tests/fixtures/linux/gpu.c`) run in
any build; `dawn` is Dawn's wire server; `none` builds the device but makes
`--gpu` fail. `zig build proposal -Dp=gpu-device` runs the cases, which need
the Alpine root (`scripts/fetch.sh alpine-<arch>`).

The GPU device ([gpu-device](design/gpu-device.md)) links Dawn, pinned
by `DAWN_REV` in `scripts/pins.sh`. `scripts/fetch.sh dawn` clones
Dawn's source at the pin with its dependencies into `.local/src/dawn`,
and unpacks the host's prebuilt libraries into `.local/dawn/<target>`
from `$H9_DAWN_DIST`. `scripts/dawn-build.sh` builds those libraries
from the source with Zig's clang and libc++ (about 15 minutes on 4
cores), so they link into h9 with no other C++ runtime; C++ that
uses them is compiled `-std=c++20 -fno-rtti`, as Dawn is. On Linux,
Dawn's Vulkan backend needs a glibc target and a Vulkan driver:
Mesa's lavapipe or SwiftShader, chosen with `VK_ICD_FILENAMES`.
`zig build gpu-dawn-test` runs the Dawn server's host tests
(`src/gpu/dawn/server_test.cpp`) with Dawn's wire client in the same
process; `H9_GPU_BACKEND=vulkan` or `null` picks the adapter, and Null
validates but doesn't execute, so the readback cases need Vulkan.

`zig build gpu-client` builds the guest's `webgpu.h`, `libwebgpu_h9.so`
(`src/gpu/client`), from Dawn's source in `.local/src/dawn` (or
`-Ddawn-src`): Dawn's wire client, with a transport that frames its
commands onto `/dev/gpu/N/wire` (or `/9/dev/gpu` from Linux), checks the
revision on `clone`, and reads the server's frames on a thread of its own.
Dawn's generators need Python 3 (`-Dpython`). It builds for amd64 and
arm64, against glibc (2.28 and later) and musl, with libc++ linked in, into
`zig-out/gpu-client/<arch>-<libc>/`, beside a copy named
`libwebgpu_dawn.so` and four test programs: `clear` (a texture cleared
and read back), `compute` (a compute shader's result read back),
`bigwrite` (an 8 MiB `writeTexture` read back), and `share` (two
connections handing a texture back and forth,
[gpu-sharing](design/gpu-sharing.md)). `include/h9gpu_client.h` declares
the library's own calls, for the device's other `ctl` commands. `share`
needs a Vulkan driver that exports semaphores, which lavapipe doesn't, so
its case uses SwiftShader (`H9_TEST_SHARE_ICD`, default
`/opt/swiftshader-llvm-fast/vk_swiftshader_icd.json`) and skips without it. The integration cases run
those from the Alpine root with `--gpu`, and skip unless h9 is built with
`-Dgpu=dawn` and `zig build gpu-client` has run:

```sh
zig build gpu-client
VK_ICD_FILENAMES=/opt/lavapipe/lvp_icd.json \
  zig build integration -Dgpu=dawn -Dtarget=x86_64-linux-gnu.2.31 -Dpending -Dfilter=gpu-device
```

On the web host ([gpu-web](design/gpu-web.md)), `#G`'s backend is
`src/gpu/web/backend.c`, which hands frames to Dawn's wire server built
with Emscripten against emdawnwebgpu (`src/gpu/web/server.cpp`), running in
the machine's host Worker (`src/web/gpu.js`). `zig build gpu-web` builds it
into `zig-out/web/gpu/` with `src/gpu/web/build.sh`, from Dawn's source at
the pin; it needs an Emscripten SDK (`em++` on `PATH`, or `EMSDK`), and
caches Dawn's generated code and emdawnwebgpu's build in
`.local/cache/gpu-web`. `zig build web-gpu-test` runs `tests/web/gpu.mjs`,
`clear`, `compute`, and `bigwrite` from gpu-client's arm64 musl build in the
arm64 Alpine root on ha64, in headless Chromium with SwiftShader's WebGPU
(`H9_TEST_GPU` sets other Chromium flags), and skips without its parts:

```sh
scripts/fetch.sh dawn alpine-arm64
zig build web gpu-web gpu-client
zig build web-gpu-test
```

The library looks for the device at `$H9_GPU`, `/dev/gpu`, then
`/9/dev/gpu`. `H9_GPU_DEBUG=1` logs each frame to standard error, and
`H9_GPU_FLUSH=all` sends commands after every call instead of only after
the ones a program can wait on (submits, `Async` calls, `ProcessEvents`,
and `WaitAny`). `H9_GPU_DEBUG=2` also logs every call by name, and how long each
`WaitAny` took. A queue's `OnSubmittedWorkDone` is answered in the guest,
without a round trip, while no submit is outstanding (the library asks
for each submit's work done as it sends it, so it knows);
`H9_GPU_LOCAL_DONE=0` sends every one to the server.

`H9_GPU_PROFILE=1` prints a profile every three seconds. Set in h9's own
environment, the server prints its time decoding and running commands
(with submits, command buffers, bind groups, and buffer writes broken
out), its time in `ProcessEvents`, how busy the GPU's queue was, how
long a submit took to finish, and how long the queue sat empty before
a submit. Set in the guest's (`--env
H9_GPU_PROFILE=1`), the library prints its time in calls, writing to the
device, and waiting, and the time from a wait's end to the next submit.
On lavapipe, for example, llama.cpp's generation
shows the GPU busy 92% of the time and the server's own work at 2%.
`H9_GPU_PROFILE=timeline`, in both, also logs each frame, submit, wait,
and finished submit as an `h9tl` line with its host time, for following
one token through the guest and the server.
`H9_GPU_UNSAFE=1`, also in h9's environment and for measuring only,
gives devices the toggles llama.cpp asks for natively
(`disable_robustness`, `disable_workgroup_init`, and
`disable_polyfills_on_integer_div_and_mod`), which let a guest's shaders
read outside their own buffers.
Time the GPU path with a release h9 (`-Doptimize=ReleaseSafe` or
`ReleaseFast`): a Debug h9 takes about four times as long to hand a guest
a 600 KB readback.
Two more switches in h9's environment are for comparing against the
default. `H9_GPU_COPY=dawn` copies mapped buffers with Dawn's own
transfer service, which copies through volatile memory a byte at a time,
instead of h9's, which uses `memcpy`. On the Mac,
`H9_GPU_SPONTANEOUS=0` turns off Metal's spontaneous callbacks, so a
finished submit or map waits for the device's next tick. Elsewhere
they're always off, because they cost the device more ticks.

`zig-out/gpu-client/include` also has `webgpu/webgpu.h` and
`webgpu/webgpu_cpp.h` at the pin, for building guest programs against
the library. Programs written for native Dawn work unchanged: the
library takes Dawn's toggle descriptors out of their instance, adapter,
and device requests (h9's server drops a guest's toggles anyway), and
reports `ImplicitDeviceSynchronization`, which its one lock around every
call makes true but which Dawn Wire never passes through.

`scripts/llama-gpu-demo.sh` is the device's demo: it builds llama.cpp
(`LLAMA_CPP_REV` in `scripts/pins.sh`, `scripts/fetch.sh llama`) for the
Alpine root with ggml's WebGPU backend over `libwebgpu_h9.so`, then runs
`llama-bench` and a greedy completion in the guest with and without
`--gpu`, and prints tokens per second for both. It takes a GGUF model,
or downloads Qwen2.5-0.5B-Instruct, or, where it can't, writes one of
the same shapes with random weights (`scripts/llama-random-gguf.py`).
`test-backend-ops -b WebGPU`, built beside them in
`.local/llama/<arch>/run`, checks each of ggml's operations on the
device against the CPU's.

### Vulkan driver

The guest's Vulkan driver ([vulkan-driver](design/vulkan-driver.md)),
`libvulkan_h9.so`, is a Mesa driver in `src/gpu/vulkan/driver`, on Mesa's
Vulkan runtime at `MESA_REV` (`scripts/pins.sh`), with
`src/gpu/vulkan/mesa.patch` adding it to Mesa's build. It translates
SPIR-V to WGSL with `libh9_tint.so` (`src/gpu/vulkan/tint`), Tint behind a
C API, built in Dawn's tree. For now it's developed on the Linux host
against native Dawn rather than in a guest: `scripts/vulkan-driver.sh`
builds Dawn at the pin with Tint's SPIR-V reader, then Mesa with the
driver, into `.local/vulkan-driver`, and prints the `VK_DRIVER_FILES`
that picks it. Dawn needs a Vulkan driver of its own beneath it, such
as lavapipe:

```sh
scripts/fetch.sh dawn
scripts/vulkan-driver.sh
export VK_DRIVER_FILES=.local/vulkan-driver/mesa/src/h9/driver/h9_devenv_icd.x86_64.json:/usr/share/vulkan/icd.d/lvp_icd.json
vulkaninfo --summary
vkcube --gpu_number 0
```

`src/gpu/vulkan/test` has programs that check the driver against
lavapipe: `compute` (a compute shader with push constants over storage
buffers), `uniforms` (16 uniform buffers in one stage, more than
WebGPU allows), `provoking` (flat shading with each provoking vertex
mode and topology, triangle fans included, written as a PPM to compare
with lavapipe's), and `xfb` (transform feedback captures across
topologies, resumed from counter buffers, and overflowing, with stream queries, printed to
compare with lavapipe's). Build their shaders with `glslangValidator -V`.
`H9VK_DEBUG=1` prints each shader's WGSL.
`src/gpu/vulkan/test/deqp-subset.py` runs the driver's dEQP-VK subset from
a build of the Vulkan CTS (`deqp-vk`), with `H9_ICD` naming the driver's
manifest, and writes each case's result as JSON.

`zig build vulkan-driver` cross-compiles the driver for the guests:
amd64 and arm64, against glibc (2.28 and later) and musl, into
`zig-out/vulkan-driver/<arch>-<libc>/`, which holds `libvulkan_h9.so`,
its manifest `h9_icd.<cpu>.json` (naming `/usr/lib/libvulkan_h9.so`), and
`libh9_tint.so`. The driver finds `libh9_tint.so` and `gpu-client`'s
`libwebgpu_h9.so`, which it builds too, beside itself. Tint builds from
the same Dawn checkout as `gpu-client` (`-Ddawn-src`), with
`src/gpu/vulkan/tint/tint.patch` applied as `scripts/vulkan-driver.sh`
does, and SPIRV-Tools' tables from `src/gpu/vulkan/tint/gen_spirv_tools.py`.
`src/gpu/vulkan/tint/sources.txt` lists the files Dawn's CMake build
compiles for the library; after moving the Dawn pin, regenerate it from
`ninja -C .local/vulkan-driver/dawn -t commands h9_tint`. The driver
builds from Mesa at the pin (`scripts/fetch.sh mesa`, or `-Dmesa-src`),
with `mesa.patch` applied, by Meson with zig cc as its cross compiler
(`src/gpu/vulkan/mesa-cross.sh` and `zigcc.sh`), without libdrm, in
`.local/vulkan-driver/cross/<arch>-<libc>` so rebuilds are incremental.
The musl builds have Wayland and X11 WSI (`VK_KHR_wayland_surface`, and
`VK_KHR_xcb_surface` and `VK_KHR_xlib_surface`, presenting with
`xcb_put_image`, through Xwayland under h9wl) when h9wl's Alpine roots are
there (`scripts/fetch.sh gui`), built against their libwayland-client,
libxcb, and libX11, and are headless otherwise, as the glibc builds are.
`mesa.patch` gives Mesa's Wayland WSI a path for `h9_gpu_buffer_v1`: where
the compositor offers it, each swapchain image is a texture exported with
gpu-sharing's `export`, handed to h9wl with `end` at present and taken
back with `begin` at acquire, so frames reach the screen with no copy.
Elsewhere, or with `H9VK_NO_SHARE=1`, Wayland swapchains present through
`wl_shm`. The musl builds also have `wlvk`, a Vulkan Wayland client
(`src/gpu/vulkan/test/wlvk.c`) linked to the driver beside it with no
loader, which `zig build present` runs on h9wl with that directory as a
layer on the root, when it's built. It needs meson, ninja, pkg-config,
glslang, and Python 3 with Mako on the build machine, and for Wayland a
wayland-scanner of the roots' version (or a Linux build machine that can
run the root's own):

```sh
scripts/fetch.sh dawn mesa gui
zig build vulkan-driver
```

To run it in a guest, put `libvulkan_h9.so`, `libh9_tint.so`, and
`gpu-client`'s `libwebgpu_h9.so` in a root's `/usr/lib`, and the
manifest in `/usr/share/vulkan/icd.d`, with Alpine's `vulkan-loader`;
then run h9 with `--gpu`. vkcube (`vulkan-tools`) under h9wl, with
`zig-out/h9wl/amd64-musl` copied to the root's `/opt/h9wl` and lavapipe on
the host:

```sh
VK_ICD_FILENAMES=/opt/lavapipe/lvp_icd.json zig-out/bin/h9 --engine sud --gfx=headless --gpu \
  --dir root:#L /bin/sh -c 'export XDG_RUNTIME_DIR=/tmp/xdg; mkdir -p $XDG_RUNTIME_DIR; \
  chmod 700 $XDG_RUNTIME_DIR; cd /opt/h9wl && ./h9wl -- vkcube --wsi wayland'
```

Chromium composites on the GPU through the driver only on X11, through
Xwayland (`h9wl --xwayland`, with `DISPLAY=:0`): with
`--ozone-platform=x11 --use-gl=angle --use-angle=vulkan
--ignore-gpu-blocklist --disable-gpu-sandbox`, `chrome://gpu` shows
compositing as hardware accelerated. On Wayland, Chromium's GPU process
has no Wayland connection and draws its window only into buffers from a
GBM device, which needs a DRM render node the guest doesn't have, so it
composites on the CPU and uses the driver only for WebGL.

### Wayland

h9wl, the Wayland compositor for Linux guests
([wayland-compositor](design/wayland-compositor.md)), is C in `src/h9wl/`
on libwayland-server, rendering with `webgpu.h`: `main.c` has the display,
surfaces, shells, and output, `render.c` the WebGPU renderer and scanout,
`input.c` the seat, Plan 9's mouse and keyboard, and the clipboard, and
`xwayland.c` starts Xwayland. The protocol code in `src/h9wl/proto/` is
`wayland-scanner`'s, from wayland-protocols 1.45, checked in.

`gpubuf.c` is `h9_gpu_buffer_v1`, whose XML is
`src/h9wl/protocol/h9-gpu-buffer-v1.xml`.

`scripts/fetch.sh gui` makes h9wl's Linux roots, `.local/linux/gui-amd64`
and `gui-arm64`: each Alpine root with Wayland's and xkbcommon's libraries
and headers, Xwayland, and xterm unpacked over a copy of it, pinned in
`GUI_AMD64_PKGS` and `GUI_ARM64_PKGS`. `zig build h9wl` builds `h9wl` and
its test clients `wlfill` (a `wl_shm` window that reports its input and
clipboard) and `wlgpu` (two exported textures through `h9_gpu_buffer_v1`)
for amd64 and arm64 musl against those roots and `zig build gpu-client`'s
`libwebgpu_h9.so` (or `-Dgpu-client=DIR` and `-Dgpu-client-arm64=DIR`),
into `zig-out/h9wl/amd64-musl/` and `arm64-musl/` beside a copy of the
library, and the layers `zig-out/h9wl/h9wl-amd64-musl.tar.gz` and
`h9wl-arm64-musl.tar.gz`. `zig build present` on a `-Dgpu=dawn` build runs
its cases, tagged `[wayland-compositor]`, on the headless screen, for the
host's architecture (amd64 with sud on x86_64 Linux, arm64 on the
hypervisor on arm64 hosts), when that directory and the root are there;
the `h9_gpu_buffer_v1` case needs SwiftShader on Linux, as gpu-sharing's
does, which `zig build present` picks when `VK_ICD_FILENAMES` isn't set,
and skips on macOS, which has no texture sharing yet:

```sh
scripts/fetch.sh gui
zig build gpu-client
zig build h9wl present -Dgpu=dawn -Dtarget=x86_64-linux-gnu.2.31
```

Since it's ordinary `webgpu.h`, h9wl also builds on a Linux host against
Dawn's static library and the host's libwayland-server, where
`--offscreen --dump FILE.ppm` shows what it draws, and Weston's demo
clients and Xwayland can connect to it. `H9WL_DEBUG=1` logs uploads and
scanout events, and a crash prints the faulting address's offset in
`h9wl`, for `addr2line -e zig-out/h9wl/amd64-musl/h9wl` (or `arm64-musl`).

### Wine

`scripts/wine-root.sh` makes an Alpine amd64 root with Wine 11 in it, at
`.local/linux/wine-amd64`, for running Windows console programs
([Running Windows programs](docs/windows.md)). `winedraw`, the Wine
display driver over Plan 9 draw that gives Windows programs windows, and
the [Wine page](site/wine.html)'s browser demo are experimental and live on
the [`wine-draw` branch](https://github.com/progrium/hyper9/tree/wine-draw)
([wine-draw](design/wine-draw.md)).

### Web host

`zig build web` builds h9 for wasm32-wasi
([browser-host](design/epoch-0/browser-host.md)). It runs 9front's 386 binaries
on h9's own CPU (h86, with its wasm JIT tier), and needs JavaScript Promise
Integration (Chrome 137 or later, Node 24 or later). With a 386 root tree
(`zig build mkroot -- --arch 386`, linked or copied as
`.local/9front/root386`, or `-Dweb-root=DIR`) it also packs the demo page's
root archive, `root.h9a`, from the paths in `src/web/root.list`.
It's ReleaseFast whatever `-Doptimize` is; `-Dweb-optimize=ReleaseSafe` or
`-Dweb-optimize=Debug` builds it with runtime safety, for chasing a bug.

```sh
zig-out/web/h9-node --dir .local/9front/root386 --rc 'ls /bin | wc -l'   # the CLI under Node
zig-out/web/h9-node --url ws://localhost:8080/9p ls /    # over a WebSocket 9P server
(cd zig-out/web && python3 -m http.server)   # then open http://localhost:8000 for an interactive rc
zig build integration -Dweb -Droot=$PWD/.local/9front/root386
```

A 386 root for the archive can also come straight from the release's 386 ISO,
without cross-compiling: `scripts/fetch.sh iso386` fetches it, and
`zig build isoroot -- .local/9front/9front-<release>.386.iso .local/9front/root386`
([tools/isoroot.zig](tools/isoroot.zig)) unpacks it in about 20 seconds.
The tree works with `--dir` as it is: isoroot adds the kernel's mount points and
the empty `/mnt` and `/n` directories an install has (so the plumber, factotum,
and webfs can mount), and leaves out the installer's `dist/`.
That's how the [pages workflow](.github/workflows/pages.yml) builds the demo
and publishes it with the project page, [site/index.html](site/index.html),
to GitHub Pages. It runs on pushes to main that change `site/`, `src/web/`,
or `tests/web/`, and by hand (`gh workflow run pages`) for anything else.
`scripts/fetch.sh isoamd64` fetches the amd64 ISO the same way, which is how
the [ci workflow](.github/workflows/ci.yml) gets the amd64 root for the
integration cases on KVM and on sud. It also runs them on the web host,
over the 386 root, as `zig build integration -Dweb` does.

The demo page runs over a WebSocket 9P server with `?root=ws://…/9p`. The
integration run's WebSocket cases serve their roots from a native h9 on
the emulator.

The web host's only network is WebSockets: `#I` is masked, and `--net`
(outbound by default) binds `/net/ws` alone at `/net`. The browser does the
handshake, TLS, and proxies, so a `--url`'s `header=` and `ca=`, and `header` in
`ctl` are errors there, and `--net-allow` can't check what a name resolves
to. A page embeds a machine with
`createMachine({ root, memory, policy, terminal })` from `h9-web.js`, where
`root` is a root archive's URL or a `ws://` or `wss://` URL; each machine
runs in its own Worker.

## Tests

The demos and the integration tests use the root tree from
`zig build mkroot`, or `-Droot=DIR`. Without a tree, the integration tests
skip and only the hello demos run. Each case is tagged with the proposal it
proves (`test "echo [baseline]"`); cases for a proposal that isn't implemented
yet skip in `zig build integration` unless `-Dpending` is given, and
`zig build proposal -Dp=<slug>` runs one proposal's cases whatever its
status. Interactive cases run h9 on a terminal the test creates
([tests/term.zig](tests/term.zig): a pty, or ConPTY on Windows), so they need
no human and no `ssh -t`.

[tests/engines.zig](tests/engines.zig) runs small programs on every engine
built in and checks that each gives the same output and syscall trace.
[tests/integration.zig](tests/integration.zig) runs real binaries from the
root tree through `h9` itself, checking output and exit codes.
`zig build integration` splits the cases by a hash of their names into
one part for every two of the host's CPUs (from 2 to 8 parts) and runs
the parts at once; `-Dshards=N` picks another count, and `-Dshards=1`
runs them in one process. The test binary is built
Debug whatever `-Doptimize` says, which applies to h9. Each part lists only its own cases to the build
runner ([tests/runner.zig](tests/runner.zig), the integration cases' test
runner), so a part's skips are cases that skipped, not the other parts'
cases. A case that skips says why, and `-Dskips` prints each part's skipped
cases grouped by reason, such as a missing root, fixture, or server, a
proposal that isn't implemented, or an engine or host the case needs. `zig build test` likewise runs
[src/engine/hcpu/hcpu.zig](src/engine/hcpu/hcpu.zig)'s tests as four runs of one binary, split by name
(H9_TEST_ONLY, which tests/runner.zig reads).
`zig build install-tests` installs both, built for `-Dtarget`, as
`zig-out/bin/engine-tests` and `zig-out/bin/integration-tests`, to run in a
VM.

`zig build` also writes the test binaries `zig-out/fixtures/hello` (arm64) and
`zig-out/fixtures/hello-amd64`. They're hand-assembled a.outs (see
[tests/fixtures/hello.zig](tests/fixtures/hello.zig)) because Zig no longer
links Plan 9 a.out.

The Go programs in [tests/fixtures/linux/go](tests/fixtures/linux/go) are
built with the Linux fixtures into `zig-out/fixtures/linux/<arch>/go`, for
arm64, amd64, and 386, with `GOTOOLCHAIN=go$GO_VERSION` from
[scripts/pins.sh](scripts/pins.sh), so any installed Go fetches the same
toolchain. `zig build integration` builds them when `go` is on `PATH`, and
their cases run through the Linux personality on every engine in the list;
without Go they skip. Nothing builds or runs `plan9` Go binaries any more.
`zig build go-stdtest` runs Go's own tests for `time`, `syscall`, `os`,
and `runtime` as Linux binaries on hcpu, in the Alpine root, and prints
pass, skip, and fail counts for each
([scripts/go-stdtest.sh](scripts/go-stdtest.sh), with the tests it skips
in `scripts/go-stdtest.skip`; `zig build go-stdtest -- os` runs one
package). `H9_STDTEST_ARCH` picks the architecture, the host's by default,
and `H9_STDTEST_ENGINE` the engine. The tests run with `--net enable`, since
`os`'s splice and sendfile tests listen on loopback TCP. Run it on an
optimized build (`zig build go-stdtest -Doptimize=ReleaseSafe`), as CI runs
the hcpu cases: on a debug build, `time`'s TestLongAdjustTimers runs past its
60 s. It's for finding gaps, not a gate, and nothing depends on it.

The [dotl](design/epoch-0/dotl.md) cases run against three 9P2000.L servers:
the one in [src/dotl/testserver.zig](src/dotl/testserver.zig), in
memory, which also speaks 9P2000.L.Z and can drop connections on cue,
diod, and ZeroFS.
`scripts/fetch.sh diod` unpacks Ubuntu 24.04's diod package and the
libraries it links, at the hashes in [scripts/pins.sh](scripts/pins.sh),
into `.local/diod`, with `.local/bin/diod` to run it (x86\_64 Linux only,
and it needs `ar` and `zstd`); without it, diod's cases skip.
`scripts/fetch.sh zerofs` builds ZeroFS from source at the commit in
pins.sh with the host's cargo, which takes several minutes, into
`.local/bin/zerofs`; without it, ZeroFS's .L.Z cases skip, and CI
doesn't build it. "Linux v9fs
mounts --serve over a unix socket" runs only on Linux with the kernel's
9p, as root or with `sudo -n`, as in the `linux-kvm` VM.

### Namespace conformance

[tests/conformance/ns.rc](tests/conformance/ns.rc) is a script of
namespace operations (binds, unions, mounts, `..` across mounts, creates
in unions, `ORCLOSE`, and flush) that prints what each one showed, and
[tests/conformance/9front.out](tests/conformance/9front.out) is what it
printed on 9front's own kernel ([kernel-port](design/kernel-port.md)).
`zig build conformance` runs it on h9, on each engine `-Dengines` picks,
with the root tree (`-Droot`, and `-Darch`), and fails on any difference,
showing the first one; each engine's transcript is left in
`zig-out/conformance`. It skips without a root tree, and needs no QEMU.
When the script changes, record the transcript again on 9front:

```sh
zig build conformance -- --oracle   # boots the pinned arm64 image under QEMU (scripts/fetch.sh image), as mkroot does
```

It runs the script there with rc and writes `9front.out`
([tools/conformance.zig](tools/conformance.zig)). On TCG, with no
hypervisor for arm64, that takes well under a minute. A difference that
is a bug in h9's kernel is noted in kernel-port's Updates, not hidden by
changing the script.

### Workloads

The workloads in [tests/workloads](tests/workloads) run real programs on
real roots through `h9`, each timed: Python with its C modules, threads,
subprocesses, and pip, npm, git, sqlite3, jq, bash, and busybox's tools on a
Linux root, and 9front's compilers and `mk` building awk and rc from
`/sys/src`. A case is a short script, `NAME.sh` for `/bin/sh` on the Linux
root or `NAME.rc` for rc on the 9front root, with `# expect:`,
`# status:`, `# timeout:`, and `# known:` lines at the top
([scripts/workloads.sh](scripts/workloads.sh) says what each does).
`scripts/fetch.sh workloads` makes the Linux root,
`.local/linux/workloads-amd64`, from the amd64 Alpine root and the
packages pinned in `scripts/pins.sh`, and the 9front root is
`.local/9front/rootamd64` (from `scripts/fetch.sh isoamd64` and
`zig build isoroot`, as above) or `.local/9front/root`:

```sh
zig build workloads -Darch=amd64 -Dengines=sud
zig build workloads -Darch=amd64 -Dengines=sud -- python git   # cases by name
```

The cases run in parallel and print a table of results and times. Each
case's stdout and stderr are in `zig-out/workloads`. A case with a `known`
line is expected to fail, and the run fails when it passes, so the line
gets removed. The [workloads workflow](.github/workflows/workloads.yml)
runs them every two days on main, unless nothing they depend on has
changed since the last run that passed, and by hand on any branch.

### Test VMs

[scripts/lima](scripts/lima/README.md) has Lima VMs (arm64 Linux, macOS, and
Windows, plus emulated x86\_64 Linux) for testing the hcpu engine on hosts
without a usable hypervisor:

```sh
zig build -Dtarget=aarch64-linux-musl --prefix zig-out/linux
scripts/lima/vm up linux
scripts/lima/vm push linux zig-out/linux/bin/h9 zig-out/fixtures/hello
scripts/lima/vm shell linux ./h9/h9 --engine hcpu ./h9/hello
scripts/lima/vm push-root linux             # the root tree, into ~/h9/root

zig build install install-tests -Dtarget=aarch64-linux-musl --prefix zig-out/linux
scripts/lima/vm test linux                  # engine and integration tests on the emulator
```

## Releases

Each GitHub release has these binaries, built by `make dist` (or
`scripts/release.sh [version]`, which it runs) into `.local/dist/<version>/` from a
clean checkout on a Mac. The version defaults to `0.1-<short commit>`; a
release passes plain semver, `make dist VERSION=0.1.0`, which `h9
--version` prints. Releases are cut on GitHub by hand, tagged with a "v"
(`v0.1.0`), with these archives uploaded to them:

| Asset | License | Contents |
| --- | --- | --- |
| `h9-<version>-<target>` | MIT | `h9`, with the hypervisor engines and hcpu, for macOS arm64 (a `.zip`, signed and notarized), Linux arm64 and x86_64 (musl, static), and Windows x86_64 (a `.zip`; there's no Windows arm64 build until the kernel's stack switch has one) |
| `h9-web-<version>.tar.gz` | MIT | the web host: `h9.wasm`, `h9-web.js`, `h9-node`, the demo page, and its root archive |
| `h9ns-<version>.tar.gz` | MIT | the namespace kernel for the web: `h9ns.wasm`, `h9ns.js`, `h9ns-worker.js`, and the JS files they import |
| `h9ns-<version>-<target>.tar.gz` | MIT | the namespace kernel as a static library, `libh9ns.a` and `h9ns.h`, for the targets above but Windows |
| `libh9-<version>-<target>` | MIT | h9's C ABI as a shared library (`libh9.so`, `libh9.dylib`, or `h9.dll`) and `h9.h`, for Linux amd64 and arm64 (glibc), macOS arm64, and Windows amd64; go-libh9 fetches these |
| `SHA256SUMS` | | checksums |

Every h9 and libh9 embeds the [built-in root](design/epoch-0/builtin-root.md)'s
trees for arm64, amd64, and 386, so make them first, with `zig build slim
-Darch=arm64`, `-Darch=amd64`, and `-Darch=386`. Each needs `/sys/src` and
that architecture's libraries in the root tree, and the image's tree is
arm64 only, so run `zig build mkroot -- --arch 386,amd64` once first. The
web builds need the pinned Binaryen, from `scripts/fetch.sh binaryen`: a
newer `wasm-opt`, such as Homebrew's, stops at `DW_LNE_define_file` in the
module's debug info. The script builds from a copy of the commit, which has
no `.local`, so it takes the trees from the checkout's `.local/9front` and
`wasm-opt` from its `.local/binaryen`, builds with `-Drelease`, and stops
before building anything if either is missing.

Releases used to include `h9-emu`, a GPLv2 build of h9 for hosts without
a usable hypervisor. hcpu replaced it, so it isn't released anymore, and
every release asset is MIT. The script builds every binary from an unpacked `git archive` of
the commit, so what ships is exactly what was committed, and runs on macOS,
which cross-compiles the other targets.

macOS builds are signed ad hoc with `h9.entitlements` by default, which is
enough to run them on the Mac that built them, but Gatekeeper blocks one a
browser downloaded until it's notarized. For a release, sign with a
Developer ID and notarize:

```sh
# once: save notary credentials (an app-specific password) in the keychain
xcrun notarytool store-credentials h9 --apple-id you@example.com --team-id TEAMID
make dist VERSION=0.1.0 SIGN_IDENTITY="Developer ID Application: Name (TEAMID)" NOTARY_PROFILE=h9
```

`SIGN_IDENTITY` signs the macOS `h9` and `libh9.dylib` with the hardened
runtime and a secure timestamp, which notarization requires (`make build
SIGN_IDENTITY=...`, or `zig build -Dsign-identity=...`, signs a local build
the same way). `NOTARY_PROFILE` has the script submit the macOS `h9` zip
with `xcrun notarytool` and wait, and the release fails unless Apple
accepts it. A bare binary can't have a notarization ticket stapled to it,
so Gatekeeper checks it online the first time it runs. The macOS `h9`
archive is a `.zip`, which `notarytool` takes, like Windows's; libh9's
stays a `.tar.gz`, which go-libh9 fetches.

Release builds report the release's version in `--version` and `--check`;
development builds report `git describe` (`-Dversion=V` overrides it).

## Layout

| Path | Contents |
| --- | --- |
| `src/main.zig`, `src/cli.zig`, `src/stdin.zig`, `src/hostsig.zig`, `src/tools.zig` | CLI: entry point, flag parsing with no I/O, the host stdin reader (cancellable, for the console's reader thread), Ctrl-C, hangup, and raw mode on the host terminal, and `--check`/`--version` |
| `src/gfx.zig`, `src/kern/gfx.c`, `src/host/gfx-*`, `src/kern/dev/gfx.zig`, `src/kern/nogfx.c` | `--gfx`: the window claim and `h9.gfx.main`, the kernel glue around drawterm's GUI backends (lazy `#i`, the kbdfs `/dev/kbd`, `/dev/screen`, `/dev/mousein`, `/dev/kbdin`, the clipboard, and the choice of screen), the headless screen, and the stubs for builds without graphics |
| `src/root.zig` | library root; [docs/embedding.md](docs/embedding.md) explains using it |
| `docs/` | guides that go further than the manual; `docs/embedding/embed.zig` is the embedding guide's example program |
| `src/machine.zig` | one machine: builds its namespace, runs a process, and serves its syscalls |
| `src/consin.zig` | a machine run's console input: the reader thread a guest's console read waits on, so notes can interrupt it |
| `src/policy.zig` | the sandbox policy: profiles, the compiled plan, `--print`, and the access rules devfs checks |
| `src/kern.zig`, `src/kern/` | the kernel as h9 calls it; the parts of drawterm's kern ported to Zig ([kernel-port](design/kernel-port.md): `port.zig`, with queues and blocks in `qio.zig`, locks and sleep in `sync.zig`, the device helpers and switch in `dev.zig`, which calls C devices through `raising`, under the one error label in `third_party/drawterm-glue/catch.c`, the mount table in `pgrp.zig`, channels and `namec` in `chan.zig`, the file system calls in `sysfile.zig`, the 9P client in `devmnt.zig`, and pipes, the root device, and the copy-on-write overlay device `#O` in `dev/`); boot and spawn (`glue.zig`), process records and notes (`proc.zig`), devproc ported from 9front (`dev/proc.zig`), our device table, the machine console `#y`, devenv, and h9's guest commands `#H` (`devhtools.c`). Nothing in it includes a host OS header |
| `src/host/` | the machine's host ([host-handles](design/host-handles.md)): the `Host` table and the one a plan describes, directory handles and the opens beneath them (`dirs.zig`, `dirs.c`), h9's own sockets (`net.zig`), and the host's devices, native devices the kernel's switch names: the host tree `#U` (`devfs*.zig`, with the policy checks in `fscheck.c`), the network `#I` (`devip.zig`, over `ipsock-*.c` and `hostsock-*.c`), and host descriptors `#φ` (`devlfd.zig`); plus the GUI backends and the Windows glue |
| `src/guest/` | h9's own guest commands (rc scripts), as the guest sees them under `#H`; embedded by the build through `tools/guesttree.zig`. |
| `src/abi/plan9/syscall.zig`, `src/guestmem.zig` | the 9front syscall table, and checked access to guest memory |
| `src/abi/plan9/loader.zig` | loads an a.out into an address space, builds the stack and Tos |
| `src/abi/plan9/aout.zig` | a.out parser and arch layouts |
| `src/engine.zig`, `src/engine/` | the engine interface and engines (HVF, KVM, WHP, sud, and hcpu, h9's own CPUs, which the web host uses too), with the guest-physical allocator and page tables the hypervisor engines share |
| `src/engine/hcpu/hcpu.zig`, `src/engine/hcpu/jit/`, `src/engine/hcpu/interp/` | h9's own CPUs for the emulator (hcpu): the JIT's IR and its reference evaluator, the runtime ABI, the emitters (arm64, wasm), the front ends (`a64/`), and the interpreters and software TLB the two tiers share. `src/engine/hcpu/jit/README.md` has the contracts |
| `src/web.zig`, `src/web/` | the web host: coroutines on JSPI, its `std.Io` and console, the JS host (`h9-web.js`, `h9-node`, `worker.js` (a machine's host Worker), `executor.js` (its executor Worker), `wasi-mem.js`, and `statictree.js` for static dotfs trees) and the demo page |
| `src/nskernel.zig`, `src/nskernel/`, `src/kern/dev/ns.zig`, `src/kern/nstab.c` | the namespace kernel: its Zig root (ctl lines, dials, serving, the native API), `h9ns.h`, the `#N` device, and its device table and stubs; `src/web/h9ns.js` and `h9ns-worker.js` are its JS host |
| `src/capi.zig`, `src/capi/` | libh9: machines behind a C ABI (`h9.h`), configured with the CLI's flags through `src/cli.zig`; `docs/embedding/hello.c` uses it |
| `src/arch/` | per-architecture Ureg/ABI and the guest shims |
| `third_party/drawterm` | vendored drawterm (git subtree; kern and libraries). h9 builds its files unpatched ([spec/kernel.md](spec/kernel.md), "drawterm's C") |
| `tests/engines.zig` | engine conformance tests |
| `tests/integration.zig` | real 9front binaries through the h9 CLI |
| `tests/term.zig` | a pty (ConPTY on Windows) for the interactive integration cases |
| `tests/fixtures` | test programs and binary generators; `segattach/` holds the arm64 programs for the segattach engine cases and `gfx/` those for the `[gfx]` cases, assembled at build time |
| `tests/web/` | the web host's Playwright check, and the namespace kernel's Node cases with a small 9P2000 client and server (`ninep.mjs`) |
| `tests/nskernel.zig`, `tests/ninep.zig` | the namespace kernel's native cases, and their 9P2000 client |
| `tests/jit/` | the wasm emitter's checks: a runtime module standing in for h9.wasm, a random region generator, the suite (`suite.mjs`) and its Node and Chromium drivers, and `bench.mjs`, which times installs and tier-up in V8 |
| `tools/mkroot.zig` | `zig build mkroot`: builds the 9front root tree from the pinned image |
| `Makefile` | the common tasks, and `make dist`, which holds the version and runs `scripts/release.sh` |
| `scripts/release.sh` | builds the release assets (`h9`, `h9-web`, `h9ns`, and `libh9`) into `.local/dist/` |
| `.local/` | gitignored: tools, caches, upstream clones, 9front images, prebuilt Unicorn (the lockstep oracle), test VMs |
