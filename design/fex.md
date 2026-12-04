---
slug: fex
title: amd64 Linux programs through FEX on arm64 hardware engines
status: draft
created: 2026-12-04
authors: [progrium]
depends: []
areas: [linux, engine]
branch: []
---

# Proposal: amd64 Linux programs through FEX on arm64 hardware engines

## Abstract

On arm64 hosts, amd64 Linux programs run on hx64, h9's own emulator, at 9 to 30 times native. FEX-Emu, an arm64 Linux program that translates x86-64 Linux programs, runs unmodified as an ordinary guest of h9's Linux layer on KVM and HVF, given five Linux-layer fixes that need no proposal. Under h9 it's 3 to 100 times faster than hx64 on anything that computes. This proposal adds two things: when the `H9_FEX` environment variable names a FEX install, h9 runs amd64 programs on arm64 hardware engines through it, with hx64 as the fallback; and on HVF, a thread that asks for x86 memory ordering gets Apple's hardware TSO, which halves FEX's cost on ordinary code.

## Background

FEX (MIT licensed) JITs x86 code to arm64, passes most syscalls through to the kernel, and loads the program's libraries from an x86 root. It needs 4K pages, which is why Asahi Linux runs it inside a microVM on 16K-page Macs, and it uses hardware TSO where the kernel offers it, through Asahi's `PR_SET_MEM_MODEL` prctl. Rosetta for Linux needs Virtualization.framework and Apple's terms, which h9 doesn't meet.

### What was tried

FEX 2611.1 ran from an Ubuntu 24.04 arm64 root given to h9 as the Linux root, with Alpine and Ubuntu amd64 roots as its x86 roots, on a Graviton3 (KVM) and an Apple M4 (HVF, macOS 26.7, 16K host pages). The ladder: busybox `echo`; busybox `sh` with fork, exec, and a pipe; Alpine `ls -l`; Ubuntu glibc `ls`; `sort --parallel=8` of 41 MB; `sha256sum` of 256 MB; `gzip -6` of 64 MB; and Python with 8 threads and a loop.

Out of the box only `echo` passed. h9 sent `SIGSEGV` for alignment faults, where FEX needs Linux's `SIGBUS` to patch its unaligned atomics, and it had no `openat2`, which FEX uses to open files inside its x86 root. With those two fixed, every step passed on both hosts, with output identical to FEX run directly on a Linux host. FEX's mmap reservations, self-modifying-code detection, signal frames, clone flags, `FEXServer`, and execs all worked as they were. Guests on the Mac saw 4K pages.

Seconds, median of 3:

| step | Graviton: FEX on host | Graviton: FEX on h9 | Graviton: hx64 | M4: FEX on h9 | M4: FEX on h9 with TSO | M4: hx64 |
| --- | --- | --- | --- | --- | --- | --- |
| busybox `echo` | 0.014 | 0.071 | 0.031 | 0.044 | 0.028 | 0.013 |
| Ubuntu glibc `ls` | 0.055 | 0.139 | 0.045 | 0.052 | 0.051 | 0.019 |
| `sort --parallel=8` | 0.41 | 0.78 | 3.44 | 0.208 | 0.215 | 1.63 |
| `sha256sum`, 256 MB | 0.51 | 0.62 | 62.9 | 0.304 | 0.368 | 23.6 |
| `gzip -6`, 64 MB | 4.80 | 5.48 | 18.8 | 3.18 | 3.09 | 7.63 |
| Python, 5M loop | — | — | — | 0.557 | 0.257 | 3.42 |

FEX can't run directly on macOS, so the Mac has no native column; for scale, FEX directly on the Graviton3 runs the same Python loop in 0.71 s. Short programs start 15 to 60 ms slower under FEX than on hx64.

The TSO column comes from a scratch change that set EnTSO, bit 1 of `ACTLR_EL1`, on every vCPU through Hypervisor.framework's `HV_SYS_REG_ACTLR_EL1` (macOS 15 and later), and answered `PR_GET_MEM_MODEL` and `PR_SET_MEM_MODEL`. FEX made both calls at start and stopped ordering its loads and stores in software.

### The fixes

Five Linux-layer changes are bug fixes and Linux parity, so they go in without a proposal, in the PR that adds this one: alignment faults are `SIGBUS` with `BUS_ADRALN`; `openat2` with its `RESOLVE_*` flags; a 48-bit user address space on arm64, as arm64 Linux gives (at 47 bits FEX makes about 2,000 failed probes at each start); an arm64 vDSO clock on the hardware engines, as amd64 has (every clock call is a syscall today, 16 times slower); and `membarrier`'s private expedited commands.

