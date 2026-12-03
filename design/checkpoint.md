---
slug: checkpoint
title: Machine checkpoint and restore
status: draft
created: 2026-12-03
authors: [progrium]
depends: [scheduler, memory-model, kernel-port, host-handles, plan-format]
areas: [kern, engine, cli, api, sandbox, gfx]
branch: []
---

# Proposal: Machine checkpoint and restore

## Abstract

A machine can be saved to a **checkpoint** and run again from it later, in a new h9 process, on the same host or another one of the same architecture. A checkpoint is the whole machine: every process, 9front and Linux, with its registers, memory, namespace, fds, and notes or signals, and the kernel state they share, such as pipes and their contents, `/srv`, `/env`, overlays, ptys, and devdraw's images and screens. It's taken by an embedder through `Machine.checkpoint`, or by the guest writing `save` to `/dev/checkpoint` under `--checkpoint FILE`, and run with `Machine.restore` or `h9 --restore FILE`.

h9 never saves a kernel stack. To take a checkpoint it pauses the machine and settles it, so that every process is either running guest code, stopped at an instruction boundary, or in a system call that's rewound to its entry and reissued on restore. What's left in the kernel is data: tables, queues, and trees, which a state image describes. Memory goes into a page image that stores only the non-zero pages, and records a page that equals page N of a file the machine can reach as just that. In the case that motivated this, a large program's 660 MiB of resident memory was 540 MiB of pages equal to its own binary's, and 99 MiB of other data that compresses to about 15 MiB.

Some things can't come back: conversations with host sockets, host commands that were running, and 9P servers the guest dialled outside the machine. Their fds fail with an error after restore. Directory handles and the plan's own mounts are opened again, by path, before the host sandbox goes on.

## Background

- **Starting a large program is slow on h9's own CPUs.** A JavaScript program shipped as one large binary took 136 s to reach its first prompt in a browser tab on the web host, and it does the same work on every run. If the machine could be saved at the prompt and run again from there, every later start would cost about what it takes to read the checkpoint.
- **What the measurements show.** The same program was stopped at its first prompt, on the hcpu engine, and its guest memory was counted page by page. Of 660 MiB resident, about 21 MiB was zero, 540 MiB was pages byte-for-byte equal to pages of the program's own binary (a runtime that copies its embedded code and data out of its executable into its heap), and 99 MiB was everything else. That 99 MiB compressed to 15 MiB with zstd, 18 MiB with gzip, and 11 MiB with xz. So a checkpoint that refers to the binary instead of copying its pages is about 40 times smaller than the memory it restores. The trace and the measuring script are in the project's research files, and the numbers are the reason the page image works as it does below.
- **Lessons from a checkpoint design elsewhere.** Another sandbox runtime built checkpoints of a guest before this, and its bundle and rules carry over. The bundle was a small manifest of what the checkpoint needs (the guest OS, architecture, engine, root layer digests, mounts, and memory limit), checked on restore; a state image; and a page image of only the non-zero ranges. Its rules, each learned from a failure: stop the threads that pump input and handle terminal resizes before saving, or they change state mid-save; resume the guest on any failure after it was paused, rather than leaving it stopped; treat the manifest as untrusted, with a cap on every size in it; and on restore, open every handle the guest needs before the host sandbox goes on, since afterwards it can't. It didn't record pages equal to file pages, which the measurement above says matters most.
- **h9's kernel makes the hard part smaller.** Each machine has a kernel of its own, `kern.Kernel` ([kernel-port](kernel-port.md)), and its processes, pids, note groups, `/srv`, and `/proc` are its own. Every process's memory is one `Mm` ([memory-model](memory-model.md)), a list of mappings over 64 KiB chunks, each anonymous or filled from a file. A process waits in exactly one place, sync.zig's `park` ([scheduler](scheduler.md)), and registers cross the engine interface as a Plan 9 Ureg and Extra, the same on every engine. The host is reached only through the handles in `Host` ([host-handles](host-handles.md)), and a machine is described by its plan ([plan-format](plan-format.md)). So a machine's state is already in a few known places, in terms that don't depend on the host or the engine.
- **What 9front lacks.** Linux restarts a system call interrupted by a signal, transparently with `SA_RESTART` or by returning `EINTR`, and Linux programs are written to cope. 9front has no transparent restart: a note that interrupts a call makes it fail with "interrupted", and most 9front programs treat that as an error. So a saved 9front process can't be handed an interrupted call on restore. It has to see the call as if nothing happened.
- **The word.** h9 already says "snapshot" for other things: the merged directory snapshots of unions and overlays, and the copy-on-write layers and archives that roots are built from. "Checkpoint" is free, and names a saved running machine.

