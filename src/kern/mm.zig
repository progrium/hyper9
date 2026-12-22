//! A process's address space, for both ABIs (design/memory-model.md): a
//! sorted list of VMAs over the engine's address space, with pages
//! allocated on first touch. It began as the Linux ABI's
//! (design/epoch-0/linux-personality.md, "Memory"); what's Linux's own,
//! the layout, brk, and mmap's flags, is in src/abi/linux/mm.zig, and a
//! 9front process's segments are named mappings here (src/segment.zig).
//!
//! Pages come from the engine in chunks of `chunk_size`, aligned to it.
//! A chunk is allocated the first time any page in it is touched, by the
//! guest (a fault) or by the host (a syscall's buffer, the ELF loader),
//! and from then on every page of it that lies inside a VMA is mapped with
//! that VMA's permissions, as runs of pages that share them. Pages of a
//! chunk outside every VMA are unmapped and kept zero, so a later mapping
//! there starts zeroed; a chunk with no page in a VMA is freed. So a
//! `PROT_NONE` reservation, however large, costs nothing until it's
//! touched, and a change of permissions or an unmap of part of a mapping
//! only remaps the chunks it covers.
//!
//! The engine interface maps and unmaps whole regions, so each run in a chunk
//! is its own region: a change to a chunk unmaps its runs and maps the new
//! ones. While threads share the Mm, only the runs whose pages change are
//! unmapped, and new pages get runs of their own, since a run unmapped and
//! mapped again is briefly missing for the other threads. design/0018 plans range `unmap` and `protect` in the engine and a
//! virtual-TLB emulator for allocation-heavy programs; this layer is
//! written so that only `remap` would change.
//!
//! An Mm is reference counted: a vfork child shares its parent's until it
//! execs or exits, and threads share it for good (design/0049-linux-
//! threads.md). `lock` guards the VMAs and chunks for each step; `op`
//! serializes the calls that change the layout (mmap, munmap, mprotect,
//! brk, mremap), which look before they change it. While other processes
//! share the Mm, a change that removes or narrows access is shot down on
//! their vCPUs, and only then are pages freed.
//!
//! `fork` shares the parent's private chunks with the child copy-on-write
//! (design/epoch-0/cow-fork.md): both Mms hold the chunk's `Pages`, mapped without
//! write, and the first write to it by either side, from the guest (a
//! fault) or from the host on its behalf (`own`), copies the pages, or
//! keeps them if the other side has dropped them already. A chunk is the
//! unit, as for allocation: a copy is up to `chunk_size`, less the zero
//! pages `copySparse` skips.

const std = @import("std");
const engine = @import("../engine.zig");
const gm = @import("../guestmem.zig");

const page = engine.page_size;
/// 64 KiB: a multiple of every host's page size (16K on Apple silicon),
/// and small enough that the pages a program unmaps don't stay allocated
/// beside the few it keeps in the same chunk. With 1 MiB chunks, Zig's
/// allocators, which map and unmap thousands of small regions across
/// threads, kept over half a cold `zig build-exe`'s memory in chunks that
/// held a page or two (design/epoch-0/cow-fork.md, Updates).
pub const chunk_size: u64 = 64 << 10;
pub const pages_per_chunk = chunk_size / page;

pub const Prot = packed struct(u3) {
    read: bool = false,
    write: bool = false,
    exec: bool = false,

    pub const none: Prot = .{};
    pub const rw: Prot = .{ .read = true, .write = true };

    fn perms(p: Prot) ?engine.Perms {
        if (!p.read and !p.write and !p.exec) return null;
        // A writable or executable page is readable on both architectures.
        return .{ .read = true, .write = p.write, .exec = p.exec };
    }

    fn eql(a: Prot, b: Prot) bool {
        return @as(u3, @bitCast(a)) == @as(u3, @bitCast(b));
    }
};

pub const Kind = enum { anon, file, heap, stack, vdso, shm };

pub const Vma = struct {
    start: u64,
    end: u64,
    prot: Prot,
    kind: Kind = .anon,
    /// MAP_SHARED: the same pages after fork.
    shared: bool = false,
    /// A MAP_PRIVATE file mapping over the file's shared pages (overlays),
    /// which sees later writes to the file until a page is written, when
    /// that page becomes a private copy, as on Linux.
    cow: bool = false,
    /// Fills the rest of a shared mapping's chunks (`insertShared`), so no
    /// other mapping lands in them. Not the guest's: unmapped with the
    /// mapping, and not in /proc/n/maps.
    pad: bool = false,
    /// For /proc/n/maps: the file's path, or empty.
    name: Name = .{},
    /// The ABI's name for the mapping, or 0: for a 9front process, the
    /// segment it's part of (src/segment.zig's `Label`). Mappings with
    /// different labels are never joined.
    label: u8 = 0,
    /// The file offset of `start`, for /proc/n/maps.
    offset: u64 = 0,
    /// A private file mapping filled on first touch: each chunk's pages in
    /// it are read from the file when the chunk is allocated (`populate`),
    /// rather than all of them at mmap, which for a shared library is
    /// mostly pages no one reads. Held by the Mm (`Mm.srcs`).
    src: ?*Src = null,
    /// For a lazy mapping: the file offset where a fill found the file's
    /// end (or a read failed). Its pages wholly past it aren't mapped
    /// (`liveEnd`), and a touch there is SIGBUS, as Linux's is for a
    /// mapping past the end of its file, rather than zeros the program
    /// would run as code or read as data. It only comes down: a file
    /// that grows again isn't read again for pages already found past it.
    eof: u64 = std.math.maxInt(u64),

    /// The end of the pages that can be mapped: `end`, or for a lazy
    /// mapping that found its file's end, the first page wholly past it.
    pub fn liveEnd(v: *const Vma) u64 {
        if (v.src == null or v.eof == std.math.maxInt(u64)) return v.end;
        const e = std.mem.alignForward(u64, v.eof, page);
        if (e <= v.offset) return v.start;
        return @min(v.end, v.start + (e - v.offset));
    }

    pub const Name = struct {
        buf: [96]u8 = undefined,
        len: u8 = 0,

        pub fn init(s: []const u8) Name {
            var n: Name = .{};
            const l = @min(s.len, n.buf.len);
            @memcpy(n.buf[0..l], s[s.len - l ..]);
            n.len = @intCast(l);
            return n;
        }
        pub fn slice(n: *const Name) []const u8 {
            return n.buf[0..n.len];
        }
    };
};

const Run = struct { va: u64, len: u64, perms: engine.Perms = .{} };

/// The file behind lazily filled private mappings (`Vma.src`), reference
/// counted: an Mm holds one for each Src its VMAs use, and drops it when
/// the last of them is unmapped.
pub const Src = struct {
    refs: std.atomic.Value(u32) = .init(1),
    /// Reads the file at `off` into `dst`, with zeros past its end or
    /// after a failed read: the bytes read before either. It may block
    /// (a 9P read), so `fault` calls it without the Mm's lock.
    fill: *const fn (s: *Src, dst: []u8, off: u64) usize,
    /// The file's shared pages for chunk `index` of it (pagecache.zig),
    /// with a reference for the caller, or null if they can't be had (no
    /// memory, or a file the cache can't tell apart from others). Null
    /// for a Src whose chunks are never shared. It may block, as `fill`.
    shared: ?*const fn (s: *Src, eng: engine.Engine, index: u64) ?Shared = null,
    /// Frees it, after its last reference.
    free: *const fn (s: *Src) void,

    pub fn get(s: *Src) *Src {
        _ = s.refs.fetchAdd(1, .acq_rel);
        return s;
    }

    /// Drops a reference, outside any Mm's lock: the last frees it, which
    /// may close a file.
    pub fn put(s: *Src) void {
        if (s.refs.fetchSub(1, .acq_rel) == 1) s.free(s);
    }
};

/// A file chunk's shared pages from a page cache (`Src.shared`), with a
/// reference for the caller, and how many of its bytes the file has.
pub const Shared = struct { pages: *Pages, n: u64 };

/// A chunk's pages. Shared by the Mms of a fork for MAP_SHARED mappings,
/// and freed by the last. A shared file mapping's (shmfile.zig) are held
/// by the file's table too, whose `release` it calls when no Mm maps them.
pub const Pages = struct {
    mem: []align(page) u8,
    refs: std.atomic.Value(u32) = .init(1),
    /// The table's entry, for a shared file mapping's or a System V
    /// segment's pages.
    file: ?*anyopaque = null,
    /// Called, outside any Mm's lock, when no Mm maps a table's pages any
    /// more (only the table's reference is left).
    release: ?*const fn (p: *Pages) void = null,
    /// Calls to `release` owed by Mms that dropped a reference but haven't
    /// settled yet. Several can be owed at once (one Mm unmaps, another
    /// maps and unmaps before the first settles), so `release` frees the
    /// pages only with the last, under the table's lock.
    pending: std.atomic.Value(u32) = .init(0),
};

/// For a table's `release`, under the table's lock, after it took its
/// own call off `pending` and found no other owed: whether only the
/// table holds `p` now, so the call may free it. Each Mm owes its call
/// (`pending`) before it drops its reference, but it doesn't take the
/// table's lock to do either, so one can drop its reference between the
/// caller's check of `pending` and its read of `refs`: then `refs` reads
/// 1, and both calls would free the pages. `pending` is read again after
/// `refs` to see it: that Mm's own call frees them.
pub fn lastRelease(p: *Pages) bool {
    if (p.refs.load(.acquire) != 1) return false;
    return p.pending.load(.acquire) == 0;
}

/// Shared file pages standing in for part of a chunk's own (`insertFile`):
/// a shared file mapping at any page, or a copy-on-write private one,
/// beside private pages in the same chunk. A chunk with overlays is
/// copied by fork, its overlays with it, rather than shared whole.
const Overlay = struct {
    /// The part of the chunk it covers, as offsets in it, page aligned.
    lo: u64,
    hi: u64,
    /// A file chunk's pages (shmfile.zig), with a reference held.
    pages: *Pages,
    /// Where `lo` is in `pages.mem`.
    poff: u64,
};

/// A chunk in one Mm.
const Chunk = struct {
    pages: *Pages,
    mem: []align(page) u8,
    /// The regions of it mapped in the address space now.
    runs: [pages_per_chunk]Run = undefined,
    nruns: u16 = 0,
    /// The pages may be shared with another Mm, copy-on-write, since a
    /// fork: they're mapped without write, and are copied (or kept, if
    /// no other Mm holds them) before anything writes them (`own`). Such
    /// a chunk has no overlays: fork copies a chunk that has them, and
    /// `insertFile` owns a chunk before it adds one.
    cow: bool = false,
    /// Shared file mappings that don't sit at their offset's place in a
    /// chunk of their own, such as Wine's at 0x7ffe0000 beside private
    /// pages: their pages replace `mem`'s there. Sorted, not overlapping.
    overlays: std.ArrayList(Overlay) = .empty,

    const Backing = struct { mem: []u8, end: u64, overlay: bool };

    /// The memory behind chunk offset `off`, up to where that memory
    /// ends (an overlay's edge or the chunk's end), as `end`.
    fn backing(c: *const Chunk, off: u64) Backing {
        for (c.overlays.items) |o| {
            if (off < o.lo) return .{ .mem = c.mem[@intCast(off)..@intCast(o.lo)], .end = o.lo, .overlay = false };
            if (off < o.hi) return .{ .mem = o.pages.mem[@intCast(o.poff + (off - o.lo))..][0..@intCast(o.hi - off)], .end = o.hi, .overlay = true };
        }
        return .{ .mem = c.mem[@intCast(off)..], .end = chunk_size, .overlay = false };
    }
};

pub const Error = error{ OutOfMemory, BadAddress, NoSpace };

