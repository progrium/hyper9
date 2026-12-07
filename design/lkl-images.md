---
slug: lkl-images
title: Linux disk images through LKL
status: draft
created: 2026-12-04
authors: [progrium]
depends: []
areas: [cli, linux, roots]
branch: [claude/project-thread-qza6tp]
---

# Proposal: Linux disk images through LKL

## Abstract

`--image FILE[:DST[:OPTS]]` mounts the file system in a Linux disk image (ext4, btrfs, xfs, erofs, squashfs, or vfat) into the machine, by default on `#L`. h9 doesn't read the image itself: it starts `h9-lkl`, a separate program built from LKL (the Linux Kernel Library, the Linux kernel as a library), which mounts the image with Linux's own file system code and serves it over 9P2000.L on a socket h9 hands it. h9 mounts that connection as it mounts any 9P2000.L server ([dotl](epoch-0/dotl.md)), so Linux programs, 9front programs, `--serve` clients, and child machines all see the same tree.

The proposal also answers the question it started from: whether h9's Linux ABI should forward the syscalls it doesn't implement (io\_uring, bpf, unusual ioctls, and file systems) to an LKL instance. It shouldn't, and Rationale says why. Files are the part of that idea worth having, and they belong in the namespace, not behind a second syscall table.

## Background

### h9 today