## Proposal

### What a checkpoint is

A checkpoint is one machine, saved while it runs: every process in its kernel, and everything they share. It's per machine, not per process, since a 9front pipeline, rio and its clients, or a Linux program and the 9P server it reads through are one piece of state. A 9front process and a Linux one are the same kind of kernel process (`Hproc`, with a Pgrp, Fgrp, Egrp, and an `Mm`), so a checkpoint covers both the same way, with each ABI adding its own state.

A checkpoint is a **bundle**, one file, with three parts in order:

| Part | Holds |
| --- | --- |
| Manifest | What the checkpoint needs from the host that restores it, in JSON, at most 64 KiB |
| State image | Every kernel object of the machine, as records |
| Page image | The machine's memory |

The bundle is written with mode 0600, since it holds all of the guest's memory.

### Taking one

- **The API.** `Machine.checkpoint(writer, opts)` saves the running machine to a writer and lets it run on, or with `opts.stop` saves it and ends it, as `--timeout` does but without posting `hangup`. `opts.timeout` bounds settling (below). It returns when the bundle is written.
- **From the guest.** `--checkpoint FILE` (plan line `checkpoint FILE`) names where the guest's checkpoints go, and binds `#κ` after `#c` on `/dev`, giving `/dev/checkpoint`. A process that writes `save` to it saves the machine to FILE, and `save stop` saves it and ends the run with exit status 0. The write returns once the checkpoint is written, and a read of the file says `saved`. In the restored machine, the same write returns too, and a read says `restored`, so a script can tell which side it's on, as with `fork`. Without `--checkpoint`, `#κ` is masked.
- **Only one at a time.** A second `save`, or a call to `checkpoint` while one is being taken, waits for the first.

### Pausing and settling

Taking a checkpoint has three steps, then the machine runs on:

1. **Quiesce the host's side.** The threads that pump the host's input into the machine stop taking input: the console's stdin reader, `--gfx`'s keyboard and mouse, and the host terminal's resize handler. Input that arrived before this is already in the machine's queues, and is saved with them. Input that arrives during the checkpoint waits in the host's buffers until the machine runs again.
2. **Pause.** Executors stop taking processes, and every process running guest code is kicked. It stops at its next exit, at an instruction boundary, with its Ureg and Extra saved to its record as a context switch does. A fault exit is left unserved and taken again on restore, since its instruction hasn't run.
3. **Settle** the processes that are in the kernel, until each is at a **rewind point**: the call's entry, with nothing done that another process or the host could see. A call that's still running in the kernel finishes, or parks.

A process parked in the kernel is at a rewind point when its wait has had no visible effect yet:

| Wait | Rewound by |
| --- | --- |
| A read of an empty queue (a pipe, a pty, `/dev/cons`, an eventfd, `/srv`'s conversations) | Leaving the queue as it is |
| A write blocked on a full queue, before any byte moved | Leaving the queue as it is |
| `rendezvous` | Taking the process's tag out of its group's table |
| `semacquire`, `tsemacquire`, a Linux futex wait | Taking it off the wait list; the reissued call checks the word again |
| `sleep`, `tsleep`, `nanosleep`, `clock_nanosleep`, a timed `poll`, `epoll_wait`, or `select` | Keeping the deadline (see Timed waits) |
| `await`, `wait4`, `waitid` | Leaving the wait records as they are |
| `poll`, `epoll_wait`, `select`, `ppoll`, and `pselect6` with no ready fd | Taking down the watches |
| A devmnt request waiting for its reply | Flushing it (see below) |

**A devmnt request is flushed.** A process waiting for a 9P reply is in the middle of a conversation with a server, and the server may never answer on its own: a shell in a rio window reading `/dev/cons` waits for rio's reply until a key is typed. So settling does what a note does: devmnt sends `Tflush` for the request and waits for `Rflush` or the reply. If `Rflush` comes first, the request didn't happen, and the call is rewound instead of failing with "interrupted". If the reply comes first, the call has completed, and it returns to the process normally, which then stops at its next exit. Servers already handle flushes correctly, since notes cause them all the time. When the server is a process of the same machine, as rio, acme, and exportfs are, it runs while the machine settles, answers the flush, and is itself saved in whatever state that leaves it. That's why a server in the middle of a request is fine: the whole machine is saved together, so the server's half and the client's half of the conversation always agree.

**A call that already moved bytes isn't rewound.** A read made of several 9P requests, of which the first has answered, returns a short count, as a read may. A write that has moved some bytes into a pipe and waits for room is left to finish: its reader keeps running while the machine settles, since a held reader would leave it waiting forever.

**Settling runs the machine.** A process stopped at a rewind point is held, but a process that's needed to finish another's call has to run. So while any process is in a call that isn't at a rewind point, held processes are let go one call at a time, and each is held again at its next rewind point. Settling ends when every process is held. It gives up after 5 s, or `opts.timeout`, and the checkpoint fails with the processes it was waiting on and their calls named.

**Timed waits keep their deadline.** A rewound timed wait records its deadline in the machine's monotonic clock, and the reissued call waits until that deadline instead of starting its timeout again. This is Linux's `restart_block`, done the same way for 9front's calls. The machine's clocks are below.

**A failure resumes the machine.** If anything fails after the pause (settling times out, the writer fails, a device can't save its state), every rewound call is reissued, held processes are let go, the input threads start again, and the machine runs on as if no checkpoint had been asked for. The error goes to the caller, and `/dev/checkpoint`'s write fails with it.

### The state image

The state image is a list of records, each a kernel object with an id, and references between objects are by id. Nothing in it is a host address. It's written with the machine paused, and read on restore into a new `Kernel` before any process runs.

**Processes.** Each `Hproc`: its machine pid, parent, text, user, note group, rendezvous group, Pgrp, Fgrp, and Egrp by id, its Ureg and Extra, its address space by id, its pending notes and whether it's in a handler, its wait records, its `/proc/n/ctl` state, and, for a rewound call, the call's number, its arguments as the Ureg holds them, and its deadline. The Linux ABI adds the thread group, the signal handlers, mask, pending signals, and alternate stack, `clear_child_tid` and the robust list, itimers, and the personality's fds-to-sockets table. Kprocs aren't saved: each device that has one (the timer kproc, the itimer process, host streams, and the pty servers) starts it again on restore from its own state.

**Namespaces and fds.** Each Pgrp's mount table, Fgrp's fds, and Egrp's variables. A Chan is its device, its path from the device's root, its qid, mode, and offset, and its device's own state, below.

**Devices.** Each device that a saved Chan uses says how it's saved, through two new entries in the device switch, `save` and `restore`. Every device is one of three kinds:

| Kind | Devices | On restore |
| --- | --- | --- |
| Saved | pipes and their queues, `#s`, `#e`, `#p` (from the processes), `#d`, `#O` and its trees, `#c` and `#y` (with the console's mode and queued input), `#τ` ptys with their line discipline and window size, `#ε` eventfds, timerfds, and signalfds, `#L`, devmnt's mounts of servers inside the machine, `#ℓ`'s translations of those, devdraw, `#κ` | Made again from the records |
| Reopened | `#U` files and directories, `#ū` trees, `#H`, `#ι` indexes, the plan's own 9P mounts and static trees, and `#I` listeners | Opened again by path beneath the same handle, or dialled again as the plan says |
| Lost | `#I` conversations, `#ℏ` host streams and the host commands behind them, `#φ` descriptors, devmnt mounts of servers the guest dialled outside the machine, `--serve`'s connections, and `#μ` children | A Chan that fails every call |

A device without `save` is lost. A lost Chan stays open, and every call on it fails: with "checkpoint: connection lost" for a 9front process, and with `ECONNRESET` on a socket, `EPIPE` on a write to a stream, and `EIO` otherwise for a Linux one. A reopened Chan whose file is gone or no longer allowed is lost too, and `-v` lists the lost Chans after a restore.

An overlay's in-memory tree (the root's copy-on-write layer, a private `/tmp`, and `eph` mounts) is saved whole, as nodes and data, since it's part of the machine. A directory handle's tree isn't: it's the host's, and the overlay's copies already hold what the machine changed.

**9front state.** Beyond processes and fds, a 9front machine's own state is:

- **Notes:** each process's queue, the note group, and `notify`'s handler. A process in a handler is in user code, so its Ureg on the stack is just memory.
- **Rendezvous and semaphores:** a rendezvous group's table, and the semaphore wait lists. These are keyed today by the host address of the guest word. The image keys them by address space and guest address, and restore keys them by the new host address. Since rewinding takes every waiter off, a settled machine's lists are empty, and only the groups themselves are saved.
- **Segments:** each `segattach` mapping is an `Mm` mapping with its segment's class and slot as its label, so it's saved with the memory, below.
- **devdraw:** each client's images (their rectangles, channel formats, replication, clipping, and pixels, compressed), named images, screens and the order of their windows, fonts' caches, and the screen image. On restore, devdraw builds them again in the same ids, and redraws the screen. rio, acme, and their clients see the same `/dev/draw` they had, and draw on as before.

**Linux state.** The Linux ABI's objects are kernel state and saved with the rest: epoll instances with their interest lists, System V shared memory segments, `#τ` ptys, futex wait lists (empty once settled), and `AF_UNIX` sockets, which are pipes and `#s` posts. A socket on devip is a host conversation, and lost.

### The page image

Memory is saved by address space. For each `Mm`, the image has its mappings (address, length, protection, flags, label, and, for a file mapping, the file and offset), and for each chunk that has pages, its pages. A shared chunk is saved once, and every mapping that shares it refers to it, so `RFMEM` siblings, `MAP_SHARED` mappings, `shared` segments, and System V segments are shared again on restore, and a copy-on-write chunk is still shared copy-on-write.

Each 4 KiB page is one of three kinds, stored as ranges of pages:

- **Zero:** not stored. A chunk that's all zero isn't stored either.
- **Equal to a file page:** stored as "page equals page N of file F". A file is in the bundle's file table by its path in the machine's namespace, its size, and its SHA-256. The candidates are every file that any mapping is filled from (each a.out, each ELF, its interpreter and libraries, and every `mmap`ed file), which covers a runtime copying its own binary into its heap, as in the measured case. At checkpoint time each candidate's pages are hashed into an index, and each resident page is looked up in it, then compared byte for byte, so a hash collision can't make a wrong page.
- **Data:** the rest, stored in compressed blocks of up to 1 MiB of pages each, so a block can be read and decompressed on its own, and by several threads.

**Restoring pages is lazy where it can be.** A page equal to a file page isn't read on restore. Its chunk is filled from the file on first touch, as a file mapping is, so restoring the measured case reads only the 15 MiB of data and the pages the program then touches. `Mm` gains a fill source per range of an anonymous chunk for this. Data pages are read at restore, since they're small and their blocks are compressed.

Memory counts against the restored machine's `--memory` as it did against the saved one's, so a machine that fit still fits.

### The manifest

The manifest is JSON, at most 64 KiB, with no field longer than 4 KiB and no list longer than 1,024 entries. It has:

- `format`: the bundle format's version.
- `h9`: the version of h9 that wrote it, for messages only.
- `arch` and `engine`: the machine's architecture and engine, and the CPU features the guest was shown.
- `plan`: the machine's plan, as `--print` writes it.
- `layers`: the digest of each mount that has one (an archive's SHA-256, a static tree's index digest, and the built-in root's 9front release).
- `memory`: the memory limit, and the sizes of the state and page images.
- `files`: the page image's file table.
- `gfx`: the screen's kind and size, when the machine had one.

### Restoring

`Machine.restore(gpa, reader, opts)` and `h9 --restore FILE` run a checkpoint, in this order:

1. **Read and check the manifest.** Restore refuses, with the reason, a format it doesn't read, another architecture, another engine, CPU features the host lacks, a layer whose digest differs, or a screen it can't give the same size.
2. **Compile the plan** from the manifest, as `--plan` would. Flags given with `--restore` can only narrow it, as with `--plan`.
3. **Make the engine** with the plan's memory limit, then the root and mounts, as for any run.
4. **Open every handle**, from the plan as for any run, and the file table's files, each checked against its size and SHA-256. A file that's missing or differs fails the restore.
5. **Apply the host sandbox** ([host-sandbox](host-sandbox.md)), when there is one. Nothing after this opens a host path or dials.
6. **Read the state image** into a new `Kernel`, check every record, and make the objects, then **read the page image** into the address spaces.
7. **Run.** Each rewound call is reissued at its entry, with its deadline when it has one, the console's mode is applied to the host terminal, the input threads start, and the executors take the processes.

Any failure before step 7 ends the run with exit status 125 and a message, as a setup failure does, and nothing of the guest runs.

The machine's stdin, stdout, and stderr are the restoring process's, and the program isn't named: `--restore` with a program, or with a flag that changes the namespace or the engine, is a usage error, exit 2. `--checkpoint` may be given again, so a restored machine can be saved again.

### Clocks

The machine's monotonic clock goes on from where it was saved: on restore, the kernel adds an offset so its first reading is the checkpoint's last. So timers, timerfds, `tsleep`, and every saved deadline fire after the same remaining time they had, and a program measuring an interval sees no jump. The wall clock is the host's, as it always is, so it jumps forward by the time the checkpoint sat, as a laptop's does across a sleep. 9front's `/dev/bintime` and Linux's `CLOCK_MONOTONIC` and `CLOCK_BOOTTIME` follow the monotonic clock, and `CLOCK_REALTIME` and `/dev/time` the wall clock.

### Engines

Registers are saved as the engine interface's Ureg and Extra, so nothing in the image depends on the engine's own state. hcpu's code cache, the hypervisors' page tables, and sud's stubs are made again as the processes run. A checkpoint is still restored only on its own engine for now, because what the guest learned from `cpuid` or the arm64 ID registers, such as AVX state that sud leaves on, has to hold on the restoring host too.

## Rationale

**Rewinding calls instead of saving kernel stacks.** A parked process's continuation is a kernel stack of host frames, full of host addresses, laid out by the build that ran it. Saving it would tie a checkpoint to one binary of h9, and loading one would trust return addresses from a file, which no bundle from outside could be allowed to supply. A rewound call is a call number, its arguments, and a deadline. Rewinding is also what 9front needs, since it has no transparent restart to fall back on, and it's invisible to Linux programs, which see a call that took longer.

**Flushing 9P requests instead of draining them.** Waiting for every request to be answered would never finish with rio or acme on screen, since their clients' reads are answered only by input. A flush is the protocol's own way to take back a request, and servers are already tested on it by every note.

**A checkpoint per machine, not per process.** A process's state is mostly what it shares: its namespace, its pipes, and its servers. Saving one process would mean deciding what to do with every other end of everything it holds, and restoring it into a machine that isn't the one it came from. A machine is the unit h9 already runs, describes in a plan, and confines.

**Saving the host's process instead, as CRIU does.** That's Linux only, can't save a hypervisor's vCPUs or the web host, and would carry the host sockets and host paths that the bundle deliberately leaves out.

**Stored ranges instead of a sparse file.** The earlier design found its non-zero ranges with `SEEK_DATA` and `SEEK_HOLE` on a sparse page file. Hosts differ on holes (Windows marks them differently, and the web host has none), and a bundle moved between hosts may lose them. Explicit ranges make one file that's the same everywhere.

**File pages by content, not by mapping.** Saving a private file mapping's untouched pages as references is easy, since the mapping says which file they came from. But in the measured case almost all of the 540 MiB were in anonymous memory, copied there by the program. Only a content index finds them.

**Re-dialling outside conversations.** A TCP peer, a host command, or a 9P server outside the machine has state h9 never had, and a new conversation isn't the old one. Failing the fd lets the program reconnect as it would after a network failure. The plan's own mounts are different: they're how the machine was made, so they're made again.

**Checking digests.** A restored machine whose root changed under its overlay may be inconsistent: a program may have read a file the new root doesn't have. The digests make that refusal explicit where they exist. Host directories and 9P servers have no digest, and are taken as they are, as they are when any machine starts.

## Compatibility

- **CLI.** New flags: `--checkpoint FILE` and `--restore FILE`. `--restore` with a program, or with a flag that changes the plan's namespace or engine, exits 2. A restore that fails before the guest runs exits 125, as other setup failures do.
- **Plans.** A new plan line, `checkpoint FILE`, which binds `#κ` and lets FILE be written. `--print` writes it.
- **`Machine` API.** `Machine.checkpoint` and `Machine.restore`, and `Machine.Options.checkpoint`. Nothing existing changes.
- **Devices.** A new device, `#κ`, masked unless the plan has a `checkpoint` line. The device switch gains `save` and `restore`, optional.
- **Guests.** A machine that's never checkpointed behaves as before. A checkpointed one sees, at most, a call that took as long as the checkpoint, a short read where a 9P read spanned several requests, a jump in the wall clock after restore, and fds of lost conversations failing.
- **`third_party/`.** devdraw's images and screens are in structures private to drawterm's `kern/devdraw.c`, which h9 builds unchanged. Saving them needs devdraw ported to Zig in `src/kern/dev/`, as [kernel-port](kernel-port.md) did for the namespace core, so the vendored tree doesn't change.

## Security

- **The bundle is untrusted input.** The manifest has a cap on its size and on each field and list in it. Every record in the state image is checked before it's used: ids in range, lengths within the memory limit, devices within the plan's device mask, mappings inside their address space's layout, and page ranges inside their mappings and files. Nothing in it is a host address or a kernel pointer, so a crafted bundle can at worst make a machine whose guest state is wrong, which is no more than any guest program can do to itself.
- **A bundle can't widen its access.** It's restored under its plan, compiled as `--plan` compiles one, so it reaches what that plan reaches, which `--print` with `--restore` shows. Flags can narrow it further. Reopened files are opened beneath the plan's handles with the plan's rules, as the guest's own opens are, so a Chan in the image naming a path outside them is lost. Restoring a stranger's bundle is like running a stranger's plan, and should be read the same way.
- **Handles before the sandbox.** Restore opens every handle, and every file the page image refers to, before the host sandbox goes on, and nothing after.
- **What the bundle holds.** All of the guest's memory and its in-memory files, which can include credentials and keys. It's written with mode 0600, and `/dev/checkpoint` can be reached only by a machine whose plan names a `checkpoint` file.
- **`/dev/checkpoint` writes one host file**, the plan's, which the guest can't name or change. Its contents are the machine's own state, so a guest learns nothing from writing it, and taking a checkpoint is limited to one at a time.

## Done criteria

- [ ] `test "rc pipeline resumes after restore [checkpoint]"`: a 9front pipeline with data queued in its pipes is saved with `save stop` and restored, and finishes with the same output as a run without a checkpoint.
- [ ] `test "a blocked read is reissued, not interrupted [checkpoint]"`: a 9front process blocked reading a pipe, and one in `rendezvous`, and one in `sleep 2`, each see their call complete normally after restore, with no "interrupted" error and the sleep's remaining time kept.
- [ ] `test "a 9P request in flight is flushed and reissued [checkpoint]"`: a client blocked reading a file served by a 9P server in the same machine is restored and gets its reply once the server has data.
- [ ] `test "notes and semaphores survive restore [checkpoint]"`: a pending note is delivered, and a semaphore wait completes on a release made after restore.
- [ ] `test "Linux threads, futexes, and epoll survive restore [checkpoint]"`: a multithreaded Linux program blocked in `futex`, `epoll_wait`, and `nanosleep` resumes after restore, with its signal handlers and mask.
- [ ] `test "a host socket fails after restore [checkpoint]"`: a Linux socket connected through `#I` gets `ECONNRESET` after restore, and a `#U` file open before the checkpoint reads on from its offset.
- [ ] `test "page image refers to file pages [checkpoint]"`: a program that copies its own binary into its heap is saved, and the bundle is smaller than its data pages, with those pages recorded as file pages and restored on first touch.
- [ ] `test "a failed checkpoint resumes the machine [checkpoint]"`: a checkpoint whose settling times out, or whose writer fails, leaves the machine running, with each rewound call completing.
- [ ] `test "a bad bundle is refused [checkpoint]"`: a manifest over its cap, a wrong architecture or engine, a changed layer digest, a changed backing file, and a state image with an out-of-range id are each refused with exit 125, and nothing runs.
- [ ] `test "rio and acme redraw after restore [checkpoint]"`: rio with acme and a shell window on the headless screen is saved and restored, the screen's pixels match, and typing in the shell window reaches the shell.
- [ ] `test "a checkpoint restores on hcpu and on the host's hypervisor [checkpoint]"`: each case above that's engine-independent runs on every engine built in.
- [ ] The web host restores a checkpoint of a large program at its first prompt in under a tenth of its cold start, recorded under Updates with the sizes of the bundle's parts.

## Implementation

1. The `save` and `restore` entries in the device switch, and the state image's record format, with the kernel's own objects: processes, Pgrps, Fgrps, Egrps, Chans, pipes and queues, `#s`, `#e`, `#d`, and `#p`.
2. Pausing and settling: the executors' pause, rewind points in `park`'s callers, devmnt's flush, short reads, deadlines, the settle timeout, and resuming on failure.
3. The page image, with `Mm`'s per-range fill source, and the file table and its index.
4. The manifest, the bundle, `Machine.checkpoint`, `Machine.restore`, the restore order, and the machine's monotonic offset.
5. The CLI flags, the plan line, and `#κ`.
6. 9front's notes, rendezvous, and semaphores, and the Linux ABI's state: signals, thread groups, epoll, timers, System V segments, and ptys.
7. `#O` trees, the console, reopened devices, and lost Chans.
8. devdraw, ported to Zig, then saved.
9. The web host: a bundle read from and written to the page's storage, and the measurement in the Done criteria.

## Open issues

- **Restoring on another engine.** Registers are already engine-independent. What's missing is a way to show the guest only CPU features every engine has, so that a checkpoint from KVM could run on hcpu, and the reverse. That would let a checkpoint made natively be restored on the web host.
- **Child machines.** A machine with `#μ` children is saved without them, and their conversations are lost. Saving a tree of machines together is possible, since children share their parent's engine, but it's left for a proposal of its own, along with a parent checkpointing its child through `#μ`'s `ctl`.
- **A host-side trigger.** The CLI takes a checkpoint only when the guest asks. A host signal, such as `SIGUSR1`, or a trigger on output, as the measurement used, may be wanted.
- **Compression.** zstd compressed the measured data best after xz, and decompresses fastest. Which h9 uses, and whether the web host can read it without a large decoder, is open.
- **Graphics as its own proposal.** devdraw's port is the largest single step, and the rest is useful without it. If it lags, it may be split out, with this proposal refusing a checkpoint of a machine with a screen.
