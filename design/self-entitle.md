---
slug: self-entitle
title: Self-entitling for embedded h9 on macOS
status: draft
created: 2026-12-03
authors: [progrium]
depends: [libh9]
areas: [api, build]
branch: []
---

# Proposal: Self-entitling for embedded h9 on macOS

## Abstract

On macOS, HVF refuses to create a VM unless the executable is signed with the hypervisor entitlement. A Go, Zig, or C program that embeds h9 is usually unsigned, so today it falls back to hcpu without saying so. This proposal adds one explicit call, `h9.ensureEntitled` in Zig and `h9_ensure_entitled` in the C ABI, that a program makes first thing in `main`. If HVF is denied, the call copies the executable into a private temporary directory, ad-hoc signs the copy with h9's entitlements, and execs it. An environment variable stops the recursion and lets users opt out.

## Background

The `h9` command is signed by its build with [h9.entitlements](../h9.entitlements). A program that embeds h9 has to do the same in its own build, as [docs/embedding.md](../docs/embedding.md) says under "Depending on h9 from your project". When it doesn't, `hv_vm_create` returns `HV_DENIED`, and `.auto` falls back to the emulator ([src/engine/hvf.zig](../src/engine/hvf.zig)). The CLI prints a warning when that happens, but the library doesn't, so an embedder only notices that machines are slow. The same fallback is described for libh9 at the end of docs/embedding.md and in go-h9's README.

Signing in the build works for Zig programs that own their `build.zig`. It doesn't work for `go run` and `go test`, which build a fresh binary in a temporary directory and run it at once, with no step in between to sign it. A Go program that loads libh9 ([libh9](libh9.md)) has no way to get HVF during development, short of `go build` followed by a manual `codesign`.

## Proposal

libh9 gets one call, which the program makes before it does anything else:

- Zig: `h9.ensureEntitled(io) Entitled`, from [src/root.zig](../src/root.zig).
- C: `int h9_ensure_entitled(char *errbuf, size_t errcap)`, in [src/capi/h9.h](../src/capi/h9.h).

On a host other than macOS it does nothing and returns `.not_needed` (`H9_ENTITLE_NOT_NEEDED`). On macOS it does the following:

1. If `H9_ENTITLE` is `off`, it returns `.opted_out`.
2. It checks whether HVF is allowed, by creating a VM with `hv_vm_create` and destroying it again. If that succeeds, it returns `.entitled`. If it fails with anything other than `HV_DENIED`, such as on an Intel Mac, it returns `.unavailable`, since signing won't help.
3. If `H9_ENTITLE` names a directory, this process is already the signed copy, and HVF was still denied. It returns `.failed` with the reason, rather than exec again.
4. Otherwise it makes a private directory with `mkdtemp` under `$TMPDIR`, mode 0700, and copies the executable, found with `_NSGetExecutablePath`, into it with `O_CREAT | O_EXCL`, so nothing already there is followed or reused. It writes h9's entitlements beside the copy and signs it with `/usr/bin/codesign --force --sign - --entitlements`. The entitlements are `com.apple.security.hypervisor` and `com.apple.security.cs.allow-jit`, built into libh9, so the program needs no file of its own.
5. It sets `H9_ENTITLE` to the directory's path and calls `execve` on the copy, with the process's own arguments (`_NSGetArgc` and `_NSGetArgv`) and its environment. It doesn't return.

If a step in 4 or 5 fails, it removes what it made and returns `.failed` with the reason. A caller that cares checks the result, and one that doesn't keeps today's behaviour: `.auto` falls back to hcpu.

In the signed copy, the call returns `.entitled` at step 2, after removing the temporary directory, so nothing is left behind however the program exits. The process keeps running from an image whose file is gone. That's fine for code, but Security.framework's certificate checks are known to fail if they first run after the file is removed. So before it removes the directory, `ensureEntitled` warms Security.framework up by evaluating trust for one certificate built into libh9 with `SecTrustEvaluateWithError`, the same path a later TLS connection takes.