## Proposal

### `H9_FEX`

The `H9_FEX` environment variable names a FEX layer: a tree with `/usr/bin/FEX`, `/usr/bin/FEXServer`, and the arm64 loader and libraries they link, as a host path or a `#` path. There's no flag. The CLI reads it into `Machine.Options.fex`; the library API never reads the environment, and an embedder sets the field.

On an arm64 hardware engine with a layer, `exec` of an amd64 or i386 Linux ELF runs the layer's `/usr/bin/FEX` instead, in the same process, with the program's path and arguments after it and the machine's Linux root as FEX's x86 root. The layer is mounted read-only at `/.h9/fex` in the Linux view. Without `H9_FEX`, or on the emulator, amd64 programs run on hx64 as they do today. Fetching a layer is left to a later proposal.

### Hardware TSO on HVF

`prctl(PR_SET_MEM_MODEL, PR_SET_MEM_MODEL_TSO)`, with the numbers Asahi's kernel ships and FEX already calls, sets EnTSO for the calling thread on HVF, where macOS has `HV_SYS_REG_ACTLR_EL1` and the bit reads back set; `PR_GET_MEM_MODEL` reports it. The model belongs to the thread: it's set on whatever vCPU the thread runs on, `clone` and `fork` inherit it, and `execve` resets it. Elsewhere `PR_SET_MEM_MODEL_TSO` is `EINVAL`, and FEX keeps its software ordering.

## Rationale

**FEX as a guest, not inside h9.** FEXCore could be embedded as an engine, with its translated code running in h9's VM, as sogen does on HVF. That would also cover 9front amd64 programs, but it puts a large C++ JIT and its internal API inside h9, and it redoes the Linux translation FEX already does on h9's Linux layer. As a guest, FEX is sandboxed like any program and updated without rebuilding h9.

**9front amd64 programs aren't helped.** FEX serves only the Linux ABI, so a.out programs stay on hx64. On an arm64 host, the 9front tree's own arm64 programs are the ones to run.

**hcpu keeps its JIT.** hcpu runs every architecture on every host, the web included. FEX targets only arm64 hosts.

**An environment variable, not a flag.** Where FEX is installed is part of the host's setup, set once, not chosen per command.

## Compatibility

A new `H9_FEX` environment variable and its `Machine.Options.fex` field; without it, nothing changes. A new prctl on HVF. No change to flags, `third_party/`, or the root tree.

## Security

FEX runs as a guest, with the guest's namespace and policy, so it reaches nothing a guest couldn't already, and its layer is read-only. `PR_SET_MEM_MODEL` changes only the memory ordering of the thread that asks.

## Done criteria

- [ ] `test "PR_SET_MEM_MODEL [fex]"` on HVF: the bit reads back, a message-passing litmus test that fails without TSO passes with it, and `fork` keeps it while `execve` clears it.
- [ ] With `H9_FEX` set, the ladder passes on KVM and HVF with output identical to FEX on a Linux host, and the timings go in docs/emu-performance.md beside hx64's.
- [ ] An amd64 program run from an arm64 shell, and a fork and exec inside an amd64 program, go through FEX without naming it.
- [ ] MANUAL.md documents `H9_FEX`, and spec/abi-linux.md the exec rule and `PR_SET_MEM_MODEL`.

## Implementation

1. The fixes above.
2. `PR_SET_MEM_MODEL` on HVF, with the litmus test.
3. `H9_FEX` and the exec rule.
4. Timings on both hosts in docs/emu-performance.md.

## Open issues

- **Per-thread TSO's cost.** The Mac run set EnTSO on every vCPU. Per thread means setting `ACTLR_EL1` when a vCPU changes threads, which isn't measured.
- **FEX's root at `/`.** In the experiment, FEX's arm64 root and its x86 root sat side by side. Here the x86 root is `/` with the layer mounted inside it, which needs trying.
- **Start-up.** How much of FEX's extra start-up time the 48-bit layout removes isn't measured yet.
- **SSBS.** h9 runs arm64 guests on KVM with the Spectre v4 mitigation on, which Linux leaves off by default; it cost about 25% on Graviton3, for every arm64 program. That's a security call for a change of its own.
- **Untried:** i386 programs under FEX, and Wine (FEX ships ARM64EC and WoW64 libraries for it).