pub const Mm = struct {
    gpa: std.mem.Allocator,
    engine: engine.Engine,
    /// The process's architecture, for an ABI's layout (the Linux ABI's
    /// `Layout.of`).
    arch: engine.Arch,
    /// The address space its pages are mapped into: the one it made
    /// (`create`), or for a 9front process the first of `spaces`.
    as: engine.AddressSpace,
    /// Every address space the Mm's pages are mapped into, `as` first.
    /// A Linux process's Mm has one, its own, which threads and a vfork
    /// child share. A 9front process's has its own and those of the RFMEM
    /// siblings it shares text, data, bss, and segattach's segments with,
    /// each of which has its own stack at the same address, in an Mm of
    /// its own (src/segment.zig). Guarded by `lock`.
    spaces: std.ArrayList(engine.AddressSpace) = .empty,
    /// Whether `as` is the Mm's to destroy, made by `create`.
    owns_as: bool = true,
    refs: std.atomic.Value(u32) = .init(1),
    /// Sorted by start, not overlapping.
    vmas: std.ArrayList(Vma) = .empty,
    /// Allocated chunks, by `va / chunk_size`.
    chunks: std.AutoHashMapUnmanaged(u64, *Chunk) = .empty,
    /// The break, which the ABI's brk moves: [brk_start, brk) is the
    /// heap once it's grown.
    brk_start: u64 = 0,
    brk: u64 = 0,
    /// Bytes of chunks allocated, for /proc/n/status.
    allocated: @import("../web.zig").Atomic(u64) = .init(0),
    lock: std.atomic.Mutex = .unlocked,
    op: std.Io.Mutex = .init,
    /// Pages no chunk holds any more, freed by `settle` once no vCPU can
    /// reach them. Guarded by `lock`.
    doomed: std.ArrayList(*Pages) = .empty,
    /// File table pages this Mm stopped mapping, for their `release` once
    /// `settle` has shot them down. Guarded by `lock`.
    unmapped_files: std.ArrayList(*Pages) = .empty,
    /// Bumped by every `remap`, which unmaps a chunk's runs before mapping
    /// them again: a vCPU touching the chunk meanwhile faults on a page
    /// that's allowed. `fault` returns it, so a repeated fault counts as
    /// real only if no remap came between. Guarded by `lock`.
    remaps: u64 = 0,
    /// The Srcs of lazily filled mappings (`Vma.src`), with a reference
    /// each. Guarded by `lock`.
    srcs: std.ArrayList(*Src) = .empty,
    /// Srcs no VMA uses any more, put by `settle`. Guarded by `lock`.
    dead_srcs: std.ArrayList(*Src) = .empty,
    /// The Linux ABI's membarrier registrations, its MEMBARRIER_CMD_
    /// REGISTER_ bits: an exec's new Mm has none, as on Linux.
    membarrier: std.atomic.Value(u32) = .init(0),
    /// The pages of copy-on-write chunks that `own` copied or that went,
    /// whose references `settle` drops once no vCPU of this Mm can read
    /// them any more: until then, the other Mm mustn't reuse them as its
    /// own and write them. Guarded by `lock`.
    cow_old: std.ArrayList(*Pages) = .empty,
    /// The old pages of chunks `own` copied, already shot down, whose
    /// references `settle` drops with no shootdown of its own. Guarded
    /// by `lock`.
    cow_done: std.ArrayList(*Pages) = .empty,

    /// Holds off other threads' layout changes (`op`).
    pub fn opLock(m: *Mm, io: std.Io) void {
        m.op.lockUncancelable(io);
    }

    pub fn opUnlock(m: *Mm, io: std.Io) void {
        m.op.unlock(io);
    }

    pub fn create(gpa: std.mem.Allocator, eng: engine.Engine, arch: engine.Arch) (Error || engine.CreateError)!*Mm {
        const m = try gpa.create(Mm);
        errdefer gpa.destroy(m);
        const as = try eng.newAddressSpace();
        errdefer as.destroy();
        m.* = .{ .gpa = gpa, .engine = eng, .arch = arch, .as = as };
        try m.spaces.append(gpa, as);
        return m;
    }

    /// An Mm mapped into `as`, which stays the caller's: a 9front
    /// process's, whose stack is in an Mm of its own in the same space.
    pub fn createIn(gpa: std.mem.Allocator, eng: engine.Engine, arch: engine.Arch, as: engine.AddressSpace) Error!*Mm {
        const m = try gpa.create(Mm);
        errdefer gpa.destroy(m);
        m.* = .{ .gpa = gpa, .engine = eng, .arch = arch, .as = as, .owns_as = false };
        try m.spaces.append(gpa, as);
        return m;
    }

    /// Maps the Mm's pages into `as` too, for an RFMEM child, which runs
    /// in a space of its own (`spaces`). The caller holds a reference for
    /// it, and gives it up with `detach` and `put`.
    pub fn attach(m: *Mm, as: engine.AddressSpace) Error!void {
        m.lockSpin();
        defer m.lock.unlock();
        try m.spaces.ensureUnusedCapacity(m.gpa, 1);
        var it = m.chunks.iterator();
        while (it.next()) |e| {
            const c = e.value_ptr.*;
            for (c.runs[0..c.nruns], 0..) |r, i| {
                const b = c.backing(r.va % chunk_size);
                as.map(r.va, @alignCast(b.mem[0..@intCast(r.len)]), r.perms) catch {
                    for (c.runs[0..i]) |q| as.unmap(q.va);
                    var undo = m.chunks.iterator();
                    while (undo.next()) |u| {
                        if (u.value_ptr.* == c) break;
                        for (u.value_ptr.*.runs[0..u.value_ptr.*.nruns]) |q| as.unmap(q.va);
                    }
                    return error.OutOfMemory;
                };
            }
        }
        m.spaces.appendAssumeCapacity(as);
    }

    /// Unmaps the Mm's pages from `as`, which `attach` or `createIn` put
    /// it in, before the space is destroyed or given another Mm (exit or
    /// exec). The caller then drops its reference.
    pub fn detach(m: *Mm, as: engine.AddressSpace) void {
        m.lockSpin();
        defer m.lock.unlock();
        const i = for (m.spaces.items, 0..) |a, k| {
            if (std.meta.eql(a, as)) break k;
        } else return;
        var it = m.chunks.iterator();
        while (it.next()) |e| for (e.value_ptr.*.runs[0..e.value_ptr.*.nruns]) |r| as.unmap(r.va);
        _ = m.spaces.orderedRemove(i);
        if (i == 0 and m.spaces.items.len > 0) m.as = m.spaces.items[0];
    }

    fn mapAll(m: *Mm, va: u64, mem: []align(page) u8, perms: engine.Perms) engine.CreateError!void {
        for (m.spaces.items, 0..) |as, i| as.map(va, mem, perms) catch |e| {
            for (m.spaces.items[0..i]) |a| a.unmap(va);
            return e;
        };
    }

    fn unmapAll(m: *Mm, va: u64) void {
        for (m.spaces.items) |as| as.unmap(va);
    }

    fn shootdownAll(m: *Mm) void {
        for (m.spaces.items) |as| as.shootdown();
    }

    fn hostWroteAll(m: *Mm, mem: []const u8) void {
        for (m.spaces.items) |as| as.hostWrote(mem);
    }

    /// Returns once every vCPU running the Mm's pages, but the caller's,
    /// has left its run and so passed a full barrier, and a context
    /// synchronization, before its next guest instruction: the Linux
    /// ABI's membarrier, which kicks them as a shootdown does.
    pub fn barrier(m: *Mm) void {
        m.shootdownAll();
    }

    pub fn get(m: *Mm) *Mm {
        _ = m.refs.fetchAdd(1, .acq_rel);
        return m;
    }

    /// Drops a reference; the last frees the pages and the address space.
    pub fn put(m: *Mm) void {
        if (m.refs.fetchSub(1, .acq_rel) != 1) return;
        var it = m.chunks.iterator();
        while (it.next()) |e| {
            const c = e.value_ptr.*;
            for (c.runs[0..c.nruns]) |r| m.unmapAll(r.va);
            m.dropChunk(c);
        }
        m.chunks.deinit(m.gpa);
        m.vmas.deinit(m.gpa);
        for (m.doomed.items) |p| m.freeP(p);
        m.doomed.deinit(m.gpa);
        for (m.unmapped_files.items) |p| p.release.?(p);
        m.unmapped_files.deinit(m.gpa);
        for (m.srcs.items) |s| s.put();
        m.srcs.deinit(m.gpa);
        for (m.dead_srcs.items) |s| s.put();
        m.dead_srcs.deinit(m.gpa);
        for (m.cow_old.items) |p| m.dropCowOld(p);
        m.cow_old.deinit(m.gpa);
        for (m.cow_done.items) |p| m.dropCowOld(p);
        m.cow_done.deinit(m.gpa);
        if (m.owns_as) m.as.destroy();
        m.spaces.deinit(m.gpa);
        m.gpa.destroy(m);
    }

    fn dropChunk(m: *Mm, c: *Chunk) void {
        _ = m.allocated.fetchSub(c.mem.len, .acq_rel);
        const p = c.pages;
        const cow = c.cow;
        for (c.overlays.items) |o| m.dropRef(o.pages);
        c.overlays.deinit(m.gpa);
        m.gpa.destroy(c);
        if (!cow) return m.dropRef(p);
        // Another Mm may hold them, and take them for its own once this
        // reference goes: not before this Mm's vCPUs can't read them.
        m.cow_old.append(m.gpa, p) catch {
            m.shootdownAll();
            m.dropCowOld(p);
        };
    }

    /// Drops this Mm's reference to `p`, freeing the pages once no vCPU
    /// can reach them, or handing a file table's back to it.
    fn dropRef(m: *Mm, p: *Pages) void {
        if (p.release) |f| {
            // The table's `release` decides whether its reference is the
            // last, so it may drop the pages. The call is owed before the
            // reference goes, so no other Mm's call can free them first.
            _ = p.pending.fetchAdd(1, .acq_rel);
            _ = p.refs.fetchSub(1, .acq_rel);
            m.unmapped_files.append(m.gpa, p) catch {
                m.shootdownAll();
                f(p);
            };
            return;
        }
        if (p.refs.fetchSub(1, .acq_rel) != 1) return;
        m.doom(p);
    }

    /// Frees pages no one holds once `settle` has made sure no vCPU
    /// reaches them: another thread's may until then.
    fn doom(m: *Mm, p: *Pages) void {
        m.doomed.append(m.gpa, p) catch {
            m.shootdownAll();
            m.freeP(p);
        };
    }

    /// Drops the reference of a chunk's pages that `own` replaced, which
    /// the other Mm still holds or, if it let go meanwhile, no one does.
    fn dropCowOld(m: *Mm, p: *Pages) void {
        // A page cache chunk's (`shareFile`): its table decides.
        if (p.release) |f| return dropShared(p, f);
        if (p.refs.fetchSub(1, .acq_rel) == 1) m.freeP(p);
    }

    /// Drops a reference to a file table's pages that no vCPU of this Mm
    /// can reach, calling the table's `release`, which frees them if
    /// only its own reference is left.
    fn dropShared(p: *Pages, f: *const fn (p: *Pages) void) void {
        _ = p.pending.fetchAdd(1, .acq_rel);
        _ = p.refs.fetchSub(1, .acq_rel);
        f(p);
    }

    fn freeP(m: *Mm, p: *Pages) void {
        m.engine.freePages(p.mem);
        m.gpa.destroy(p);
    }

    /// After a change, with `lock` released: if other processes share the
    /// Mm and the change narrowed access or freed pages, shoots it down on
    /// their vCPUs; then frees the pages.
    fn settle(m: *Mm, narrowed: bool) void {
        m.lockSpin();
        var list = m.doomed;
        m.doomed = .empty;
        var files = m.unmapped_files;
        m.unmapped_files = .empty;
        var srcs = m.dead_srcs;
        m.dead_srcs = .empty;
        var old = m.cow_old;
        m.cow_old = .empty;
        var done = m.cow_done;
        m.cow_done = .empty;
        m.lock.unlock();
        if ((narrowed or list.items.len > 0 or files.items.len > 0 or old.items.len > 0) and m.refs.load(.acquire) > 1) m.shootdownAll();
        for (old.items) |p| m.dropCowOld(p);
        old.deinit(m.gpa);
        for (done.items) |p| m.dropCowOld(p);
        done.deinit(m.gpa);
        for (list.items) |p| m.freeP(p);
        list.deinit(m.gpa);
        for (files.items) |p| p.release.?(p);
        files.deinit(m.gpa);
        for (srcs.items) |s| s.put();
        srcs.deinit(m.gpa);
    }

    /// A hold on the pages behind a guest buffer, taken by `pin` and
    /// released by `unpin`. While it's held, a munmap, mremap, or exit on
    /// another thread sharing the Mm can unmap the range but can't free its
    /// host memory, so a blocking kernel read or write into the slice can't
    /// land in freed memory (the cross-thread use-after-free a backing
    /// syscall buffer would otherwise allow).
    pub const Pinned = struct {
        /// The contiguous host slice backing the range, as
        /// `guestmem.contiguous` returns it.
        s: []u8,
        /// The pages held: the first few in place, since a system call's
        /// buffer is nearly always in one or two chunks and a pin is taken
        /// on every read and write, and any past them in `more`.
        few: [few_held]*Pages = undefined,
        n: u8 = 0,
        more: std.ArrayList(*Pages) = .empty,

        const few_held = 4;

        fn add(pn: *Pinned, gpa: std.mem.Allocator, p: *Pages) Error!void {
            if (pn.n < few_held) {
                pn.few[pn.n] = p;
                pn.n += 1;
            } else try pn.more.append(gpa, p);
        }

        /// How many references the pin holds.
        pub fn count(pn: *const Pinned) usize {
            return pn.n + pn.more.items.len;
        }
    };

    /// Resolves guest [va, va+len) to one contiguous host slice and holds a
    /// reference to the pages of every chunk behind it, so the memory stays
    /// valid until `unpin` even if the range is unmapped meanwhile. Returns
    /// null when the range isn't one contiguous mapped run (as
    /// `guestmem.contiguous` does), so the caller falls back to a bounce
    /// buffer. The slice and the references are taken under one lock, so a
    /// concurrent unmap either loses the race (and the pin keeps the pages)
    /// or wins it (and this returns null), with no window in between.
    ///
    /// With `write` (a read into the buffer), the chunks' pages are made
    /// the Mm's own first, so the I/O can't land in pages a fork shares
    /// copy-on-write; a fork while the pin is held copies them rather than
    /// sharing them, as Linux copies pinned pages.
    pub fn pin(m: *Mm, va: u64, len: u64, write: bool) ?Pinned {
        return m.pinWith(va, len, write, false);
    }

    /// `touch`, then `pin`, under one hold of the lock: for a 9front
    /// process, whose pages are filled on demand, so a buffer's pages
    /// are there to pin. A bad address is null, as for `pin`.
    pub fn touchPin(m: *Mm, va: u64, len: u64, write: bool) ?Pinned {
        return m.pinWith(va, len, write, true);
    }

    fn pinWith(m: *Mm, va: u64, len: u64, write: bool, comptime fill: bool) ?Pinned {
        if (len == 0) return null;
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        if (m.pinOneChunk(va, len, write)) |pn| return pn;
        if (fill) m.touchLocked(va, len, write) catch return null;
        return m.pinLocked(va, len, write) catch null;
    }

    /// The pin of a system call's usual buffer, with nothing to fill,
    /// copy, or translate: [va, va+len) in one VMA that allows the access
    /// and isn't past a lazy mapping's file end, in one chunk that's
    /// present, has no overlays, and for `write` isn't copy-on-write. Its
    /// host slice is then the chunk's own memory, as the address space maps
    /// it. Null for anything else, which `touchLocked` and `pinLocked` take
    /// the long way, to the same end.
    fn pinOneChunk(m: *Mm, va: u64, len: u64, write: bool) ?Pinned {
        const end = std.math.add(u64, va, len) catch return null;
        const ci = va / chunk_size;
        if ((end - 1) / chunk_size != ci) return null;
        const v = m.find(va) orelse return null;
        if (end > v.liveEnd()) return null;
        if (if (write) !v.prot.write else v.prot.perms() == null) return null;
        const c = m.chunks.get(ci) orelse return null;
        if (c.overlays.items.len != 0 or (write and c.cow)) return null;
        _ = c.pages.refs.fetchAdd(1, .acq_rel);
        const off: usize = @intCast(va - ci * chunk_size);
        var pn: Pinned = .{ .s = c.mem[off..][0..@intCast(len)] };
        pn.few[0] = c.pages;
        pn.n = 1;
        return pn;
    }

    fn pinLocked(m: *Mm, va: u64, len: u64, write: bool) Error!Pinned {
        if (write) {
            var ci = va / chunk_size;
            while (ci * chunk_size < va + len) : (ci += 1) if (m.chunks.get(ci)) |c| try m.own(ci, c);
        }
        const s = gm.contiguous(m.as, va, len) orelse return error.BadAddress;
        var pn: Pinned = .{ .s = s };
        // On failure, give back the references already taken; each page
        // still has its chunk's reference, so a plain drop can't free it.
        errdefer {
            for (pn.few[0..pn.n]) |p| _ = p.refs.fetchSub(1, .acq_rel);
            for (pn.more.items) |p| _ = p.refs.fetchSub(1, .acq_rel);
            pn.more.deinit(m.gpa);
        }
        const end = va + len;
        var ci = va / chunk_size;
        while (ci * chunk_size < end) : (ci += 1) {
            const c = m.chunks.get(ci) orelse continue;
            const cs = ci * chunk_size;
            const lo = @max(va, cs) - cs;
            const hi = @min(end, cs + chunk_size) - cs;
            try pn.add(m.gpa, c.pages);
            _ = c.pages.refs.fetchAdd(1, .acq_rel);
            for (c.overlays.items) |o| {
                if (o.hi <= lo or o.lo >= hi) continue;
                try pn.add(m.gpa, o.pages);
                _ = o.pages.refs.fetchAdd(1, .acq_rel);
            }
        }
        return pn;
    }

    /// Releases a pin from `pin`, freeing any pages whose last reference it
    /// held (the range was unmapped while it was pinned). Only then is
    /// there anything to settle: with the mapping still there, dropping
    /// the pin's references frees nothing and narrows nothing.
    pub fn unpin(m: *Mm, pn: *Pinned) void {
        if (pn.count() == 0) return;
        // The usual pin, of one chunk's anonymous pages that a chunk still
        // holds: dropping a reference that isn't the last needs no lock,
        // since only adding one must be ordered with `own` and fork, which
        // count references under it. The last one is doomed under the lock.
        if (pn.n == 1 and pn.more.items.len == 0 and pn.few[0].release == null) {
            const p = pn.few[0];
            pn.n = 0;
            if (p.refs.fetchSub(1, .acq_rel) != 1) return;
            m.lockSpin();
            m.doom(p);
            m.lock.unlock();
            return m.settle(false);
        }
        m.lockSpin();
        for (pn.few[0..pn.n]) |p| m.dropRef(p);
        for (pn.more.items) |p| m.dropRef(p);
        pn.more.deinit(m.gpa);
        pn.n = 0;
        pn.more = .empty;
        const owed = m.doomed.items.len > 0 or m.unmapped_files.items.len > 0;
        m.lock.unlock();
        if (owed) m.settle(false);
    }

    /// Adds a chunk over `p` (taking a reference) at index `ci`, mapped,
    /// copy-on-write (`Chunk.cow`) if `cow`.
    fn addChunk(m: *Mm, ci: u64, p: *Pages, cow: bool) Error!*Chunk {
        const c = try m.gpa.create(Chunk);
        c.* = .{ .pages = p, .mem = p.mem, .cow = cow };
        _ = p.refs.fetchAdd(1, .acq_rel);
        m.chunks.put(m.gpa, ci, c) catch {
            _ = p.refs.fetchSub(1, .acq_rel);
            m.gpa.destroy(c);
            return error.OutOfMemory;
        };
        _ = m.allocated.fetchAdd(c.mem.len, .acq_rel);
        m.remap(ci, c) catch |e| {
            for (c.runs[0..c.nruns]) |r| m.unmapAll(r.va);
            _ = m.chunks.remove(ci);
            _ = m.allocated.fetchSub(c.mem.len, .acq_rel);
            _ = p.refs.fetchSub(1, .acq_rel);
            m.gpa.destroy(c);
            return e;
        };
        return c;
    }

    fn newPages(m: *Mm) Error!*Pages {
        const mem = m.engine.allocPages(pages_per_chunk) catch return error.NoSpace;
        const p = m.gpa.create(Pages) catch {
            m.engine.freePages(mem);
            return error.OutOfMemory;
        };
        // The creator's reference is dropped by addChunk's caller.
        p.* = .{ .mem = mem, .refs = .init(0) };
        return p;
    }

    fn lockSpin(m: *Mm) void {
        while (!m.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// The VMA holding `va`, if any.
    pub fn find(m: *Mm, va: u64) ?*Vma {
        const i = m.indexAfter(va);
        if (i == 0) return null;
        const v = &m.vmas.items[i - 1];
        return if (va < v.end) v else null;
    }

    /// The index of the first VMA starting after `va`.
    fn indexAfter(m: *const Mm, va: u64) usize {
        var lo: usize = 0;
        var hi: usize = m.vmas.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (m.vmas.items[mid].start <= va) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Whether [start, end) is free of VMAs.
    /// The pages of the chunk holding `va`, if one is allocated.
    pub fn chunkPages(m: *Mm, va: u64) ?*Pages {
        m.lockSpin();
        defer m.lock.unlock();
        const ch = m.chunks.get(va / chunk_size) orelse return null;
        return ch.pages;
    }

    pub fn isFree(m: *const Mm, start: u64, end: u64) bool {
        const i = m.indexAfter(start);
        if (i > 0 and m.vmas.items[i - 1].end > start) return false;
        if (i < m.vmas.items.len and m.vmas.items[i].start < end) return false;
        return true;
    }

    /// A free range of `len` bytes in [lo, hi), as high as possible.
    pub fn findFree(m: *const Mm, len: u64, lo: u64, hi: u64) ?u64 {
        var top: u64 = hi;
        var i = m.indexAfter(top);
        // A VMA straddling the top (a stack that grew) lowers it.
        if (i > 0 and m.vmas.items[i - 1].end > top) top = m.vmas.items[i - 1].start;
        while (true) {
            const below: u64 = if (i > 0) m.vmas.items[i - 1].end else lo;
            // Not below + len, which a guest's len could wrap.
            if (top >= below and top - below >= len and top - len >= lo) return top - len;
            if (i == 0) return null;
            i -= 1;
            top = @min(top, m.vmas.items[i].start);
        }
    }

    /// Splits the VMA containing `va` at `va`, if one straddles it.
    fn splitAt(m: *Mm, va: u64) Error!void {
        const i = m.indexAfter(va);
        if (i == 0) return;
        const v = m.vmas.items[i - 1];
        if (va <= v.start or va >= v.end) return;
        var hi = v;
        hi.start = va;
        if (v.kind == .file) hi.offset = v.offset + (va - v.start);
        m.vmas.items[i - 1].end = va;
        try m.vmas.insert(m.gpa, i, hi);
    }

    /// Adds a VMA over [v.start, v.end), which must be free.
    pub fn insert(m: *Mm, v: Vma) Error!void {
        std.debug.assert(v.start % page == 0 and v.end % page == 0 and v.start < v.end);
        defer m.settle(false);
        m.lockSpin();
        defer m.lock.unlock();
        if (!m.isFree(v.start, v.end)) return error.BadAddress;
        if (v.src) |s| {
            try m.ownRange(v.start, v.end, false);
            try m.srcs.ensureUnusedCapacity(m.gpa, 1);
            const at = m.indexAfter(v.start);
            try m.vmas.insert(m.gpa, at, v);
            if (std.mem.indexOfScalar(*Src, m.srcs.items, s) == null) m.srcs.appendAssumeCapacity(s.get());
            // Chunks allocated already won't be filled by `populate`.
            m.fillAllocated(&m.vmas.items[at], v.start, v.end);
        } else {
            const at = m.indexAfter(v.start);
            try m.vmas.insert(m.gpa, at, v);
            // Linux joins a new anonymous mapping to a compatible neighbour,
            // so a later mremap over both, or over a range grown in place
            // (whose new part comes here), sees one mapping. A program
            // relies on that: zig's page allocator takes mremap's EFAULT
            // for a range spanning two mappings as impossible.
            m.mergeAt(at);
        }
        try m.refreshRange(v.start, v.end);
    }

    /// Reads the file pages of lazy VMA `v` over [start, end) into the
    /// chunks there that are allocated, past any overlays. The caller
    /// owns them first (`ownRange`).
    fn fillAllocated(m: *Mm, v: *Vma, start: u64, end: u64) void {
        const s = v.src.?;
        var w = m.walk(start, end);
        defer w.deinit();
        while (w.next()) |ci| {
            const c = m.chunks.get(ci) orelse continue;
            std.debug.assert(!c.cow);
            const cs = ci * chunk_size;
            var lo = @max(start, cs) - cs;
            const hi = @min(end, cs + chunk_size) - cs;
            const live = v.liveEnd();
            while (lo < hi) {
                const b = c.backing(lo);
                const e = @min(hi, b.end);
                if (!b.overlay) {
                    const off = v.offset + (cs + lo - v.start);
                    const n = s.fill(s, b.mem[0..@intCast(e - lo)], off);
                    if (n < e - lo) v.eof = @min(v.eof, off + n);
                    m.hostWroteAll(b.mem[0..@intCast(e - lo)]);
                }
                lo = e;
            }
            // Pages found past the file's end are unmapped (`liveEnd`).
            if (v.liveEnd() != live) m.remap(ci, c) catch {};
        }
    }

    /// Reads the file pages of the lazy VMAs over chunk `ci` into `mem`,
    /// its new pages.
    fn fillNew(m: *Mm, ci: u64, mem: []u8) void {
        if (m.srcs.items.len == 0) return;
        const cs = ci * chunk_size;
        const ce = cs + chunk_size;
        var i = m.indexAfter(cs);
        if (i > 0 and m.vmas.items[i - 1].end > cs) i -= 1;
        while (i < m.vmas.items.len and m.vmas.items[i].start < ce) : (i += 1) {
            const v = &m.vmas.items[i];
            const s = v.src orelse continue;
            const lo = @max(v.start, cs);
            const hi = @min(v.end, ce);
            if (lo >= hi) continue;
            const off = v.offset + (lo - v.start);
            const n = s.fill(s, mem[@intCast(lo - cs)..@intCast(hi - cs)], off);
            if (n < hi - lo) v.eof = @min(v.eof, off + n);
        }
    }

    /// A chunk a page cache can give a lazy mapping's pages for whole
    /// (`Src.shared`): one private file VMA covers it, and its offset in
    /// the file is a whole number of chunks.
    const Shareable = struct { src: *Src, index: u64, off: u64 };

    fn shareable(m: *Mm, ci: u64) ?Shareable {
        const cs = ci * chunk_size;
        const v = m.find(cs) orelse return null;
        const s = v.src orelse return null;
        if (s.shared == null or v.shared or v.cow or v.pad or v.end < cs + chunk_size) return null;
        if (cs >= v.liveEnd()) return null;
        const off = v.offset + (cs - v.start);
        if (off % chunk_size != 0) return null;
        return .{ .src = s, .index = off / chunk_size, .off = off };
    }

    /// For `fillUnlocked`, with the lock held, which it drops: maps chunk
    /// `ci` over the file's shared pages (pagecache.zig), copy-on-write,
    /// as a fork's child maps its parent's, so a write copies them first;
    /// they count once against --memory however many processes map
    /// them. Got with the lock dropped, as a read may block. If they
    /// can't be had, or the chunk changed meanwhile, `fault` reads the
    /// chunk's pages as usual.
    fn shareFile(m: *Mm, ci: u64, sh: Shareable) void {
        _ = sh.src.get();
        m.lock.unlock();
        defer sh.src.put();
        const got = sh.src.shared.?(sh.src, m.engine, sh.index) orelse return;
        const p = got.pages;
        m.lockSpin();
        const same = m.chunks.get(ci) == null and if (m.shareable(ci)) |now| now.src == sh.src and now.index == sh.index else false;
        if (same) {
            if (got.n < chunk_size) {
                const v = m.find(ci * chunk_size).?;
                v.eof = @min(v.eof, sh.off + got.n);
            }
            if (m.addChunk(ci, p, true)) |_| {
                // The chunk's reference stands for the caller's.
                _ = p.refs.fetchSub(1, .acq_rel);
                m.lock.unlock();
                return;
            } else |_| {}
        }
        m.lock.unlock();
        dropShared(p, p.release.?);
    }

    /// `shareFile` with the lock held throughout, for the host's reads of
    /// guest memory (`touch` for a read), which read the file under the
    /// lock as `populate` does.
    fn shareLocked(m: *Mm, ci: u64) void {
        const sh = m.shareable(ci) orelse return;
        const got = sh.src.shared.?(sh.src, m.engine, sh.index) orelse return;
        const p = got.pages;
        if (got.n < chunk_size) {
            const v = m.find(ci * chunk_size).?;
            v.eof = @min(v.eof, sh.off + got.n);
        }
        if (m.addChunk(ci, p, true)) |_| {
            _ = p.refs.fetchSub(1, .acq_rel);
        } else |_| dropShared(p, p.release.?);
    }

    /// A read `fault` makes for a new chunk with the lock dropped: lazy
    /// VMA [lo, hi) of the chunk from `src` at `off`, and what it read.
    const Fill = struct { src: *Src, lo: u64, hi: u64, off: u64, n: u64 = 0 };
    const max_fills = 8;

    /// The reads that fill chunk `ci`'s lazy VMAs, into `out`: null if
    /// there are more than it holds.
    fn fillsOf(m: *Mm, ci: u64, out: *[max_fills]Fill) ?[]Fill {
        const cs = ci * chunk_size;
        const ce = cs + chunk_size;
        var k: usize = 0;
        var i = m.indexAfter(cs);
        if (i > 0 and m.vmas.items[i - 1].end > cs) i -= 1;
        while (i < m.vmas.items.len and m.vmas.items[i].start < ce) : (i += 1) {
            const v = &m.vmas.items[i];
            const s = v.src orelse continue;
            const lo = @max(v.start, cs);
            const hi = @min(v.end, ce);
            if (lo >= hi) continue;
            if (k == max_fills) return null;
            out[k] = .{ .src = s, .lo = lo, .hi = hi, .off = v.offset + (lo - v.start) };
            k += 1;
        }
        return out[0..k];
    }

    /// For `fault`, before it takes the lock: allocates the chunk holding
    /// `va` if it's missing and has lazy VMAs, reading their file pages
    /// with the lock dropped, so a slow read (a 9P server, a remote root)
    /// doesn't hold off the Mm's other threads, spinning on the lock in
    /// their own faults and syscalls. The chunk goes in only if nothing
    /// got there first and its lazy VMAs are as they were; otherwise the
    /// pages are freed, and `fault` populates it under the lock as usual.
    fn fillUnlocked(m: *Mm, va: u64, access: Access) void {
        const ci = va / chunk_size;
        var buf: [max_fills]Fill = undefined;
        m.lockSpin();
        if (m.srcs.items.len == 0 or m.chunks.get(ci) != null or m.find(va) == null) {
            m.lock.unlock();
            return;
        }
        // A write would copy a shared chunk at once.
        if (access != .write) if (m.shareable(ci)) |sh| return m.shareFile(ci, sh);
        const fills: []Fill = m.fillsOf(ci, &buf) orelse &.{};
        if (fills.len == 0) {
            m.lock.unlock();
            return;
        }
        const p = m.newPages() catch {
            m.lock.unlock();
            return;
        };
        for (fills) |f| _ = f.src.get();
        m.lock.unlock();
        defer for (fills) |f| f.src.put();
        const cs = ci * chunk_size;
        for (fills) |*f| f.n = f.src.fill(f.src, p.mem[@intCast(f.lo - cs)..@intCast(f.hi - cs)], f.off);
        m.lockSpin();
        defer m.lock.unlock();
        var now_buf: [max_fills]Fill = undefined;
        const same = m.chunks.get(ci) == null and if (m.fillsOf(ci, &now_buf)) |now| now.len == fills.len and for (now, fills) |a, b| {
            if (a.src != b.src or a.lo != b.lo or a.hi != b.hi or a.off != b.off) break false;
        } else true else false;
        if (same) {
            for (fills) |f| if (f.n < f.hi - f.lo) {
                const v = m.find(f.lo).?;
                v.eof = @min(v.eof, f.off + f.n);
            };
            if (m.addChunk(ci, p, false)) |_| return else |_| {}
        }
        // A failed addChunk leaves the pages unreferenced, as in populate.
        if (p.refs.load(.acquire) == 0) {
            m.engine.freePages(p.mem);
            m.gpa.destroy(p);
        }
    }

    /// Moves the Srcs no VMA uses any more to `dead_srcs`, for `settle`:
    /// of `which`, or of all if it's null.
    fn dropSrcs(m: *Mm, which: ?[]const *Src) void {
        var i: usize = 0;
        while (i < m.srcs.items.len) {
            const s = m.srcs.items[i];
            const check = if (which) |w| std.mem.indexOfScalar(*Src, w, s) != null else true;
            const used = !check or for (m.vmas.items) |v| {
                if (v.src == s) break true;
            } else false;
            if (used) {
                i += 1;
                continue;
            }
            if (m.dead_srcs.append(m.gpa, s)) |_| {
                _ = m.srcs.swapRemove(i);
            } else |_| i += 1;
        }
    }

    /// Removes every VMA in [start, end), splitting at the ends, and
    /// zeroes the pages that were there.
    pub fn unmap(m: *Mm, start: u64, end: u64) Error!void {
        if (start >= end) return;
        defer m.settle(true);
        m.lockSpin();
        defer m.lock.unlock();
        // The pages zeroed below must be this Mm's alone.
        try m.ownRange(start, end, true);
        try m.splitAt(start);
        try m.splitAt(end);
        var i = m.indexAfter(start);
        if (i > 0 and m.vmas.items[i - 1].start >= start) i -= 1;
        // The Srcs of the lazy VMAs removed, to see if others use them.
        var gone: [8]*Src = undefined;
        var nlazy: usize = 0;
        while (i < m.vmas.items.len and m.vmas.items[i].start < end) {
            const v = m.vmas.items[i];
            if (v.end <= start) {
                i += 1;
                continue;
            }
            _ = m.vmas.orderedRemove(i);
            if (v.src) |s| {
                if (std.mem.indexOfScalar(*Src, gone[0..@min(nlazy, gone.len)], s) == null) {
                    if (nlazy < gone.len) gone[nlazy] = s;
                    nlazy += 1;
                }
            }
            // Shared pages are others' too; a chunk of them goes when
            // nothing maps it, and is never reused for another mapping.
            if (!v.shared) m.zero(v.start, v.end);
        }
        if (nlazy > 0) m.dropSrcs(if (nlazy <= gone.len) gone[0..nlazy] else null);
        m.dropPads(start, end);
        try m.trimOverlays(start, end);
        try m.refreshRange(start - start % chunk_size, std.mem.alignForward(u64, end, chunk_size));
    }

    /// After an unmap of [start, end) that took part of a MAP_SHARED
    /// mapping (`insertShared`), pads the freed pages in the chunks at its
    /// ends where a shared mapping is left: those pages are the shared
    /// chunk's (a file's, for a file mapping), which unmap leaves as they
    /// are, so a mapping placed there later would see them rather than
    /// zeros. insertShared pads a new mapping's chunks the same way, and
    /// dropPads takes the pads out with the last of it. A program that
    /// unmaps the parts of a mapped file it doesn't need, as llama.cpp
    /// does a model's header, would otherwise get the file's bytes in its
    /// next anonymous mapping. munmap and a shrinking mremap call it, not
    /// MAP_FIXED, which unmaps to map over the same pages.
    pub fn padShared(m: *Mm, start: u64, end: u64) Error!void {
        if (start >= end) return;
        m.lockSpin();
        defer m.lock.unlock();
        const first = start / chunk_size;
        const last = (end - 1) / chunk_size;
        for ([2]u64{ first, last }, 0..) |ci, k| {
            if (k == 1 and last == first) break;
            const cs = ci * chunk_size;
            const ce = cs + chunk_size;
            var i = m.indexAfter(cs);
            if (i > 0 and m.vmas.items[i - 1].end > cs) i -= 1;
            const left: ?Vma = while (i < m.vmas.items.len and m.vmas.items[i].start < ce) : (i += 1) {
                const x = m.vmas.items[i];
                if (x.shared and !x.pad) break x;
            } else null;
            var pad = left orelse continue;
            // A chunk made for a shared mapping (`insertShared`) belongs
            // to it whole. One that also has a private VMA, as vvar's
            // clock page has vdso beside it, keeps its freed pages free:
            // a pad there would make mincore see an unmapped page as
            // mapped.
            if (!m.allShared(ci)) continue;
            pad.start = @max(start, cs);
            pad.end = @min(end, ce);
            if (!m.isFree(pad.start, pad.end)) continue;
            pad.pad = true;
            pad.prot = .none;
            pad.name = .{};
            pad.src = null;
            try m.vmas.insert(m.gpa, m.indexAfter(pad.start), pad);
        }
    }

    /// Takes the overlays out of [start, end), splitting any that
    /// straddle its ends, after their VMAs went.
    fn trimOverlays(m: *Mm, start: u64, end: u64) Error!void {
        var w = m.walk(start, end);
        defer w.deinit();
        while (w.next()) |ci| {
            const c = m.chunks.get(ci) orelse continue;
            if (c.overlays.items.len == 0) continue;
            const cs = ci * chunk_size;
            try m.trimChunk(ci, c, @max(start, cs) - cs, @min(end, cs + chunk_size) - cs);
        }
    }

    /// trimOverlays within one chunk, [lo, hi) as offsets in it.
    fn trimChunk(m: *Mm, ci: u64, c: *Chunk, lo: u64, hi: u64) Error!void {
        {
            var changed = false;
            var i: usize = 0;
            while (i < c.overlays.items.len) {
                const o = c.overlays.items[i];
                if (o.hi <= lo or o.lo >= hi) {
                    i += 1;
                    continue;
                }
                changed = true;
                if (o.lo < lo and o.hi > hi) {
                    // The middle goes: two overlays over the same pages.
                    try c.overlays.insert(m.gpa, i + 1, .{ .lo = hi, .hi = o.hi, .pages = o.pages, .poff = o.poff + (hi - o.lo) });
                    _ = o.pages.refs.fetchAdd(1, .acq_rel);
                    c.overlays.items[i].hi = lo;
                    i += 2;
                } else if (o.lo < lo) {
                    c.overlays.items[i].hi = lo;
                    i += 1;
                } else if (o.hi > hi) {
                    c.overlays.items[i].lo = hi;
                    c.overlays.items[i].poff = o.poff + (hi - o.lo);
                    i += 1;
                } else {
                    _ = c.overlays.orderedRemove(i);
                    m.dropRef(o.pages);
                }
            }
            if (changed) m.dropRuns(ci, c, lo, hi);
        }
    }

    /// The overlay under chunk offset `off`, if any.
    fn overlayAt(c: *const Chunk, off: u64) ?*Overlay {
        for (c.overlays.items) |*o| if (off >= o.lo and off < o.hi) return o;
        return null;
    }

    /// A write to a copy-on-write page (`Vma.cow`): the page becomes the
    /// chunk's own, with the file's contents as they are now.
    fn breakCow(m: *Mm, ci: u64, c: *Chunk, off_in: u64) Error!void {
        const off = off_in - off_in % page;
        const o = overlayAt(c, off) orelse return;
        @memcpy(c.mem[@intCast(off)..][0..page], o.pages.mem[@intCast(o.poff + (off - o.lo))..][0..page]);
        try m.trimChunk(ci, c, off, off + page);
        try m.remap(ci, c);
    }

    /// Breaks copy-on-write for the pages of [va, end) in `cow` VMAs,
    /// before the host writes them for the guest.
    fn unshare(m: *Mm, va: u64, end: u64) Error!void {
        var at = va - va % page;
        while (at < end) : (at += page) {
            const c = m.chunks.get(at / chunk_size) orelse continue;
            if (c.overlays.items.len == 0) {
                at = (at / chunk_size + 1) * chunk_size - page;
                continue;
            }
            const v = m.find(at) orelse continue;
            if (v.cow) try m.breakCow(at / chunk_size, c, at % chunk_size);
        }
    }

    /// Unmaps the runs of chunk `ci` that overlap [lo, hi) (chunk offsets),
    /// whose memory changed, so `remap` maps them anew.
    fn dropRuns(m: *Mm, ci: u64, c: *Chunk, lo: u64, hi: u64) void {
        const cs = ci * chunk_size;
        var kept: u16 = 0;
        for (c.runs[0..c.nruns]) |r| {
            if (r.va < cs + hi and r.va + r.len > cs + lo) {
                m.unmapAll(r.va);
                continue;
            }
            c.runs[kept] = r;
            kept += 1;
        }
        c.nruns = kept;
    }

    /// Adds a file VMA at any page, MAP_SHARED or copy-on-write
    /// (`Vma.cow`), `v.offset` its file offset,
    /// over chunks that may hold other mappings: each piece of it within
    /// one chunk and one file chunk is an overlay of the file chunk's
    /// pages, from `pagesFor(ctx, file_chunk_index)`, which takes a
    /// reference to them for the overlay, under the table's lock, so a
    /// process unmapping them meanwhile can't free them.
    pub fn insertFile(m: *Mm, v: Vma, ctx: anytype, comptime pagesFor: fn (@TypeOf(ctx), u64) Error!*Pages) Error!void {
        std.debug.assert((v.shared or v.cow) and v.kind == .file and v.start % page == 0 and v.end % page == 0 and v.start < v.end and v.offset % page == 0);
        defer m.settle(false);
        m.lockSpin();
        defer m.lock.unlock();
        if (!m.isFree(v.start, v.end)) return error.BadAddress;
        try m.vmas.insert(m.gpa, m.indexAfter(v.start), v);
        errdefer {
            const i = m.indexAfter(v.start) - 1;
            _ = m.vmas.orderedRemove(i);
            m.trimOverlays(v.start, v.end) catch {};
            m.refreshRange(v.start - v.start % chunk_size, std.mem.alignForward(u64, v.end, chunk_size)) catch {};
        }
        var at = v.start;
        while (at < v.end) {
            const ci = at / chunk_size;
            const cs = ci * chunk_size;
            const fo = v.offset + (at - v.start);
            const hi = @min(v.end, cs + chunk_size, at + (chunk_size - fo % chunk_size));
            const c = try m.populate(at);
            // A copy-on-write chunk has no overlays (`Chunk.cow`).
            try m.own(ci, c);
            try c.overlays.ensureUnusedCapacity(m.gpa, 1);
            const pg = try pagesFor(ctx, fo / chunk_size);
            var i: usize = 0;
            while (i < c.overlays.items.len and c.overlays.items[i].lo < at - cs) i += 1;
            c.overlays.insertAssumeCapacity(i, .{ .lo = at - cs, .hi = hi - cs, .pages = pg, .poff = fo % chunk_size });
            m.dropRuns(ci, c, at - cs, hi - cs);
            try m.remap(ci, c);
            at = hi;
        }
    }

    /// Adds a shared anonymous VMA (`v.shared`) at any page, for a 9front
    /// shared segment, which segattach places beside private ones in the
    /// same chunk: each piece of it within a chunk is an overlay of pages
    /// of its own, allocated now and zero, so fork shares them however
    /// the rest of the chunk goes, and they're freed with the last Mm
    /// that maps them. `v` must not have a Src.
    pub fn insertOverlaid(m: *Mm, v: Vma) Error!void {
        std.debug.assert(v.shared and v.src == null and v.start % page == 0 and v.end % page == 0 and v.start < v.end);
        defer m.settle(false);
        m.lockSpin();
        defer m.lock.unlock();
        if (!m.isFree(v.start, v.end)) return error.BadAddress;
        try m.vmas.insert(m.gpa, m.indexAfter(v.start), v);
        errdefer {
            const i = m.indexAfter(v.start) - 1;
            _ = m.vmas.orderedRemove(i);
            m.trimOverlays(v.start, v.end) catch {};
            m.refreshRange(v.start - v.start % chunk_size, std.mem.alignForward(u64, v.end, chunk_size)) catch {};
        }
        var at = v.start;
        while (at < v.end) {
            const ci = at / chunk_size;
            const cs = ci * chunk_size;
            const hi = @min(v.end, cs + chunk_size);
            const c = try m.populate(at);
            try m.own(ci, c);
            try c.overlays.ensureUnusedCapacity(m.gpa, 1);
            const mem = m.engine.allocPages(@intCast((hi - at) / page)) catch return error.NoSpace;
            const pg = m.gpa.create(Pages) catch {
                m.engine.freePages(mem);
                return error.OutOfMemory;
            };
            pg.* = .{ .mem = mem };
            var i: usize = 0;
            while (i < c.overlays.items.len and c.overlays.items[i].lo < at - cs) i += 1;
            c.overlays.insertAssumeCapacity(i, .{ .lo = at - cs, .hi = hi - cs, .pages = pg, .poff = 0 });
            m.dropRuns(ci, c, at - cs, hi - cs);
            try m.remap(ci, c);
            at = hi;
        }
    }

    /// Removes the padding of the chunks overlapping [start, end) where
    /// it's all that's left.
    fn dropPads(m: *Mm, start: u64, end: u64) void {
        // Called once [start, end)'s VMAs are gone, so only the chunks at
        // its ends can still hold any: not a walk of every chunk between.
        if (start >= end) return;
        const first = start / chunk_size;
        const last = (end - 1) / chunk_size;
        for ([2]u64{ first, last }, 0..) |ci, k| {
            if (k == 1 and last == first) break;
            const cs = ci * chunk_size;
            const ce = cs + chunk_size;
            var i = m.indexAfter(cs);
            if (i > 0 and m.vmas.items[i - 1].end > cs) i -= 1;
            var only_pads = true;
            var any = false;
            var j = i;
            while (j < m.vmas.items.len and m.vmas.items[j].start < ce) : (j += 1) {
                any = true;
                if (!m.vmas.items[j].pad) only_pads = false;
            }
            if (!any or !only_pads) continue;
            while (i < m.vmas.items.len and m.vmas.items[i].start < ce) _ = m.vmas.orderedRemove(i);
        }
    }

    /// Adds a MAP_SHARED VMA, `v.shared` set, and pads the rest of its
    /// chunks so their pages serve only it. For a file mapping, `pagesFor`
    /// gives each chunk's pages, shared with every process mapping the
    /// same part of the file; `v.start` must then sit at the file
    /// offset's place in a chunk; it takes a reference to them, under the
    /// table's lock, so a process unmapping them meanwhile can't free
    /// them, and the chunk takes its own. An anonymous one's pages come on
    /// first touch, as any.
    pub fn insertShared(m: *Mm, v: Vma, ctx: anytype, comptime pagesFor: ?fn (@TypeOf(ctx), u64) Error!*Pages) Error!void {
        std.debug.assert(v.shared and v.start % page == 0 and v.end % page == 0 and v.start < v.end);
        defer m.settle(false);
        m.lockSpin();
        defer m.lock.unlock();
        const lo = v.start - v.start % chunk_size;
        const hi = std.mem.alignForward(u64, v.end, chunk_size);
        if (!m.isFree(lo, hi)) return error.BadAddress;
        var ci = lo / chunk_size;
        while (ci * chunk_size < hi) : (ci += 1) if (m.chunks.contains(ci)) return error.BadAddress;
        try m.vmas.ensureUnusedCapacity(m.gpa, 3);
        var pad = v;
        pad.pad = true;
        pad.prot = .none;
        pad.name = .{};
        if (lo < v.start) {
            pad.start = lo;
            pad.end = v.start;
            m.vmas.insertAssumeCapacity(m.indexAfter(lo), pad);
        }
        m.vmas.insertAssumeCapacity(m.indexAfter(v.start), v);
        if (v.end < hi) {
            pad.start = v.end;
            pad.end = hi;
            m.vmas.insertAssumeCapacity(m.indexAfter(v.end), pad);
        }
        errdefer {
            var k: usize = 0;
            while (k < m.vmas.items.len) {
                const x = m.vmas.items[k];
                if (x.start >= lo and x.end <= hi) _ = m.vmas.orderedRemove(k) else k += 1;
            }
            var cj = lo / chunk_size;
            while (cj * chunk_size < hi) : (cj += 1) if (m.chunks.fetchRemove(cj)) |e| {
                for (e.value.runs[0..e.value.nruns]) |r| m.unmapAll(r.va);
                m.dropChunk(e.value);
            };
        }
        if (pagesFor) |f| {
            ci = lo / chunk_size;
            while (ci * chunk_size < hi) : (ci += 1) {
                const p = try f(ctx, ci);
                defer m.dropRef(p);
                _ = try m.addChunk(ci, p, false);
            }
        }
    }

    /// Changes the protection of [start, end), which must be covered by
    /// VMAs (else BadAddress, as Linux's ENOMEM).
    pub fn protect(m: *Mm, start: u64, end: u64, prot: Prot) Error!void {
        if (start >= end) return;
        defer m.settle(true);
        m.lockSpin();
        defer m.lock.unlock();
        if (!m.covered(start, end)) return error.BadAddress;
        try m.splitAt(start);
        try m.splitAt(end);
        for (m.vmas.items) |*v| {
            if (v.start >= start and v.end <= end) v.prot = prot;
        }
        m.merge();
        try m.refreshRange(start, end);
    }

    /// Whether a VMA holds `va`, for another thread than the one that
    /// changes the VMAs.
    pub fn mapped(m: *Mm, va: u64) bool {
        m.lockSpin();
        defer m.lock.unlock();
        return m.find(va) != null;
    }

    /// Whether VMAs that allow the access cover all of [va, va+len), for
    /// another thread than the one that changes the VMAs: before the host
    /// writes where the guest says, as 9front's okaddr checks a note
    /// handler's frame.
    pub fn permits(m: *Mm, va: u64, len: u64, write: bool) bool {
        const end = std.math.add(u64, va, len) catch return false;
        m.lockSpin();
        defer m.lock.unlock();
        var at = va;
        while (at < end) {
            const v = m.find(at) orelse return false;
            if (write and !v.prot.write) return false;
            if (!write and v.prot.perms() == null) return false;
            at = v.end;
        }
        return true;
    }

    /// The VMAs with a label (`Vma.label`), in order, as many as `buf`
    /// holds: for an ABI's view of its mappings (a 9front process's
    /// segments), from any thread.
    pub fn labelled(m: *Mm, buf: []Vma) []Vma {
        return m.snapshot(buf, true);
    }

    /// The VMAs, or with `only_labelled` those with a label, in order, as
    /// many as `buf` holds.
    pub fn snapshot(m: *Mm, buf: []Vma, only_labelled: bool) []Vma {
        m.lockSpin();
        defer m.lock.unlock();
        var n: usize = 0;
        for (m.vmas.items) |v| {
            if (only_labelled and v.label == 0) continue;
            if (n == buf.len) break;
            buf[n] = v;
            n += 1;
        }
        return buf[0..n];
    }

    /// How many references the pages under `va` have (each Mm mapping
    /// them holds one), or 0 if none are allocated there.
    pub fn pageRefs(m: *Mm, va: u64) u32 {
        m.lockSpin();
        defer m.lock.unlock();
        const c = m.chunks.get(va / chunk_size) orelse return 0;
        if (overlayAt(c, va % chunk_size)) |o| return o.pages.refs.load(.acquire);
        return c.pages.refs.load(.acquire);
    }

    /// How many address spaces the Mm is mapped into (`spaces`).
    pub fn nspaces(m: *Mm) usize {
        m.lockSpin();
        defer m.lock.unlock();
        return m.spaces.items.len;
    }

    /// Whether `va`'s chunk is allocated, so a fault there isn't its
    /// first touch.
    pub fn touched(m: *Mm, va: u64) bool {
        m.lockSpin();
        defer m.lock.unlock();
        return m.chunks.contains(va / chunk_size);
    }

    /// Whether VMAs cover all of [start, end).
    pub fn covered(m: *Mm, start: u64, end: u64) bool {
        var at = start;
        while (at < end) {
            const v = m.find(at) orelse return false;
            at = v.end;
        }
        return true;
    }

    /// Joins neighbouring anonymous VMAs that only a split separated.
    fn merge(m: *Mm) void {
        var i: usize = 1;
        while (i < m.vmas.items.len) {
            if (mergeable(m.vmas.items[i - 1], m.vmas.items[i])) {
                m.vmas.items[i - 1].end = m.vmas.items[i].end;
                _ = m.vmas.orderedRemove(i);
            } else i += 1;
        }
    }

    /// Joins the VMA at index `i` to its neighbours where `mergeable`.
    fn mergeAt(m: *Mm, i: usize) void {
        if (i + 1 < m.vmas.items.len and mergeable(m.vmas.items[i], m.vmas.items[i + 1])) {
            m.vmas.items[i].end = m.vmas.items[i + 1].end;
            _ = m.vmas.orderedRemove(i + 1);
        }
        if (i > 0 and mergeable(m.vmas.items[i - 1], m.vmas.items[i])) {
            m.vmas.items[i - 1].end = m.vmas.items[i].end;
            _ = m.vmas.orderedRemove(i);
        }
    }

    /// Whether anonymous VMAs `a` and `b` touch and are alike, so they
    /// can be one.
    fn mergeable(a: Vma, b: Vma) bool {
        return a.end == b.start and a.prot.eql(b.prot) and a.kind == b.kind and a.kind != .file and a.kind != .shm and a.shared == b.shared and a.pad == b.pad and a.label == b.label;
    }

    /// Zeroes the allocated pages in [start, end), which the caller has
    /// made the Mm's own (`ownRange`).
    fn zero(m: *Mm, start: u64, end: u64) void {
        var w = m.walk(start, end);
        defer w.deinit();
        while (w.next()) |ci| {
            const c = m.chunks.get(ci) orelse continue;
            std.debug.assert(!c.cow);
            const cs = ci * chunk_size;
            var lo = @max(start, cs) - cs;
            const hi = @min(end, cs + chunk_size) - cs;
            while (lo < hi) {
                const b = c.backing(lo);
                const e = @min(hi, b.end);
                if (!b.overlay) {
                    @memset(b.mem[0..@intCast(e - lo)], 0);
                    // What was decoded or compiled from these pages goes: a
                    // mapping made here later reuses them. After the
                    // write, so a decode during it goes too.
                    m.hostWroteAll(b.mem[0..@intCast(e - lo)]);
                }
                lo = e;
            }
        }
    }

    /// Remaps the allocated chunks overlapping [start, end) to match the
    /// VMAs, and frees those no VMA touches any more.
    fn refreshRange(m: *Mm, start: u64, end: u64) Error!void {
        var w = m.walk(start, end);
        defer w.deinit();
        while (w.next()) |ci| {
            const c = m.chunks.get(ci) orelse continue;
            try m.remap(ci, c);
        }
    }

    /// Maps a chunk's in-VMA pages as runs that share permissions.
    fn remap(m: *Mm, ci: u64, c: *Chunk) Error!void {
        m.remaps +%= 1;
        if (m.refs.load(.acquire) > 1) return m.remapShared(ci, c);
        for (c.runs[0..c.nruns]) |r| m.unmapAll(r.va);
        c.nruns = 0;
        const cs = ci * chunk_size;
        var any = false;
        var p: u64 = 0;
        while (p < pages_per_chunk) {
            const va = cs + p * page;
            const v = m.find(va) orelse {
                p += 1;
                continue;
            };
            any = true;
            // A lazy mapping's pages past its file's end stay unmapped,
            // so a touch faults, and `fault` makes it SIGBUS.
            const live = v.liveEnd();
            if (va >= live) {
                p += 1;
                continue;
            }
            var run_end = @min(live, cs + chunk_size);
            var whole = live == v.end;
            // Neighbouring VMAs with the same page permissions share one
            // run, so a heap of many small mappings (musl's malloc makes one
            // per group) stays a region per chunk, not one per mapping.
            while (whole and run_end < cs + chunk_size) {
                const w = m.find(run_end) orelse break;
                if (!std.meta.eql(w.prot.perms(), v.prot.perms())) break;
                const we = w.liveEnd();
                if (we <= run_end) break;
                run_end = @min(we, cs + chunk_size);
                whole = we == w.end;
            }
            const b = c.backing(p * page);
            run_end = @min(run_end, cs + b.end);
            const n = (run_end - va) / page;
            if (v.prot.perms()) |perms_v| {
                var perms = perms_v;
                // Copy-on-write pages fault on a write (`fault`): file
                // pages under a private mapping, or a fork's.
                if ((b.overlay and v.cow) or c.cow) perms.write = false;
                m.mapAll(va, @alignCast(b.mem[0..@intCast(n * page)]), perms) catch return error.OutOfMemory;
                c.runs[c.nruns] = .{ .va = va, .len = n * page, .perms = perms };
                c.nruns += 1;
            }
            p += n;
        }
        if (!any) {
            _ = m.chunks.remove(ci);
            m.dropChunk(c);
        }
    }

    /// `remap` while other threads share the Mm, and run guest code while
    /// this one changes the layout. Unmapping a run and mapping it again
    /// leaves its pages unmapped in between, where another thread's access
    /// faults or, in a syscall, fails with EFAULT, so runs whose pages keep
    /// their permissions stay mapped as they are, and only pages outside
    /// them are mapped, as new runs that don't merge with the kept ones.
    fn remapShared(m: *Mm, ci: u64, c: *Chunk) Error!void {
        const cs = ci * chunk_size;
        var want: [pages_per_chunk]?engine.Perms = undefined;
        var any = false;
        for (&want, 0..) |*w, p| {
            const v = m.find(cs + p * page);
            w.* = if (v) |x| x.prot.perms() else null;
            if (v != null) any = true;
            if (v) |x| if (cs + p * page >= x.liveEnd()) {
                w.* = null;
            };
            if (w.* != null and (c.cow or (v.?.cow and overlayAt(c, p * page) != null))) w.*.?.write = false;
        }
        if (!any) {
            for (c.runs[0..c.nruns]) |r| m.unmapAll(r.va);
            c.nruns = 0;
            _ = m.chunks.remove(ci);
            m.dropChunk(c);
            return;
        }
        var in_run: [pages_per_chunk]bool = @splat(false);
        var kept: u16 = 0;
        for (c.runs[0..c.nruns]) |r| {
            const first: usize = @intCast((r.va - cs) / page);
            const n: usize = @intCast(r.len / page);
            const same = for (want[first..][0..n]) |w| {
                if (w == null or !std.meta.eql(w.?, r.perms)) break false;
            } else true;
            if (!same) {
                m.unmapAll(r.va);
                continue;
            }
            @memset(in_run[first..][0..n], true);
            c.runs[kept] = r;
            kept += 1;
        }
        c.nruns = kept;
        var p: usize = 0;
        while (p < pages_per_chunk) {
            const perms = want[p] orelse {
                p += 1;
                continue;
            };
            if (in_run[p]) {
                p += 1;
                continue;
            }
            const off = p * page;
            const b = c.backing(off);
            const limit: usize = @intCast(b.end / page);
            var q = p + 1;
            while (q < limit and !in_run[q] and want[q] != null and std.meta.eql(want[q].?, perms)) q += 1;
            m.mapAll(cs + off, @alignCast(b.mem[0..@intCast((q - p) * page)]), perms) catch return error.OutOfMemory;
            c.runs[c.nruns] = .{ .va = cs + off, .len = (q - p) * page, .perms = perms };
            c.nruns += 1;
            p = q;
        }
    }

    /// Makes chunk `ci`'s pages the Mm's own before anything writes them,
    /// if a fork shares them copy-on-write (`Chunk.cow`): copies them,
    /// or, if no other Mm holds them any more (it wrote first, or exited),
    /// keeps them, and maps the chunk with write again. The chunk must
    /// hold a VMA's pages. NoSpace if there's no memory for the copy, as
    /// for a first touch.
    fn own(m: *Mm, ci: u64, c: *Chunk) Error!void {
        if (!c.cow) return;
        std.debug.assert(c.overlays.items.len == 0);
        const old = c.pages;
        // Only this Mm can add a reference now: by forking, or pinning,
        // both under `lock`.
        if (old.refs.load(.acquire) == 1) {
            c.cow = false;
            return m.remap(ci, c);
        }
        try m.cow_done.ensureUnusedCapacity(m.gpa, 1);
        const p = try m.newPages();
        copySparse(p.mem, old.mem);
        p.refs.store(1, .release);
        c.pages = p;
        c.mem = p.mem;
        c.cow = false;
        m.dropRuns(ci, c, 0, chunk_size);
        // Break before make: no other thread's vCPU may still reach the
        // old pages once the new ones are mapped. A vCPU's TLB keeps
        // entries for pages the page tables no longer map until it's
        // shot down, so a thread whose vCPU held a read-only entry for an
        // old page could store to the new page, through a fresh walk,
        // and still load from the old one, reading back older values of
        // what it had just written. On KVM pnpm's spawn found its PATH
        // torn, and a memcpy's head came back stale.
        if (m.refs.load(.acquire) > 1) m.shootdownAll();
        // Then the other Mm may have them for its own (`settle`).
        m.cow_done.appendAssumeCapacity(old);
        try m.remap(ci, c);
    }

    /// `own` for the copy-on-write chunks overlapping [start, end), before
    /// the host writes pages there. With `drop_whole`, a chunk wholly
    /// inside it is dropped instead, for a caller about to unmap all of
    /// its pages: its next touch allocates a fresh one.
    /// The indices of the allocated chunks in [start, end), in order: a
    /// range's indices one by one, or, for a range with many more of them
    /// than the Mm has chunks (a reservation of terabytes, as FEX-Emu
    /// makes of the 47 bits above an x86 guest's), the allocated ones,
    /// sorted. A walk of each index of 64 TiB is a billion steps.
    const Walk = struct {
        m: *Mm,
        ci: u64,
        hi: u64,
        list: ?[]u64 = null,
        i: usize = 0,

        fn next(w: *Walk) ?u64 {
            if (w.list) |l| {
                if (w.i == l.len) return null;
                w.i += 1;
                return l[w.i - 1];
            }
            while (w.ci < w.hi) {
                w.ci += 1;
                if (w.m.chunks.contains(w.ci - 1)) return w.ci - 1;
            }
            return null;
        }

        fn deinit(w: *Walk) void {
            if (w.list) |l| w.m.gpa.free(l);
        }
    };

    fn walk(m: *Mm, start: u64, end: u64) Walk {
        const lo = start / chunk_size;
        const hi = if (end == 0) 0 else (end - 1) / chunk_size + 1;
        var w: Walk = .{ .m = m, .ci = lo, .hi = @max(lo, hi) };
        if (w.hi - lo <= 4 * @as(u64, m.chunks.count()) + 1024) return w;
        var l: std.ArrayList(u64) = .empty;
        var it = m.chunks.keyIterator();
        while (it.next()) |k| if (k.* >= lo and k.* < hi) l.append(m.gpa, k.*) catch {
            l.deinit(m.gpa);
            return w;
        };
        std.mem.sort(u64, l.items, {}, std.sort.asc(u64));
        w.list = l.toOwnedSlice(m.gpa) catch {
            l.deinit(m.gpa);
            return w;
        };
        return w;
    }

    fn ownRange(m: *Mm, start: u64, end: u64, drop_whole: bool) Error!void {
        var w = m.walk(start, end);
        defer w.deinit();
        while (w.next()) |ci| {
            const c = m.chunks.get(ci) orelse continue;
            if (!c.cow) continue;
            if (drop_whole and ci * chunk_size >= start and (ci + 1) * chunk_size <= end) {
                for (c.runs[0..c.nruns]) |r| m.unmapAll(r.va);
                c.nruns = 0;
                _ = m.chunks.remove(ci);
                // A fault on it from another thread meanwhile is retried.
                m.remaps +%= 1;
                m.dropChunk(c);
                continue;
            }
            try m.own(ci, c);
        }
    }

    /// Allocates the chunk holding `va` if it isn't yet, and maps it.
    fn populate(m: *Mm, va: u64) Error!*Chunk {
        const ci = va / chunk_size;
        if (m.chunks.get(ci)) |c| return c;
        const p = try m.newPages();
        m.fillNew(ci, p.mem);
        return m.addChunk(ci, p, false) catch |e| {
            // A failed addChunk leaves the pages unreferenced.
            if (p.refs.load(.acquire) == 0) {
                m.engine.freePages(p.mem);
                m.gpa.destroy(p);
            }
            return e;
        };
    }

    pub const Access = enum { read, write, exec };

    /// Serves a guest fault at `va`: allocates the page's chunk if the
    /// VMA allows the access. Returns null for a real fault (SIGSEGV), and
    /// otherwise `remaps` as of now, for the caller to retry. A fault on a
    /// page that's allocated and allowed is a vCPU's stale view, after
    /// another thread mapped it, or a touch inside another thread's remap
    /// of the chunk; the caller gives up only if the same fault repeats
    /// with no remap in between.
    ///
    /// A write to a chunk a fork shares copy-on-write copies it (`own`),
    /// NoSpace if that finds no memory. A page of a lazy file mapping
    /// wholly past the file's end is Bus (SIGBUS). A new chunk's file
    /// pages are read with the lock dropped (`fillUnlocked`).
    pub fn fault(m: *Mm, va: u64, access: Access) (Error || error{Bus})!?u64 {
        m.fillUnlocked(va, access);
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        const v = m.find(va) orelse return null;
        const ok = switch (access) {
            .read => v.prot.read or v.prot.write or v.prot.exec,
            .write => v.prot.write,
            .exec => v.prot.exec,
        };
        if (!ok) return null;
        const c = m.chunks.get(va / chunk_size) orelse try m.populate(va);
        if (va - va % page >= v.liveEnd()) return error.Bus;
        if (access == .write) try m.own(va / chunk_size, c);
        if (access == .write and v.cow) try m.breakCow(va / chunk_size, c, va % chunk_size);
        return m.remaps;
    }

    /// Makes [va, va+len) ready for the host to read (or with `write`, to
    /// write) on the guest's behalf, as a syscall's buffer: every page
    /// must be in a VMA that allows it, and is allocated if it isn't yet.
    /// BadAddress is EFAULT.
    pub fn touch(m: *Mm, va: u64, len: u64, write: bool) Error!void {
        if (len == 0) return;
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        try m.touchLocked(va, len, write);
    }

    fn touchLocked(m: *Mm, va: u64, len: u64, write: bool) Error!void {
        const end = std.math.add(u64, va, len) catch return error.BadAddress;
        var at = va;
        while (at < end) {
            const v = m.find(at) orelse return error.BadAddress;
            if (write and !v.prot.write) return error.BadAddress;
            if (!write and !(v.prot.read or v.prot.write or v.prot.exec)) return error.BadAddress;
            at = @min(v.end, end);
        }
        var ci = va / chunk_size;
        while (ci * chunk_size < end) : (ci += 1) {
            if (!write and m.chunks.get(ci) == null) m.shareLocked(ci);
            const c = try m.populate(ci * chunk_size);
            if (write) try m.own(ci, c);
        }
        // A lazy mapping's pages past its file's end, found only once
        // they're filled, are EFAULT to a syscall, as on Linux.
        at = va;
        while (at < end) {
            const v = m.find(at).?;
            if (v.liveEnd() < @min(v.end, end)) return error.BadAddress;
            at = @min(v.end, end);
        }
        if (write) try m.unshare(va, end);
    }

    /// The host's view of [va, va+len), which must lie in one chunk, as
    /// `touch` checks it: for a futex word. The slice stays valid while a
    /// VMA covers it, since a remap moves no memory, where a translate
    /// through the address space can miss in another thread's remap. A
    /// copy-on-write chunk is made the Mm's own first, read or not, since
    /// the copy a later write makes would move it.
    pub fn hostSlice(m: *Mm, va: u64, len: u64, write: bool) Error![]u8 {
        const end = std.math.add(u64, va, len) catch return error.BadAddress;
        if (len == 0 or (end - 1) / chunk_size != va / chunk_size) return error.BadAddress;
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        try m.touchLocked(va, len, write);
        const c = m.chunks.get(va / chunk_size).?;
        try m.own(va / chunk_size, c);
        const off = va % chunk_size;
        const b = c.backing(off);
        if (len > b.end - off) return error.BadAddress;
        return b.mem[0..@intCast(len)];
    }

    /// Copies between guest [va, va+buf.len) and `buf` for a syscall, as
    /// `touch` checks it (`to_guest` needs write access), through the
    /// chunks' own memory under the lock. Unlike a copy through the
    /// address space, another thread's remap can't make it miss.
    pub fn copy(m: *Mm, va: u64, buf: []u8, to_guest: bool) Error!void {
        if (buf.len == 0) return;
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        try m.touchLocked(va, buf.len, to_guest);
        var at = va;
        const end = va + buf.len;
        while (at < end) {
            const c = m.chunks.get(at / chunk_size).?;
            const cs = at - at % chunk_size;
            const b = c.backing(at - cs);
            const hi = @min(end, cs + b.end);
            const g = b.mem[0..@intCast(hi - at)];
            const h = buf[@intCast(at - va)..@intCast(hi - va)];
            if (to_guest) {
                @memcpy(g, h);
                m.hostWroteAll(g);
            } else @memcpy(h, g);
            at = hi;
        }
    }

    /// The host's view of [va, va+len), allocating as needed but ignoring
    /// the VMA's protection: for the loader, which writes read-only text.
    /// Calls `f(ctx, host_slice, offset)` for each piece.
    pub fn hostEach(m: *Mm, va: u64, len: u64, ctx: anytype, comptime f: fn (@TypeOf(ctx), []u8, u64) void) Error!void {
        var at = va;
        const end = va + len;
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        while (at < end) {
            if (m.find(at) == null) return error.BadAddress;
            try m.own(at / chunk_size, try m.populate(at));
            try m.unshare(at, @min(end, (at / chunk_size + 1) * chunk_size));
            const c = m.chunks.get(at / chunk_size).?;
            const cs = at - at % chunk_size;
            const b = c.backing(at - cs);
            const hi = @min(end, cs + b.end);
            f(ctx, b.mem[0..@intCast(hi - at)], at - va);
            m.hostWroteAll(b.mem[0..@intCast(hi - at)]);
            at = hi;
        }
    }

    /// Copies `data` to `va` from the host, through `hostEach`.
    pub fn hostWrite(m: *Mm, va: u64, data: []const u8) Error!void {
        try m.hostEach(va, data.len, data, struct {
            fn f(d: []const u8, dst: []u8, off: u64) void {
                @memcpy(dst, d[@intCast(off)..][0..dst.len]);
            }
        }.f);
    }

    /// Grows the VMA of `kind` that ends at `old_end` to `new_end`, for a
    /// brk: [old_end, new_end) must be free. False if there's no such VMA
    /// or its pages can't be mapped, and nothing changes.
    pub fn extend(m: *Mm, old_end: u64, new_end: u64, kind: Kind) bool {
        std.debug.assert(old_end % page == 0 and new_end % page == 0 and old_end < new_end);
        m.lockSpin();
        defer m.lock.unlock();
        const v = m.find(old_end -| 1) orelse return false;
        if (v.kind != kind or v.end != old_end or !m.isFree(old_end, new_end)) return false;
        v.end = new_end;
        m.refreshRange(old_end -| chunk_size, new_end) catch {
            v.end = old_end;
            return false;
        };
        return true;
    }

    /// A private copy for fork: the same VMAs, with MAP_SHARED pages
    /// shared, and private ones shared copy-on-write (`Chunk.cow`), each
    /// side's first write to a chunk copying it. (mmap aligns shared
    /// mappings to chunks, so a chunk is all shared or not.) Before it
    /// returns, the parent's chunks are mapped without write on all its
    /// vCPUs (`settle`), so no later write of its threads reaches the
    /// child. Chunks with overlays, and those a pin holds for I/O into
    /// them, are copied now.
    pub fn fork(m: *Mm) (Error || engine.CreateError)!*Mm {
        return m.forkTo(try create(m.gpa, m.engine, m.arch));
    }

    /// `fork` into `as`, which stays the caller's (`createIn`): a 9front
    /// rfork child's.
    pub fn forkInto(m: *Mm, as: engine.AddressSpace) Error!*Mm {
        return m.forkTo(try createIn(m.gpa, m.engine, m.arch, as));
    }

    fn forkTo(m: *Mm, n: *Mm) Error!*Mm {
        errdefer n.put();
        defer m.settle(true);
        m.lockSpin();
        defer m.lock.unlock();
        try n.vmas.appendSlice(n.gpa, m.vmas.items);
        try n.srcs.ensureTotalCapacity(n.gpa, m.srcs.items.len);
        for (m.srcs.items) |s| n.srcs.appendAssumeCapacity(s.get());
        n.brk_start = m.brk_start;
        n.brk = m.brk;
        // A shared mapping's chunks that no one has touched yet are made
        // now, so parent and child share them too, as PostgreSQL's
        // shared buffers need.
        for (m.vmas.items) |v| {
            if (!v.shared or v.pad) continue;
            var ci = v.start / chunk_size;
            while (ci * chunk_size < v.end) : (ci += 1) {
                if (m.chunks.contains(ci) or !m.allShared(ci)) continue;
                const p = try m.newPages();
                _ = m.addChunk(ci, p, false) catch |err| {
                    m.freeP(p);
                    return err;
                };
            }
        }
        var made_cow = false;
        var it = m.chunks.iterator();
        while (it.next()) |e| {
            const ci = e.key_ptr.*;
            const c = e.value_ptr.*;
            // A chunk with overlays has private pages around them.
            const shared = c.overlays.items.len == 0 and m.allShared(ci);
            if (shared) {
                _ = try n.addChunk(ci, c.pages, false);
                continue;
            }
            // A private chunk's other references are other Mms' (it's
            // copy-on-write already) or pins'. A pin may be a read into
            // the pages, which must stay this Mm's.
            if (c.overlays.items.len == 0 and (c.cow or c.pages.refs.load(.acquire) == 1)) {
                _ = try n.addChunk(ci, c.pages, true);
                if (!c.cow) {
                    c.cow = true;
                    made_cow = true;
                    try m.remap(ci, c);
                }
                continue;
            }
            const p = try n.newPages();
            copySparse(p.mem, c.mem);
            const nc = n.addChunk(ci, p, false) catch |err| {
                if (p.refs.load(.acquire) == 0) {
                    n.engine.freePages(p.mem);
                    n.gpa.destroy(p);
                }
                return err;
            };
            if (c.overlays.items.len == 0) continue;
            // The overlays' file pages are shared, as MAP_SHARED is.
            try nc.overlays.ensureTotalCapacity(n.gpa, c.overlays.items.len);
            for (c.overlays.items) |o| {
                _ = o.pages.refs.fetchAdd(1, .acq_rel);
                nc.overlays.appendAssumeCapacity(o);
            }
            n.dropRuns(ci, nc, 0, chunk_size);
            try n.remap(ci, nc);
        }
        // The pages made copy-on-write are read-only now, but another
        // thread's vCPU may still write them through its TLB until it's
        // shot down. That's done before the lock goes: otherwise a third
        // thread's write fault could copy a chunk (`own`) while the
        // second still writes the old pages, and those writes would be
        // lost: a program whose threads write shared pages while one
        // forks read back older values.
        if (made_cow and m.refs.load(.acquire) > 1) m.shootdownAll();
        return n;
    }

    /// Whether every VMA with pages in chunk `ci` is shared, so fork shares
    /// it whole. A Linux shared mapping has its chunks to itself
    /// (`insertShared`); a 9front shared segment, placed at any page, may
    /// share one with a private segment, and then the child gets a copy,
    /// so no private page is ever shared.
    fn allShared(m: *Mm, ci: u64) bool {
        const cs = ci * chunk_size;
        var i = m.indexAfter(cs);
        if (i > 0 and m.vmas.items[i - 1].end > cs) i -= 1;
        var any = false;
        while (i < m.vmas.items.len and m.vmas.items[i].start < cs + chunk_size) : (i += 1) {
            if (!m.vmas.items[i].shared) return false;
            any = true;
        }
        return any;
    }

    /// MADV_DONTNEED: private pages in [start, end) read as zero again,
    /// or a private file mapping's as the file's. Shared ones keep their
    /// contents, as Linux's do.
    ///
    /// A file mapping with no Src to read again (the pages of a program's
    /// ELF segments that elf.load copies in, or a private mapping copied
    /// at mmap) keeps its contents: on Linux those pages would read as
    /// the file's again, and zeros would be the file's only by chance.
    /// Bun's standalone executables (Claude Code's) hand back the pages
    /// of their embedded sources in the .bun section, a writable
    /// segment, and read them again later; zeroed, they parse as NULs.
    /// Pages the program wrote keep its writes rather than reverting.
    ///
    /// Whole chunks in the range whose pages would all read as zero or
    /// as the file's again are freed, so the memory goes back to the
    /// engine (and from there to the host): their next touch allocates
    /// a fresh chunk, as their first did. So are those a fork shares
    /// copy-on-write, which only drops this Mm's reference; one the range
    /// covers in part is copied first (`own`), so the other process's
    /// pages stay as they are. NoSpace if that finds no memory.
    pub fn discard(m: *Mm, start: u64, end: u64) Error!void {
        defer m.settle(false);
        m.lockSpin();
        defer m.lock.unlock();
        m.dropWhole(start, end);
        try m.ownRange(start, end, false);
        for (m.vmas.items) |*v| {
            if (v.end <= start or v.start >= end or v.shared) continue;
            if (v.src != null)
                m.fillAllocated(v, @max(v.start, start), @min(v.end, end))
            else if (v.kind == .file and !v.cow)
                continue
            else
                m.zero(@max(v.start, start), @min(v.end, end));
        }
    }

    /// For `discard`: frees the allocated chunks wholly inside [start,
    /// end) that hold only private pages it would zero or fill from the
    /// file again. A chunk with overlays, or whose pages someone else holds
    /// (a pin, or a fork's shared mapping), is left to be zeroed in place,
    /// unless they're another Mm's copy-on-write.
    fn dropWhole(m: *Mm, start: u64, end: u64) void {
        var w = m.walk(start, end);
        defer w.deinit();
        while (w.next()) |ci| {
            if (ci * chunk_size < start or (ci + 1) * chunk_size > end) continue;
            const c = m.chunks.get(ci) orelse continue;
            if (c.overlays.items.len != 0 or (c.pages.refs.load(.acquire) != 1 and !c.cow)) continue;
            const cs = ci * chunk_size;
            var i = m.indexAfter(cs);
            if (i > 0 and m.vmas.items[i - 1].end > cs) i -= 1;
            const ok = while (i < m.vmas.items.len and m.vmas.items[i].start < cs + chunk_size) : (i += 1) {
                const v = m.vmas.items[i];
                if (v.shared or (v.src == null and v.kind == .file and !v.cow)) break false;
            } else true;
            if (!ok) continue;
            for (c.runs[0..c.nruns]) |r| m.unmapAll(r.va);
            c.nruns = 0;
            _ = m.chunks.remove(ci);
            // A fault on it from another thread meanwhile is retried.
            m.remaps +%= 1;
            m.dropChunk(c);
        }
    }

    /// Copies the allocated pages of [src, src+len) to dst, for mremap's
    /// move. dst must be in a VMA already; pages never allocated at src
    /// are left unallocated at dst, zero or, in a lazily filled mapping
    /// moved with its file offset, the file's as at src.
    pub fn copyRange(m: *Mm, src: u64, dst: u64, len: u64) Error!void {
        var copied = false;
        defer if (copied) m.settle(false);
        m.lockSpin();
        defer {
            copied = m.cow_old.items.len + m.cow_done.items.len > 0;
            m.lock.unlock();
        }
        const lazy = if (m.find(dst)) |v| v.src != null else false;
        var off: u64 = 0;
        while (off < len) : (off += page) {
            const sc = m.chunks.get((src + off) / chunk_size) orelse continue;
            const so = (src + off) % chunk_size;
            const from = sc.backing(so).mem[0..page];
            // A lazy mapping's new chunk is filled from the file, so a
            // page the guest zeroed is copied too.
            if (!lazy and std.mem.allEqual(u8, from, 0)) continue;
            const dc = try m.populate(dst + off);
            try m.own((dst + off) / chunk_size, dc);
            const do = (dst + off) % chunk_size;
            @memcpy(dc.backing(do).mem[0..page], from);
            m.hostWroteAll(dc.backing(do).mem[0..page]);
        }
    }

    /// The pages under va and its offset in them, if va is in a shared
    /// mapping: what processes sharing the pages key a futex on.
    pub fn sharedAt(m: *Mm, va: u64) ?struct { pages: *Pages, off: u64 } {
        m.lockSpin();
        defer m.lock.unlock();
        const v = m.find(va) orelse return null;
        if (!v.shared) return null;
        const c = m.chunks.get(va / chunk_size) orelse return null;
        const off = va % chunk_size;
        for (c.overlays.items) |o| if (off >= o.lo and off < o.hi) return .{ .pages = o.pages, .off = o.poff + (off - o.lo) };
        return .{ .pages = c.pages, .off = off };
    }

    /// Bytes of guest memory allocated.
    pub fn bytes(m: *const Mm) u64 {
        return m.allocated.load(.acquire);
    }

    /// /proc/n/maps.
    pub fn mapsText(m: *Mm, w: *std.Io.Writer) void {
        m.lockSpin();
        defer m.lock.unlock();
        for (m.vmas.items, 0..) |v0, i| {
            if (v0.pad) continue;
            // A run of VMAs that are one file mapping in pieces (elf.load
            // splits a segment where pages are copied in or read as
            // they're touched) is one line, as Linux's one VMA is.
            if (i + 1 < m.vmas.items.len and joins(v0, m.vmas.items[i + 1])) continue;
            var v = v0;
            var j = i;
            while (j > 0 and joins(m.vmas.items[j - 1], m.vmas.items[j])) j -= 1;
            v.start = m.vmas.items[j].start;
            v.offset = m.vmas.items[j].offset;
            const name: []const u8 = switch (v.kind) {
                .heap => "[heap]",
                .stack => "[stack]",
                .vdso => "[vdso]",
                .file, .shm => v.name.slice(),
                .anon => "",
            };
            w.print("{x:0>8}-{x:0>8} {c}{c}{c}{c} {x:0>8} 00:00 0", .{
                v.start,                                v.end,
                @as(u8, if (v.prot.read) 'r' else '-'), @as(u8, if (v.prot.write) 'w' else '-'),
                @as(u8, if (v.prot.exec) 'x' else '-'), @as(u8, if (v.shared) 's' else 'p'),
                v.offset,
            }) catch return;
            if (name.len > 0) w.print("{s: >20}{s}", .{ "", name }) catch return;
            w.writeAll("\n") catch return;
        }
    }

    /// Whether VMA `b` continues `a` as one file mapping: adjacent, the
    /// same file at the next offset, with the same permissions and kind.
    fn joins(a: Vma, b: Vma) bool {
        return a.kind == .file and b.kind == .file and a.end == b.start and !a.pad and !b.pad and
            a.shared == b.shared and a.label == b.label and std.meta.eql(a.prot, b.prot) and
            b.offset == a.offset + (a.end - a.start) and std.mem.eql(u8, a.name.slice(), b.name.slice());
    }
};

/// As segment.zig's: copies the non-zero pages of `src` into fresh `dst`.
fn copySparse(dst: []u8, src: []const u8) void {
    var off: usize = 0;
    while (off < src.len) : (off += page) {
        const p: []const u8 = src[off..][0..page];
        const words: []const u64 = @alignCast(std.mem.bytesAsSlice(u64, p));
        for (words) |w| {
            if (w != 0) {
                @memcpy(dst[off..][0..page], p);
                break;
            }
        }
    }
}

const testing = std.testing;

/// A translate-only address space over one run of host memory, for the
/// pin tests; `pin` resolves a buffer through `guestmem.contiguous`, which
/// only needs `translate`.
const FakeAs = struct {
    base: u64,
    mem: []align(page) u8,
    fn translate(f: *FakeAs, va: u64, len: u64) ?[]u8 {
        if (va < f.base) return null;
        const off = va - f.base;
        if (off > f.mem.len or len > f.mem.len - off) return null;
        return f.mem[@intCast(off)..][0..@intCast(len)];
    }
};

/// Builds an Mm holding a single chunk that maps `mem` at `va`, with the
/// one reference a live chunk holds. The engine is never used: these
/// tests drive `pin`/`unpin`/`dropRef` without allocating or freeing
/// pages through it.
fn pinFixture(m: *Mm, fake: *FakeAs, chunk: *Chunk, pages: *Pages, va: u64, mem: []align(page) u8) !void {
    fake.* = .{ .base = va, .mem = mem };
    m.* = .{
        .gpa = testing.allocator,
        .engine = undefined,
        .arch = .amd64,
        .as = engine.AddressSpace.initFake(fake, FakeAs.translate),
    };
    pages.* = .{ .mem = mem };
    chunk.* = .{ .pages = pages, .mem = mem };
    try m.chunks.put(testing.allocator, va / chunk_size, chunk);
}

test "pin holds a guest buffer's pages across a concurrent unmap" {
    const gpa = testing.allocator;
    const mem = try gpa.alignedAlloc(u8, .fromByteUnits(page), page);
    defer gpa.free(mem);
    @memset(mem, 0);
    const va: u64 = chunk_size; // chunk index 1, chunk-aligned.

    var fake: FakeAs = undefined;
    var m: Mm = undefined;
    var chunk: Chunk = undefined;
    var pages: Pages = undefined;
    try pinFixture(&m, &fake, &chunk, &pages, va, mem);
    defer m.chunks.deinit(gpa);
    defer m.doomed.deinit(gpa);

    // Pin the page, as io() does before a blocking read or write.
    var pinned = m.pin(va, page, false) orelse return error.PinFailed;
    try testing.expectEqual(mem.ptr, pinned.s.ptr);
    try testing.expectEqual(@as(usize, page), pinned.s.len);
    try testing.expectEqual(@as(u32, 2), pages.refs.load(.acquire));

    // Another thread unmaps the range, dropping the chunk's reference.
    // Without the pin this would free `mem`; with it the page survives and
    // isn't even scheduled to be freed.
    m.dropRef(&pages);
    try testing.expectEqual(@as(u32, 1), pages.refs.load(.acquire));
    try testing.expectEqual(@as(usize, 0), m.doomed.items.len);

    // The host slice is still ours: a kernel read or write into it is safe.
    @memset(pinned.s, 0xAB);

    // Releasing the pin drops its reference; only now are the pages doomed.
    // (unpin would free them through the engine; here the last reference
    // is dropped by hand so the stack-allocated Pages isn't destroyed.)
    try testing.expectEqual(@as(usize, 1), pinned.count());
    m.dropRef(&pages);
    try testing.expectEqual(@as(u32, 0), pages.refs.load(.acquire));
    try testing.expectEqual(@as(usize, 1), m.doomed.items.len);
    try testing.expectEqual(&pages, m.doomed.items[0]);
}

test "unpin releases its reference and frees nothing when the mapping stays" {
    const gpa = testing.allocator;
    const mem = try gpa.alignedAlloc(u8, .fromByteUnits(page), page);
    defer gpa.free(mem);
    @memset(mem, 0);
    const va: u64 = chunk_size;

    var fake: FakeAs = undefined;
    var m: Mm = undefined;
    var chunk: Chunk = undefined;
    var pages: Pages = undefined;
    try pinFixture(&m, &fake, &chunk, &pages, va, mem);
    defer m.chunks.deinit(gpa);
    defer m.doomed.deinit(gpa);

    var pinned = m.pin(va, page, false) orelse return error.PinFailed;
    try testing.expectEqual(@as(u32, 2), pages.refs.load(.acquire));

    // No unmap raced the I/O: unpin drops the pin's reference and the
    // chunk still maps the page, so nothing is freed.
    m.unpin(&pinned);
    try testing.expectEqual(@as(u32, 1), pages.refs.load(.acquire));
    try testing.expectEqual(@as(usize, 0), m.doomed.items.len);
    try testing.expectEqual(@as(usize, 0), pinned.count());
}

test "pin of a buffer in one mapped chunk allocates nothing" {
    const gpa = testing.allocator;
    const mem = try gpa.alignedAlloc(u8, .fromByteUnits(page), page);
    defer gpa.free(mem);
    @memset(mem, 0);
    const va: u64 = chunk_size;

    var fake: FakeAs = undefined;
    var m: Mm = undefined;
    var chunk: Chunk = undefined;
    var pages: Pages = undefined;
    try pinFixture(&m, &fake, &chunk, &pages, va, mem);
    defer m.chunks.deinit(gpa);
    defer m.doomed.deinit(gpa);
    try m.vmas.append(gpa, .{ .start = va, .end = va + page, .prot = .rw });
    defer m.vmas.deinit(gpa);

    // A system call's pin is taken on every read and write: it mustn't
    // allocate, so an allocator that fails every call is enough.
    var none: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    m.gpa = none.allocator();
    var pinned = m.pin(va + 8, 16, true) orelse return error.PinFailed;
    try testing.expectEqual(mem.ptr + 8, pinned.s.ptr);
    try testing.expectEqual(@as(usize, 16), pinned.s.len);
    try testing.expectEqual(@as(usize, 1), pinned.count());
    try testing.expectEqual(@as(u32, 2), pages.refs.load(.acquire));
    m.unpin(&pinned);
    try testing.expectEqual(@as(u32, 1), pages.refs.load(.acquire));
    try testing.expectEqual(@as(usize, 0), pinned.count());
    try testing.expectEqual(@as(usize, 0), none.allocations);
    m.gpa = gpa;
}

test "pin returns null for a buffer that isn't one contiguous mapped run" {
    const gpa = testing.allocator;
    const mem = try gpa.alignedAlloc(u8, .fromByteUnits(page), page);
    defer gpa.free(mem);
    @memset(mem, 0);
    const va: u64 = chunk_size;

    var fake: FakeAs = undefined;
    var m: Mm = undefined;
    var chunk: Chunk = undefined;
    var pages: Pages = undefined;
    try pinFixture(&m, &fake, &chunk, &pages, va, mem);
    defer m.chunks.deinit(gpa);
    defer m.doomed.deinit(gpa);

    // Past the one mapped page: not translatable, so no pin and no stray
    // reference left behind.
    try testing.expectEqual(@as(?Mm.Pinned, null), m.pin(va, 2 * page, false));
    try testing.expectEqual(@as(u32, 1), pages.refs.load(.acquire));
}

test "a lazy mapping's pages wholly past its file's end aren't live" {
    var dummy: Src = .{ .fill = undefined, .free = undefined };
    var v: Vma = .{ .start = 0x10000, .end = 0x14000, .prot = .{ .read = true }, .kind = .file, .offset = 0x2000, .src = &dummy };
    try testing.expectEqual(@as(u64, 0x14000), v.liveEnd());
    // The file ends 100 bytes into the mapping's second page: that page
    // keeps them, and the two after it are past the end.
    v.eof = 0x3000 + 100;
    try testing.expectEqual(@as(u64, 0x12000), v.liveEnd());
    v.eof = 0x3000;
    try testing.expectEqual(@as(u64, 0x11000), v.liveEnd());
    v.eof = 0x1000;
    try testing.expectEqual(@as(u64, 0x10000), v.liveEnd());
    v.eof = 0x9000;
    try testing.expectEqual(@as(u64, 0x14000), v.liveEnd());
    v.src = null;
    try testing.expectEqual(@as(u64, 0x14000), v.liveEnd());
}

test "maps joins a file mapping's pieces, and nothing else" {
    const a: Vma = .{ .start = 0x10000, .end = 0x12000, .prot = .{ .read = true, .exec = true }, .kind = .file, .name = .init("/bin/x"), .offset = 0x1000 };
    var b = a;
    b.start = 0x12000;
    b.end = 0x20000;
    b.offset = 0x3000;
    try testing.expect(Mm.joins(a, b));
    var c = b;
    c.offset = 0x4000;
    try testing.expect(!Mm.joins(a, c));
    c = b;
    c.prot.write = true;
    try testing.expect(!Mm.joins(a, c));
    c = b;
    c.name = .init("/bin/y");
    try testing.expect(!Mm.joins(a, c));
    c = b;
    c.kind = .anon;
    try testing.expect(!Mm.joins(a, c));
}

test "an unmap of part of a shared mapping pads the pages it frees in the chunks the mapping keeps" {
    const gpa = testing.allocator;
    var m: Mm = undefined;
    m.gpa = gpa;
    m.vmas = .empty;
    defer m.vmas.deinit(gpa);
    m.lock = .unlocked;
    // A shared file mapping over chunks 1 to 3, unmapped up to 0xb000
    // into chunk 2: the rest of chunk 2 is still the mapping's.
    const cs = chunk_size;
    const v: Vma = .{ .start = 2 * cs + 0xb000, .end = 4 * cs, .prot = .{ .read = true }, .kind = .file, .shared = true, .name = .init("/m.gguf") };
    try m.vmas.append(gpa, v);
    try m.padShared(cs, 2 * cs + 0xb000);
    // Chunk 1 is all free: nothing of the mapping is left in it.
    try testing.expect(m.isFree(cs, 2 * cs));
    // Chunk 2's freed pages are padded, so no mapping lands there.
    try testing.expect(!m.isFree(2 * cs, 2 * cs + 0xb000));
    try testing.expectEqual(@as(usize, 2), m.vmas.items.len);
    const pad = m.vmas.items[0];
    try testing.expect(pad.pad and pad.shared);
    try testing.expectEqual(2 * cs, pad.start);
    try testing.expectEqual(2 * cs + 0xb000, pad.end);
    try testing.expectEqual(@as(usize, 0), pad.name.slice().len);
    // A free range of a chunk's size is found below the mapping, not
    // ending in chunk 2.
    try testing.expectEqual(@as(?u64, cs), m.findFree(cs, 0, 4 * cs));
}

test "an unmap beside a shared page doesn't pad a chunk with private pages in it" {
    const gpa = testing.allocator;
    var m: Mm = undefined;
    m.gpa = gpa;
    m.vmas = .empty;
    defer m.vmas.deinit(gpa);
    m.lock = .unlocked;
    const cs = chunk_size;
    // exec.zig maps vvar's shared clock page beside the private vdso:
    // neither the chunk nor the pages freed before them are the shared
    // page's to pad.
    try m.vmas.append(gpa, .{ .start = 2 * cs + 0xb000, .end = 2 * cs + 0xc000, .prot = .{ .read = true }, .kind = .file, .shared = true, .name = .init("[vvar]") });
    try m.vmas.append(gpa, .{ .start = 2 * cs + 0xc000, .end = 2 * cs + 0xd000, .prot = .{ .read = true, .exec = true }, .kind = .vdso });
    try m.padShared(2 * cs, 2 * cs + 0xb000);
    try testing.expect(m.isFree(2 * cs, 2 * cs + 0xb000));
}

test "a walk over a range finds its allocated chunks in order, one index at a time or by the chunks a huge range holds" {
    const gpa = testing.allocator;
    var m: Mm = undefined;
    m.gpa = gpa;
    m.chunks = .empty;
    defer m.chunks.deinit(gpa);
    var dummy: Chunk = undefined;
    for ([_]u64{ 3, 7, 1 << 30, 5 }) |ci| try m.chunks.put(gpa, ci, &dummy);
    // A small range: index by index.
    var w = m.walk(2 * chunk_size, 8 * chunk_size);
    defer w.deinit();
    try testing.expect(w.list == null);
    try testing.expectEqual(@as(?u64, 3), w.next());
    try testing.expectEqual(@as(?u64, 5), w.next());
    try testing.expectEqual(@as(?u64, 7), w.next());
    try testing.expectEqual(@as(?u64, null), w.next());
    // 64 TiB, a range end partway into a chunk: by the chunks, sorted.
    var h = m.walk(4 * chunk_size, (1 << 46) + 1);
    defer h.deinit();
    try testing.expect(h.list != null);
    try testing.expectEqual(@as(?u64, 5), h.next());
    try testing.expectEqual(@as(?u64, 7), h.next());
    try testing.expectEqual(@as(?u64, 1 << 30), h.next());
    try testing.expectEqual(@as(?u64, null), h.next());
}