The call is documented in docs/embedding.md next to the codesign step, as the alternative for programs whose build can't sign them, and in the section for C and other languages.

go-h9 follows in its own repository, as a thin wrapper over the C call:

- An `entitle` subpackage whose `init` makes the call, so a blank import (`import _ "github.com/progrium/go-h9/entitle"`) in a `main` package or a test makes `go run` and `go test` use HVF. Go runs imported packages' `init` before `main` and before any test, so nothing of the program's has run yet.
- `scripts/codesign-exec.sh`, for `go test -exec`, which signs the test binary before it runs, for those who'd rather not re-exec.
- A test that makes an HTTPS request after the re-exec, to catch the Security.framework problem above. Go's `crypto/x509` verifies certificates through Security.framework on macOS, so Go programs are the likeliest to hit it.

## Rationale

The call is explicit, rather than made inside `Machine.init` when HVF is denied. By the time a program makes a machine, it has already run code: it may have written files, opened connections, or printed output, and a re-exec would do all of that a second time. Only the program knows where the start of `main` is.

Signing in the build stays the recommended way, and the call doesn't replace it. A signed program returns at step 2 and never copies itself. The call is for builds that can't sign, which today means `go run`, `go test`, and anything else that runs a binary straight after building it.

`go test -exec` with a signing script alone was considered. It works, but every `go test` needs the flag, and it does nothing for `go run`. go-h9 ships the script as well, for those who prefer it.

Running machines in a signed helper process, such as the `h9` command, was rejected. It would give up what libh9 is for: machines in the program's own process, with no process per run.

Signing the executable in place was rejected. It changes a file the program doesn't own, which may be read-only, shared, or in Go's build cache.

Making the copy with `O_EXCL` in a fresh `mkdtemp` directory, rather than at a fixed path, keeps another user, or another run, from substituting a file between the copy and the exec.

## Compatibility

New functions in the Zig module and the C ABI, so `H9_ABI_VERSION` changes. No CLI flags, exit codes, `Machine.Options`, sandbox defaults, roots, or `third_party/` change. Programs that don't make the call behave as they do today.

## Security

The guest can reach nothing new. The call gives the host program the hypervisor entitlement that the program asked for by making the call, and that its build could have given it anyway. The copy is made in a directory only the user can read or write, with `O_EXCL`, so a symlink or a file planted ahead of time isn't followed. `H9_ENTITLE=off` turns the whole thing off, for users who don't want a program re-signing itself.

## Done criteria

- [ ] On macOS, an unsigned build of docs/embedding/hello.c that calls `h9_ensure_entitled` runs its machine on HVF.
- [ ] The same program with `H9_ENTITLE=off` gets `H9_ENTITLE_OPTED_OUT`, and runs on hcpu.
- [ ] A signed build returns `H9_ENTITLE_ENTITLED` without copying itself.
- [ ] After the re-exec, the temporary directory is gone, and an HTTPS request from the program succeeds.
- [ ] On Linux and Windows, the call returns `H9_ENTITLE_NOT_NEEDED`.
- [ ] docs/embedding.md documents the call.

## Implementation

1. Add the call to the Zig module, with the entitlements built in, and to the C ABI.
2. Add the cases above to `zig build test` on the macOS runner.
3. Document it in docs/embedding.md.
4. In go-h9, add the `entitle` subpackage, `scripts/codesign-exec.sh`, and the HTTPS test, and update its README.

## Open issues

- Why Security.framework fails once the executable is gone hasn't been pinned down, so whether one trust evaluation warms up everything a later check needs is to be confirmed by the HTTPS case. If it isn't enough, the fallback is to leave the directory in place and remove it at exit.
- Whether `Machine.init` should also warn, through a callback or `trace`, when `.auto` falls back on macOS because HVF was denied, so a program that doesn't make the call still finds out.
- [h9.entitlements](../h9.entitlements) has only the hypervisor entitlement. The copy is signed without the hardened runtime, so `allow-jit` isn't strictly needed for hcpu there; it's included so the built-in set matches what docs/embedding.md tells a notarized program to use. The file could gain it too, so there's one set.