- **Every Linux syscall is h9's own.** `dispatch` in `src/abi/linux/sys.zig` looks a call up by number and serves it, stubs it, or returns `-ENOSYS` with a line under `--trace`; there is no fallback. `mount`, `umount2`, `pivot_root`, `unshare`, and `setns` are `EPERM`; `ptrace`, `bpf`, and `perf_event_open` are `EPERM`; `io_uring_setup` is `ENOSYS`.
- **A Linux fd is a kernel `Chan`.** A Linux process keeps the same `Proc`, fd table, and namespace as a 9front one ([spec/abi-linux.md](../spec/abi-linux.md)); sockets are `/net` conversations opened through the namespace, and pipes, eventfds, epoll, and ptys are kernel devices. Paths resolve through the namespace, and exec, `mmap` of files, the page cache, `flock` and `fcntl` locks, and `ETXTBSY` all key on the `Chan`'s device and qid.
- **Linux trees come from host directories, archives, and 9P servers.** A disk image can't be a root unless something on the host unpacks it or serves it. `mkfs.ext4 -d` and friends make images from trees, but nothing reads one back into a machine. [host-metadata](host-metadata.md) exists because host directories can't hold Linux owners, modes, device nodes, and case-distinct names; an ext4 image holds all of them natively.
- **9P2000.L mounts already work.** `--url tcp://HOST:PORT:#L:rw`, `dotlfs`, and a namespace file's `mount` reach a .L server through [dotl](epoch-0/dotl.md)'s translator.
- **9front disk images were declined.** [image-roots](epoch-0/image-roots.md) proposed running 9front's own file servers over a 9front image, and was declined because nobody needed it. Linux images are a different need: they're what Linux tooling produces (cloud images, `mkosi`, `mkfs -d`, Docker's `--output type=...` exports, Android and embedded builds), and there's no 9front or host program to serve them.

### LKL

LKL ([lkl/linux](https://github.com/lkl/linux)) is a Linux architecture port, `arch/lkl`, that builds the kernel as a library: `lkl_start_kernel` boots it on host threads, `lkl_disk_add` gives it a block device backed by a host file, and `lkl_sys_*` makes its syscalls. It's maintained, tracks mainline (6.18 at the time of writing, last merged the day before this draft), ships `lklfuse`, `cptofs`, and `fs2tar`, and runs on Linux, FreeBSD, and Windows hosts. It's no-MMU by default: there's one address space, and the kernel's `copy_from_user` is a plain copy from a host pointer. It's GPLv2, as the kernel is; h9 is MIT.

### A spike

A spike on an x86\_64 Linux host (the sud engine), with the spike's code in the project files under `lkl-spike/`:

- **LKL itself.** `make -C tools/lkl` with the default config plus `CONFIG_BPF_SYSCALL` took 3m47s on four cores. The stripped library is 14.6 MB with ext4, xfs, btrfs, vfat, IPv4 and IPv6, io\_uring, and bpf. Boot took 52 to 60 ms and raised the process's peak RSS from 4.6 MB to 20 MB with `mem=64M`; mounting a 64 MB ext4 image took 2 to 3 ms.
- **A call into it** cost about 250 ns (`lkl_sys_getpid`, against 65 to 80 ns for the host's own), and a 4 KiB `pread64` of a cached file about 210 to 340 ns.
- **io\_uring and bpf work inside it.** `io_uring_setup`, the ring's `mmap`, and `io_uring_enter` with a NOP and a READ of `/dev/zero` completed, and `bpf(BPF_MAP_CREATE)` made an array map. The READ wrote into a buffer named by a raw host pointer in the SQE, which LKL copied to without any check.
- **An image as a root.** `lkl9p`, about 350 lines of Go on [hugelgupf/p9](https://github.com/hugelgupf/p9) linking `liblkl.a`, served an ext4 image over 9P2000.L. Unchanged h9 ran a static busybox from it with `h9 --engine sud --url 'tcp://127.0.0.1:5640:#L:rw' /bin/busybox sh -c ...`: `uname`, `ls -la`, `cat`, `stat`, `mkdir`, writing a file, `ln -s`, and `mv` all worked, and after the server synced and unmounted on `SIGTERM`, `debugfs` read the new files from the image and `e2fsck -fn` found nothing wrong.
- **Speed.** Reading busybox (2 MB) ten times took 0.68 s from the LKL server against 0.66 s from the same Go 9P server serving the same tree from host files, and 0.14 s with `--dir`. LKL added almost nothing; the cost is that server's 9P path, which the spike didn't tune (it serializes every call into LKL behind one lock).
- **Gaps the spike left.** LKL's clock started at 0, so new files were dated 1970, until the server sets the time at boot. The server reported a fixed `statfs`.

## Proposal

### The flag

```sh
h9 --image ubuntu.ext4 bash                           # the image's tree on #L, writes ephemeral
h9 --image data.btrfs:/mnt/data:rw sh -c '...'       # writes reach the image
h9 --image rootfs.erofs --dir ./work:/work make
h9 --image disk.img:#L:part=2,fs=ext4 ...            # a partition of a partitioned image
```

`--image FILE[:DST[:OPTS]]` joins the mount flags (MANUAL chapter 25), with DST defaulting to `#L` as `--dir` does for a Linux tree, and the usual `ro`, `rw`, `eph`, and `up` options. Two more options are its own:

- `fs=TYPE` names the file system. Without it, `h9-lkl` tries the types its build has, as `mount -t auto` does.
- `part=N` picks a partition of an image with an MBR or GPT table. Without it, a partitioned image's first Linux partition is used.

The image file is opened read-only unless the mount is `rw` or `up`, and its path joins the access rules as `--dir`'s does: readable, or writable with `rw` or `up`. An `eph` mount (the default on `#L`) never writes the image: writes land in h9's in-memory overlay above it, as with any 9P root, and the image is mounted read-only inside LKL. `Machine.Options`' `Mount` gains a source of kind `image` with the same fields.

### h9-lkl

`h9-lkl` is its own program, built from LKL and a 9P2000.L server, and never linked into h9:

- **Started by h9.** For each `--image`, h9 makes a socketpair, starts `h9-lkl` with one end as its stdin and the image's fd as fd 3, and mounts the other end as a 9P2000.L connection. `h9-lkl` gets no path to open and needs no network; it boots LKL with only the memory its cache needs (`--image-memory`, 64 MiB by default), adds fd 3 as a disk, mounts it, and serves until its stdin closes, when it syncs, unmounts, and exits. One `h9-lkl` serves one image, so a crash or a corrupt image takes down that mount, never h9.
- **Found** beside the `h9` binary, then on `PATH`, then at `$H9_LKL`. Without one, `--image` is a usage error that says how to get it (exit 2).
- **Sandboxed** as h9's other host helpers are where [host-sandbox](host-sandbox.md) applies: it reads and writes the one fd it was given and nothing else.
- **Served attributes are Linux's.** Owners, groups, modes, device numbers, symlinks, hard links, xattrs, and inode numbers come from the image as they are, which is what [host-metadata](host-metadata.md) has to emulate for host trees. `Tstatfs` is the image's, and the clock is set from the host's at boot.
- **Its own repository and license.** `h9-lkl` is GPLv2, in its own repository with LKL as a submodule pinned to a release, and its release archives ship next to h9's. h9's release can bundle the binary beside `h9` (mere aggregation), but h9 never links it.

### What the guest sees

The image's tree is an ordinary .L mount: a Linux program sees owners, modes, links, and device nodes as the image has them (opening a device node still goes to h9's `/dev`, never to LKL); a 9front program sees it through dotl's translation, with names, sizes, and times; `--serve` exports it like any other part of the namespace; and `h9 --print` shows it in a form `--ns` replays (see Open issues).

## Rationale

### Why not forward syscalls to LKL

Forwarding was the question this proposal began with: keep h9's syscall layer, and send the calls it doesn't serve (`ENOSYS` and the `EPERM` refusals) to an LKL instance instead of writing them. The spike shows LKL can run them; it also shows why h9 shouldn't route them there.

- **LKL's objects don't meet h9's.** A forwarded `io_uring_setup` makes a ring inside LKL, and its SQEs name LKL's fds; it can't read an h9 pipe, a `/net` socket, a `#U` file, or a 9P mount. A forwarded `bpf` program attaches to LKL's sockets and tracepoints, which no h9 process uses. A forwarded `epoll` can't watch h9's fds, and h9's `poll` can't watch LKL's. Each forwarded family is useful only for objects that are also in LKL, so forwarding one family drags the next behind it, until the program's files, sockets, and pipes all live in LKL and h9 is a loader for a second kernel. That's the direction of a Linux VM (the linux-vm draft that predates this directory's current proposals) with a weaker boundary, not a fallback.
- **Pointers.** LKL is no-MMU: a syscall's pointer arguments are host addresses it copies to and from without a check. h9's own calls copy guest memory through `readMem`, `writeMem`, and `hostSlice`, which check each address against the process's `Mm`. A forwarded call would need the same marshalling per call (a description of every pointer argument and struct it points into), and an io\_uring SQE's buffer address is read asynchronously, by a kernel worker, after the syscall returns, so it can't be checked at all. One unchecked guest pointer in an in-process LKL is a write anywhere in h9's address space: a sandbox escape. LKL's optional MMU mode gives LKL its own user address range in the host process, not the guest's, so it doesn't help.
- **Process, memory, and signal state can't be split.** `clone`, `execve`, `mmap`, `mprotect`, `futex`, signals, `prctl`, and `/proc` are h9's, and LKL has its own idea of each. Forwarded calls run as an LKL task that isn't the calling process: its pid, creds, rlimits, cwd, and signal mask are LKL's. `ioctl` on an h9 fd can't be forwarded at all, since LKL doesn't have the fd.
- **License.** An h9 that links LKL is a GPLv2 binary. h9 is MIT and is meant to be embedded ([libh9](libh9.md)); in-process forwarding would change what every embedder ships.
- **Moving LKL out of process fixes the license and the pointers, and makes forwarding a protocol.** Every forwarded call then marshals its arguments and copies its buffers over a channel, for a family whose objects still don't meet h9's. For files, that protocol already exists and h9 already speaks it: 9P2000.L. For the rest there's no protocol to reuse, and no workload yet that would justify one.

So the families that motivated forwarding go elsewhere:

| Family | Where it goes |
| --- | --- |
| ext4, btrfs, xfs, erofs, squashfs, vfat | This proposal: a namespace mount, served by LKL out of process |
| io\_uring | h9's own, if a workload needs it: a ring in guest memory whose operations run as h9's own `read`, `write`, `poll`, and so on over h9's fds, as gVisor and Fuchsia's Starnix do it. LKL's ring can't reach h9's fds. |
| bpf, perf\_event\_open, ptrace | Stay refused. Their objects are a kernel's internals, and the programs that need them (debuggers, tracers, Cilium) need the real kernel: a Linux VM. |
| `mount -t ext4` from inside the guest | A later proposal could let a Linux `mount` of an image file start `h9-lkl` the same way, once `--image` exists |
| Linux networking (netfilter, raw sockets, `tc`) | Out of scope. An LKL-backed `/net` is conceivable, as `/net` is already a namespace mount, but nothing asks for it |
| Unusual ioctls | Per ioctl, in h9. Each one is on an h9 fd, which LKL doesn't have |

### Why 9P, and not an in-kernel device

The file systems could also be reached from a device in h9's kernel (say `#ℓ`) whose `Chan`s wrap LKL fds, avoiding 9P's marshalling. It's rejected for the same two reasons as in-process forwarding: it links LKL into h9, and it puts a whole Linux kernel's file system code, run on images the guest may have written, in h9's address space. 9P2000.L gives, for free:

- **One mount for every view.** 9front programs, Linux programs, `--serve` clients, child machines, and remote machines see the image through the paths they already use, because it's in the namespace and not behind the Linux syscall table.
- **Process isolation.** A btrfs bug, a hostile image, or an LKL panic kills one `h9-lkl` and fails that mount's calls.
- **Distribution.** The same `h9-lkl`, run by hand with `--listen`, serves an image to a machine on another host, or to the web host over `--url wss://`, where LKL itself can't run.
- **No new h9 code paths.** The guest-facing side is dotl, which is already built and tested.

The spike's cost was in the 9P path, not LKL, and a .L server that pipelines requests (dotl already reads ahead a whole `msize`) can close most of the gap with `--dir`.

### Alternatives

- **lklfuse plus `--dir`.** Works today on Linux hosts with FUSE, but needs FUSE (not on macOS without macFUSE, and not in most containers or on Windows), a host mount point, and host privileges, and loses owners and modes through `#U`.
- **Native Zig readers for ext4 or erofs.** Read-only erofs or squashfs readers are small and would avoid LKL. They'd be a second implementation of each file system, read-only, and they'd never cover btrfs or xfs or writes. If a read-only erofs root becomes the common case, a native reader is a reasonable later addition beside this.
- **A Linux VM.** Gives exact semantics for everything, including bpf and io\_uring, at the cost of a kernel boot, a VM boundary, and a separate process model. It remains the answer for the families in the table that stay refused.

## Compatibility

A new mount flag, `--image`, and a new mount source kind in `Machine.Options`. No existing flag, exit code, or default changes. `--image` without an `h9-lkl` is exit 2. Nothing in `third_party/` changes: LKL lives in `h9-lkl`'s repository, not h9's.

## Security

The guest newly reaches Linux's file system code for the image's type, running in `h9-lkl`, on an image it may have written itself (an `rw` mount). That code is the least trusted thing h9 would run, which is why it's out of process: `h9-lkl` holds only the image's fd and its 9P socket, runs under the host sandbox where there is one, and can't reach h9's memory. A hostile image can crash or wedge its `h9-lkl`; h9 treats that as a 9P server that went away. The image path is checked by the same access rules as `--dir`, and an `eph` mount opens it read-only.

## Done criteria

- [ ] `h9 --image FILE` runs a Linux program from an ext4 image on `#L`, with the image's owners, modes, and symlinks: `test "busybox from an ext4 image [lkl-images]"`.
- [ ] An `rw` image keeps a program's writes, and `e2fsck -fn` finds the image clean after the machine exits: `test "writes reach an rw ext4 image [lkl-images]"`.
- [ ] An `eph` image is never written: its bytes are unchanged after a program writes to its tree: `test "an eph image stays unchanged [lkl-images]"`.
- [ ] btrfs, xfs, erofs, and vfat images mount with `fs=` and by detection: `test "image types [lkl-images]"`.
- [ ] `part=N` mounts a partition of a GPT image: `test "a partition of an image [lkl-images]"`.
- [ ] A 9front program reads the image's tree, and `--serve` exports it: `test "an image from 9front and over serve [lkl-images]"`.
- [ ] `h9-lkl` killed mid-run fails the mount's calls with an error, and h9 and the rest of the machine keep running: `test "h9-lkl exits [lkl-images]"`.
- [ ] `--image` without `h9-lkl` is exit 2, with a message naming it.
- [ ] MANUAL.md documents `--image` and `h9-lkl`.

## Implementation

1. Create the `h9-lkl` repository: LKL pinned as a submodule, the spike's server rewritten in C on LKL's API (no Go runtime in the same process as LKL's threads), serving 9P2000.L on stdin, with the clock, `statfs`, xattrs, and locks filled in, and requests served concurrently on LKL syscall threads.
2. Release builds of `h9-lkl` for linux-amd64, linux-arm64, and windows-amd64 (LKL's hosts), and a check of macOS (see Open issues).
3. In h9: `--image` in `src/cli.zig`, the `image` mount source in `Machine.Options`, starting `h9-lkl` on a socketpair and mounting it with dotl's translator, and `--print`'s form of it.
4. The cases above, skipped when no `h9-lkl` is found, and `mkfs`-made fixtures built at test time.
5. MANUAL.md, and the spec once it's built.

## Open issues

- **macOS.** LKL's POSIX host targets Linux and FreeBSD. Whether `arch/lkl` builds and runs on macOS (Mach-O, its threads and timers) is unverified, and macOS is where host-directory metadata is weakest, so it's where images would help most. If LKL can't run there, `h9-lkl` could run in a small Linux VM or on another host, served over `--url`.
- **Speed.** The spike read at about a fifth of `--dir`'s speed, mostly in its untuned Go server. A C server with concurrent requests needs measuring before this is accepted.
- **Memory.** Each `h9-lkl` is a kernel with its own page cache (20 MB RSS at boot in the spike). Whether one `h9-lkl` should serve every image of a machine, or of every machine in an h9 process, is open; one per image is simpler and isolates better.
- **A guest's `mount`.** Whether a Linux `mount -t ext4 FILE DIR` should start an `h9-lkl` is left for a later proposal.
- **Namespace syntax.** How `--print` and namespace files name an image mount, so `--ns` can replay it, is open: a new `#` device that starts `h9-lkl`, or a `mount` of a helper command's connection.
- **Bundling.** Whether h9's own release archives should include `h9-lkl`, or it's a separate download, depends on how the GPL aggregation is presented to embedders.
