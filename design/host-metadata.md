---
slug: host-metadata
title: Owners and names for Linux trees on host directories
status: draft
created: 2026-12-03
authors: [progrium]
depends: [upper-layers]
areas: [kern, linux, sandbox, cli, api]
branch: []
---

# Proposal: Owners and names for Linux trees on host directories

## Abstract

A Linux tree on a host directory loses what the host can't hold: owners, modes the host won't keep, device nodes, and names that the host's file system refuses or folds together. On a case-insensitive Mac or a Windows host, a package install into an [up layer](epoch-0/upper-layers.md) can silently merge two files whose names differ only in case, and a guest's `chown` or `mknod` vanishes or fails everywhere. This proposal adds `meta`, a property of a `#U` tree that is on by default for host trees on `#L`, including their up layers. A tree with `meta` keeps each file's guest owner, mode, and device type in a record on the file itself (an extended attribute on Linux and macOS, and WSL's own extended attributes on Windows), gives a name the host can't store as is an escaped form (`~h9~` and the name with its unsafe bytes as `%XX`), and hides host clutter such as `.DS_Store`, `._*`, and `Thumbs.db` from the guest. Nothing about the host's view of the tree gets more permissive: records are never applied to the host as owners, setuid bits, or devices. [h9x](https://github.com/progrium/h9x), which builds every step into up layers and now runs on macOS and Windows, is the motivation.

## Background

### h9 today

- **Owners are the caller's.** A Linux process's `stat` reports every file as owned by its own effective uid and gid ([spec/abi-linux.md](../spec/abi-linux.md)), and `chown`, `lchown`, `fchown`, and `fchownat` check that the name exists and change nothing (`chownAt` in `src/abi/linux/sys.zig`). `#U` fills a `Dir`'s owners with `eve` on every host.
- **Modes are the host's.** On POSIX hosts, `chmod` is the host's `chmod` of the file. On Windows, `#U` shows owner bits only, `0700`, `0600`, or `0500` (`wfdtodmode` in `src/host/devfs_win32.zig`), and a guest's group, other, setuid, setgid, and sticky bits are lost. The web host keeps the bits a create or wstat gave in memory for the machine's life (`wmodeset` in `src/host/devfs_posix.zig`), since WASI has none.
- **Devices and sockets are `EPERM`.** `mknod` makes FIFOs and regular files ([linux-fifo](epoch-0/linux-fifo.md)) and refuses character devices, block devices, and sockets.
- **Names are the host's.** A guest's name goes to the host as its bytes. On a case-insensitive volume (macOS's default APFS, NTFS, and casefolded ext4 directories), creating `Foo` beside `foo` opens `foo`, so two files the guest thinks are separate share one host file. On Windows, a name with `<>:"\|?*`, a control character, a trailing dot or space, or a reserved device name (`CON`, `NUL`, `COM1`, and so on) fails or reaches something other than a file. A name that isn't valid UTF-8 can't be stored on APFS or NTFS at all.
- **The policy already folds names.** `src/host/fscheck.c` checks an existing entry by its canonical name (case, 8.3 short names, and trailing dots folded), so another spelling can't dodge an access rule on a case-insensitive file system. That keeps the sandbox right; it doesn't keep two guest files apart.
- **Up layers have the same open issue.** [upper-layers](epoch-0/upper-layers.md) says a host layer's files are owned by the user h9 runs as, and "if the guest's `chown` should survive, the layer would need to record owners somewhere."

### Why it matters now

- **h9x runs on macOS and Windows.** h9x's prototype proposal (`prototype` in [h9x](https://github.com/progrium/h9x)) has been checked on an Apple Silicon Mac, and it builds and runs on Windows. Each build step writes an up layer under h9x's cache, which on a Mac is on a case-insensitive APFS volume unless the user made it otherwise. Linux trees do contain names that differ only in case: the Linux kernel's netfilter headers (`xt_DSCP.h` and `xt_dscp.h`, among others) are the classic case, and an `apk add linux-headers` into a layer on such a volume merges them.
- **Layers are packed from the host tree.** h9x packs a layer by reading the directory, so whatever the host lost (owners, setuid bits, device nodes, and colliding names) is lost from the image too. A `sudo` or `ping` binary in an image built on a Mac loses its setuid bit; one built on Linux keeps it only because the host kept it.
- **Other in-process Linux sandboxes solve the same problems.** One that runs Linux programs on macOS, Windows, and Linux keeps POSIX metadata for host directories in a sidecar journal per tree, framed with CRC-32C and keyed by host file identity; escapes reserved names, illegal characters, and case collisions on case-insensitive and Windows volumes; and hides `.DS_Store`, `._*`, and `Thumbs.db` from the guest. This proposal takes those goals and most of those name rules, and stores records differently (see Rationale).

## Proposal

### Where it's on

`meta` is a property of a `#U` tree, set by a mount option:

| Mount | `meta` |
| --- | --- |
| `--dir` on `#L`, or under it, including an `up` one | On, unless the mount says `nometa` |
| `--dir` anywhere else | Off, unless the mount says `meta` |
| The cwd, `--readable`, and `--writable` paths | Off |

```sh
h9 --dir ./alpine:#L --dir ./deps:#L:up sh -c 'apk add linux-headers && chown -R 1000:1000 /home/app'
h9 --dir ./data:/mnt/data:rw:meta sh -c 'chown postgres:postgres /mnt/data'
h9 --dir ./src:#L/app:nometa ...
```

- **Linux trees are what need it,** and on `#L` the guest is a Linux program that expects owners to stick and names to be bytes. A 9front tree or the user's own working directory keeps today's behavior, where a file the guest writes is a plain host file the user's tools see as it is.
- **The same on every host.** `meta` doesn't depend on the host's OS or volume, so a layer made on Linux and one made on a Mac carry the same records. Only the name rules below depend on the volume, since a case-sensitive volume needs no escapes.
- **`meta` and `nometa` conflict** with each other (exit 2), and `meta` on a source that isn't a `#U` tree is a usage error.

In namespace syntax a `meta` tree is attached as `#U!m/path`, or `#U!cm/path` when it's also contained ([symlinks-in-root](epoch-0/symlinks-in-root.md)), so `--print`, `--ns`, and `/proc/n/ns` show and replay it. `Machine.Options`' `Mount` gains `meta: ?bool`, where null means the default above.

### Records

A file in a `meta` tree can have a record of its guest owner, group, mode, and device number. A file without one is owned by uid 0 and gid 0, the owners of every file in a Linux root, and its mode is the host's as now.

| Host | Where the record is |
| --- | --- |
| Linux and macOS | An extended attribute, `user.h9.stat`, on the file: text, `UID:GID:MODE`, with MODE in octal including the type bits, and `:MAJOR:MINOR` after it for a device |
| Windows (NTFS) | WSL's extended attributes, `$LXUID`, `$LXGID`, `$LXMOD`, and `$LXDEV`, in WSL's layout, so WSL with its `metadata` mount option and h9 read each other's owners |
| A volume without extended attributes (FAT, exFAT, some network shares, and the web host's WASI) | In memory, by file identity, for the machine's life, as the web host keeps modes now. h9 warns once per tree that owners won't outlast the run. |

- **What writes one.** A Linux `chown`, `lchown`, `fchown`, or `fchownat`; a `chmod` whose mode the host won't hold (below); a `mknod` of a device or socket; and a create by a process whose effective uid or gid isn't 0, so the file is owned by its creator. `chown` follows Linux's rules: a process with euid 0 can change both, and another can change only the group of a file it owns, to one of its groups; anything else is `EPERM`. A record that would say what having no record says is removed instead.
- **What reads one.** `getattr` on a `meta` tree reports `Auid`, `Agid`, and `Ardev` from the record, or the defaults. The Linux ABI's `stat` uses them where the device reports them, and the caller's euid and gid elsewhere, so trees without `meta` read as now.
- **Modes the host keeps.** On a POSIX host, the host file keeps the guest's permission bits, but always readable and writable by the user h9 runs as (and searchable, for a directory), and never setuid, setgid, or sticky. When the guest's mode differs from what the host file got, the record holds the guest's mode. On Windows, every mode that isn't what `wfdtodmode` would show is recorded. So `chmod 4755 /usr/bin/sudo` and `chmod 000 secret` both stat as the guest set them, and h9 can still read and copy both files.
- **Hard links and renames carry records,** since a record is on the file, not beside it. A guest's write-to-temp-and-rename keeps the temp file's record, and a host `cp -p`, `rsync -X`, or `tar --xattrs` keeps them too.
- **Up layers copy records up.** A copy up copies the record with the file. A `chown` of a file only below copies it up first, as a `chmod` does now, and a `chown` of a directory only below makes the directory in the layer with the record.
- **Records are parsed strictly.** One that's malformed or longer than 64 bytes is ignored, as if there were none.
- **Guest extended attributes** (`getxattr`, `setxattr`, and the rest) are still `ENOTSUP`. A guest can't read or write `user.h9.stat`.

### Device nodes and sockets

On a `meta` tree, `mknod` of a character device, block device, or socket makes an empty host file with a record of its type and device number, instead of `EPERM`. It stats, lists, and archives as the guest made it: `S_IFCHR`, `S_IFBLK`, or `S_IFSOCK`, `DT_CHR`, `DT_BLK`, or `DT_SOCK`, and its `st_rdev`. Opening one is `EACCES`, as on a Linux mount with `nodev`, and a socket file can't be connected to. Removing and renaming one are a file's. The kernel's `Dir` carries the type in mode bits beside `H9_DMFIFO`, as 9P2000.u does, so the Plan 9 side lists them too. A Unix socket a guest `bind`s on a `meta` tree is a host socket as now.

### Names

On a `meta` tree, a guest name that the host can't hold as is gets an escaped form on the host: `~h9~` and then the name, with each byte outside `[a-z0-9._-]` written as `%` and two lowercase hex digits. `Foo.h` beside `foo.h` is `~h9~%46oo.h` on the host. The guest sees and uses only the name it made.

A name is escaped when:

| Case | Where |
| --- | --- |
| It isn't valid UTF-8 | APFS, HFS+, and NTFS |
| It has a character the host refuses (`<>:"\|?*` or a control character), or ends with a dot or a space | Windows |
| It's a reserved device name, with or without an extension (`CON`, `PRN`, `AUX`, `NUL`, `COM1` to `COM9`, and `LPT1` to `LPT9`, in any case) | Windows |
| It has a byte that isn't ASCII, on a volume that doesn't keep normalization | HFS+ |
| Another entry in the directory has a name the host treats as the same but whose bytes differ | Any case-insensitive or normalization-insensitive directory |
| It begins with `~h9~` | Everywhere, so every escaped name decodes to one guest name |
| It's a name h9 hides (below) | macOS and Windows |

- **Bytes are the name.** A walk on a case-insensitive directory that finds a host entry checks that the entry's own name has the guest's bytes (the name a listing gives, or `F_GETPATH` on macOS and the final path on Windows, as `fscheck.c` already reads). If it doesn't, the walk tries the escaped form. A create checks the same way before making a plain name, and makes the escaped one if another entry already holds the plain name. A guest that renames `foo` to `Foo` renames the host file in place, since the only entry with that name is the one being renamed.
- **Escapes are stable.** Removing `foo` doesn't rename `~h9~%46oo` back to `Foo`, so the host name of a file doesn't change under a host tool or a running guest.
- **Which directories fold.** h9 asks the host once per tree and caches it: `pathconf(_PC_CASE_SENSITIVE)` on macOS, the directory's `FILE_CASE_SENSITIVE_INFORMATION` on Windows (so a directory the user made case-sensitive, and everything made in it, needs no escapes), and `FS_CASEFOLD_FL` on a Linux directory. A case-sensitive Linux file system, the common one, escapes only names that begin with `~h9~`.
- **Whiteouts are names like any other.** An up layer's `.wh.Foo` beside `.wh.foo` is escaped as any name would be, and the union finds it through the same walk, so whiteouts work on case-insensitive volumes.
- **Too long.** A name whose escaped form is longer than the host allows is `ENAMETOOLONG`.
- **Off a `meta` tree** names are the host's, as now.

### Hidden names

On a `meta` tree on macOS or Windows, `.DS_Store`, names starting with `._`, `Thumbs.db`, and `desktop.ini` that the host made are left out of directory reads, and a walk to one misses, so Finder and Explorer's files never land in a guest's view or a layer's packed form. A guest that makes such a name gets an escaped one, which it sees as usual. Removing a directory whose only host entries are hidden ones removes them first, so `rmdir` doesn't fail with "directory not empty" because Finder looked at it.

### Packing layers

A tool that reads a layer from the host, such as h9x's packer, reads records and decodes `~h9~` names to write a tar with the guest's owners, modes, devices, and names. `tar -C layer -cf layer.tar .` on the host still works for a layer without records or escapes, and otherwise gives the host's view. h9's own `--archive` reads a tar's owners into the `#O` tree as now; a `meta` tree on `#L` stacked with it reads the same.

## Rationale

**Records on the file, not in a journal.** A sidecar journal is one file per tree, keyed by host file identity (device, inode, and birth time; `FILE_ID_INFO` on Windows), with path keys where a volume has no stable identity, and adopts the old record when a temp file is renamed over a file. That works, and needs every write to the tree to go through the sandbox: a file the host moves, copies, or replaces loses or keeps the wrong record, two machines sharing a tree need a lock or a merge, and the journal is a file in the tree that every host tool, including `tar`, sees. An extended attribute moves with the file through host renames, hard links, and `cp -p`, needs no lock, can't go stale against a renamed file, and is invisible to a guest's listing. Every host h9 runs natively on has them on its default file system (ext4, Btrfs, XFS, APFS, and NTFS). The cost is a `getxattr` for each file h9 stats or lists on a `meta` tree, which is why it's off on trees that aren't Linux ones.

**WSL's attributes on Windows.** NTFS's extended attributes aren't POSIX xattrs, and WSL already defines four for exactly this. Using them means a layer h9 makes on a Windows host reads with the right owners in WSL, and one WSL made reads right in h9. h9 already makes WSL's links and FIFOs there ([linux-fifo](epoch-0/linux-fifo.md), [linux-symlinks](epoch-0/linux-symlinks.md)).

**Rejected: real host owners.** h9 runs unprivileged, so it can't `chown` to another user, and when it does run as root, giving a guest the host's `chown`, setuid, and `mknod` would hand it the host. Records give the guest Linux's view and the host nothing.

**Rejected: on for every `#U` tree.** The user's working directory and their 9front trees are theirs. Putting attributes on a source tree because a build ran `chown` in it, escaping its names, or hiding its `.DS_Store` would surprise the user's own tools, and costs an attribute read per stat on trees that don't need it.

**Rejected: on only on case-insensitive volumes.** Owners matter on Linux hosts too: a layer built on Linux today loses its `chown`s as surely as one built on a Mac. And a layer has to mean the same on every host, so records can't depend on where it was made. Only escapes depend on the volume, because only there does the host change names.

**Rejected: on only for up layers.** A Linux root on `#L` is usually a layer that h9 or another tool made earlier, and it has to read with the owners it was made with. Reading records on every `#L` member and writing them where the guest writes is the same rule `upper-layers` uses for whiteouts.

**Escaping, not refusing.** Refusing a name that collides by case, as the host would, breaks the install that needed both files, and does it silently on hosts where the guest's `O_EXCL` create succeeds on the other file. Escaping keeps both, and the host sees two files with readable names.

**Escape only what needs it.** Escaping every name with an uppercase letter or a non-ASCII byte would make a whole tree unreadable on the host to fix a rare collision. Escaping only the second of two colliding names means the host name of a file depends on which came first, but both names stay stable once made, which is what host tools need.

**The `~h9~` form.** It's ASCII, legal on every host, needs no table to decode, can't fold into another escaped name (it has no uppercase and no non-ASCII bytes), and can't collide with a plain name, since a guest name starting with `~h9~` is itself escaped. `%XX` keeps most of a name readable on the host.

**Bytes, not NFC.** Retrying a lookup in NFC on APFS would find a host-made name by its other normalization. A Linux program names files by bytes it made or listed, so h9 matches bytes exactly and escapes the second of two names APFS would treat as one, which needs no normalization tables.

**Rejected: per-directory case sensitivity on Windows.** WSL marks the directories it makes case-sensitive, and new directories inherit the flag. Setting it needs an elevated process and an empty directory on NTFS, which h9 usually isn't and doesn't have. h9 does honor a directory the user marked, and an h9x cache in such a directory needs no escapes.

**Rejected: requiring a case-sensitive volume.** h9x can put its cache on a case-sensitive APFS volume, and should consider it, but h9 can't require that of every `--dir`, and a user's `--dir ./layer:#L:up` in their home directory would still merge files.

**Hiding clutter.** Finder writes `.DS_Store` into any directory it shows, and AppleDouble `._` files appear on volumes without extended attributes. In a layer, they become part of the image, and in a listing they confuse tools that count files. Hiding them only on `meta` trees, on the hosts that make them, keeps a Linux host's trees exactly as they are.

## Compatibility

- **CLI:** new mount options `meta` and `nometa`. Exit codes are unchanged.
- **`#L` trees:** files stat as owned by 0:0, or by their record, instead of by the caller's uid. A guest running as root, the default, sees no change. `chown` by a non-root process now fails where Linux's would. Names that used to merge on a case-insensitive volume are now separate files, and `.DS_Store` and its kind no longer list on macOS and Windows.
- **Existing layers** have no records and no `~h9~` names, so they read as before, except for owners as above.
- **Namespace syntax:** `#U!m` and `#U!cm` attach specs.
- **`Machine.Options`:** `Mount.meta`.
- **Sandbox defaults:** unchanged. `meta` changes how a tree reads, not what's reachable.
- **Other proposals:** answers upper-layers' open issue on owners. A `meta` tree served over 9P2000.L by `--serve` reports the recorded owners, since the server reads `getattr`.
- **Root tree and `third_party/`:** unchanged.

## Security

- **Nothing reaches the host as privilege.** Records are never applied as host owners, host setuid, setgid, or sticky bits, or host device nodes. A device the guest makes is an empty file that can't be opened, and a setuid file is an ordinary host file with an attribute.
- **Windows device names can't be made.** A reserved name always goes to the host escaped, so a guest's name never reaches a Win32 call as `CON` or `COM1`.
- **Records are untrusted input.** A layer from elsewhere can say any file is setuid root, as any OCI layer can. h9 doesn't enforce uids within a machine, so a record changes what `stat` says, not what the guest can reach. Records are parsed strictly and bounded in size.
- **Access rules see host names.** The policy checks the escaped host name as it checks any name, and an escaped name stays inside the directory it's in, since `%` escapes `/` and every other byte that could change its meaning.
- **Hidden names** are hidden only from the guest's view. A guest can't remove a hidden file except by removing its directory.

## Done criteria

Demo: on an Apple Silicon Mac, with the layers on the default APFS volume, one run installs a package whose files collide by case and sets owners and a setuid bit, the next reads them, and the packed layer has them:

```sh
h9 --dir ./alpine:#L --dir ./deps:#L:up sh -c 'apk add linux-headers && adduser -D app && chown app:app /home/app && chmod 4755 /bin/busybox && mknod /dev/null2 c 1 3'
h9 --dir ./alpine:#L --dir ./deps:#L sh -c 'ls /usr/include/linux/netfilter/xt_DSCP.h /usr/include/linux/netfilter/xt_dscp.h && stat -c "%U %a" /home/app /bin/busybox && stat -c %t:%T /dev/null2'
```

Integration cases:

- [ ] `test "chown on a meta tree survives a second run [host-metadata]"`
- [ ] `test "a file without a record stats as 0:0 on a meta tree and as the caller off one [host-metadata]"`
- [ ] `test "chown by a non-root process follows Linux's rules [host-metadata]"`
- [ ] `test "a create by a non-root process records its owner [host-metadata]"`
- [ ] `test "setuid and mode 000 are recorded, and the host file stays readable [host-metadata]"`
- [ ] `test "mknod of a device makes a recorded file that stats and won't open [host-metadata]"`
- [ ] `test "a rename over a file keeps the renamed file's record [host-metadata]"`
- [ ] `test "copy up copies the record, and chown of a file below copies it up [host-metadata]"`
- [ ] `test "names that differ by case are two files on a case-insensitive volume [host-metadata]"`
- [ ] `test "a whiteout that differs by case from another is its own file [host-metadata]"`
- [ ] `test "Windows-illegal and reserved names round-trip through escapes [host-metadata]"`
- [ ] `test "a guest name starting with ~h9~ is escaped [host-metadata]"`
- [ ] `test "rename to a name differing only in case renames in place [host-metadata]"`
- [ ] `test ".DS_Store, ._ files, and Thumbs.db are hidden, and rmdir removes them [host-metadata]"`
- [ ] `test "nometa on #L and meta elsewhere, and their conflict [host-metadata]"`
- [ ] `test "--print writes #U!cm, and it replays with --ns [host-metadata]"`
- [ ] `test "a volume without xattrs keeps records for the run and warns [host-metadata]"`

Hosts:

- [ ] The cases pass on Linux, macOS (HVF), and Windows (WHP), the name cases on macOS's default APFS volume and a default NTFS directory.
- [ ] WSL with `metadata` reads the owners of a file h9 recorded on Windows, and h9 reads WSL's.
- [ ] `ls -lR /usr` on an Alpine root on `#L` is timed with and without `meta` on each host, and the numbers are noted under Updates.

## Implementation

1. Records in `#U`: `user.h9.stat` on POSIX hosts and WSL's attributes on Windows, read in `getattr` and directory reads, written by `setattr` with `Auid`, `Agid`, or a mode the host won't hold, with the in-memory fallback, and `meta` on the attach (`#U!m`).
2. The Linux ABI: `chown` through `setattr`, `stat` from `Auid` and `Agid` where reported, owners on create, and `mknod` of devices and sockets with the new `Dir` type bits.
3. Copy up of records in `devoverlay.c`'s up members.
4. Names: the per-tree probes, escape and decode in `#U`'s walk, create, rename, and directory reads, with `fscheck.c` checking the host name.
5. Hidden names, and `rmdir` of a directory holding only them.
6. `meta` and `nometa` in `src/mount.zig`, the defaults and conflicts in `policy.zig`, `--print`, and `Mount.meta` in the library.
7. MANUAL.md, `docs/containers.md`, and the spec once built. h9x's packer reads records and decodes names, in h9x.

## Open issues

- **containers/storage's attribute.** Rootless Podman and fuse-overlayfs record overridden owners in `user.containers.override_stat`. If its value format can say everything a record says, using its name would let those tools read h9's layers on Linux with the right owners. It hasn't been checked.
- **The default owner.** 0:0 matches Linux roots, but a `--dir` of a user's home directory on `#L` would read as root's. An option for a tree's default owner may be wanted.
- **Guest extended attributes.** `security.capability` (for `ping` without setuid) and `user.*` attributes could be stored the same way, with a prefix the guest can't name. Nothing asks for them yet.
- **Volumes without attributes.** A sidecar journal would make records persist on FAT and exFAT. Layers on such volumes are rare enough to wait for a request.
- **Very long names.** A name whose escaped form is too long could get a hashed host name with the real name in its record, instead of `ENAMETOOLONG`.
- **Cost.** A `getxattr` per entry in a directory read may be noticeable on large trees, especially on macOS. A directory-level hint that no entry has a record could skip them.
