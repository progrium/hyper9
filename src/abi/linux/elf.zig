//! The ELF loader for the Linux ABI (design/epoch-0/linux-personality.md,
//! "The ELF loader"): static and dynamic ELF64 executables of the
//! machine's architecture, or ELF32 ones for i386 (design/epoch-0/linux-i386.md),
//! the Linux initial stack and auxv, and the vDSO's ELF image.
//!
//! `check` validates an image, and the interpreter's, before exec tears
//! down anything, so a failed execve returns to its caller.

const std = @import("std");
const engine = @import("../../engine.zig");
const mm = @import("mm.zig");

const page = engine.page_size;

pub const Error = error{
    /// Not an ELF file at all (exec tries other formats).
    NotElf,
    /// An ELF file h9 can't run: wrong class, endianness, architecture or
    /// type, or a bad header (ENOEXEC).
    BadElf,
    /// checkHead: the headers run past the head it was given.
    Short,
} || mm.Error;

const PT_LOAD = 1;
const PT_DYNAMIC = 2;
const PT_INTERP = 3;
const PT_PHDR = 6;
const PT_GNU_STACK = 0x6474e551;
const ET_EXEC = 2;
const ET_DYN = 3;
const EM_386 = 3;
const EM_X86_64 = 62;
const EM_AARCH64 = 183;

pub const Ehdr = extern struct {
    ident: [16]u8,
    type: u16,
    machine: u16,
    version: u32,
    entry: u64,
    phoff: u64,
    shoff: u64,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,
};

pub const Phdr = extern struct {
    type: u32,
    flags: u32,
    offset: u64,
    vaddr: u64,
    paddr: u64,
    filesz: u64,
    memsz: u64,
    @"align": u64,
};

/// ELF32's headers, which `check` widens to the ELF64 ones.
const Ehdr32 = extern struct {
    ident: [16]u8,
    type: u16,
    machine: u16,
    version: u32,
    entry: u32,
    phoff: u32,
    shoff: u32,
    flags: u32,
    ehsize: u16,
    phentsize: u16,
    phnum: u16,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,
};

const Phdr32 = extern struct {
    type: u32,
    offset: u32,
    vaddr: u32,
    paddr: u32,
    filesz: u32,
    memsz: u32,
    flags: u32,
    @"align": u32,
};

/// The most program headers an image may have.
const max_phdrs = 128;

pub fn isElf(bytes: []const u8) bool {
    return bytes.len >= 4 and std.mem.eql(u8, bytes[0..4], "\x7fELF");
}

/// The architecture an ELF binary is for, or null if it isn't one h9
/// runs (design/0018: arm64 and amd64; design/epoch-0/linux-i386.md: i386).
pub fn machineArch(bytes: []const u8) ?engine.Arch {
    if (!isElf(bytes) or bytes.len < @sizeOf(Ehdr32)) return null;
    return switch (std.mem.readInt(u16, bytes[18..20], .little)) {
        EM_AARCH64 => if (bytes[4] == 2) .arm64 else null,
        EM_X86_64 => if (bytes[4] == 2) .amd64 else null,
        EM_386 => if (bytes[4] == 1) .i386 else null,
        else => null,
    };
}

/// A validated image: its header and program headers, copied out.
pub const Image = struct {
    /// The file, or its head (checkHead), with the rest from the Src
    /// elf.load is given.
    bytes: []const u8,
    /// The file's size.
    size: u64,
    /// The header, widened to ELF64's for an ELF32 image.
    ehdr: Ehdr,
    /// The program headers, widened too; `phdrs` gives them.
    phbuf: [max_phdrs]Phdr = undefined,
    /// PT_INTERP's path, without the NUL.
    interp: ?[]const u8 = null,
    /// The span of its PT_LOAD segments, page-aligned, before the bias.
    lo: u64,
    hi: u64,
    exec_stack: bool = false,

    pub fn phdrs(img: *const Image) []const Phdr {
        return img.phbuf[0..img.ehdr.phnum];
    }
};

/// The ELF header in ELF64's form, from either class.
fn readEhdr(bytes: []const u8, class64: bool) error{BadElf}!Ehdr {
    if (class64) {
        if (bytes.len < @sizeOf(Ehdr)) return error.BadElf;
        return std.mem.bytesToValue(Ehdr, bytes[0..@sizeOf(Ehdr)]);
    }
    if (bytes.len < @sizeOf(Ehdr32)) return error.BadElf;
    const e = std.mem.bytesToValue(Ehdr32, bytes[0..@sizeOf(Ehdr32)]);
    return .{
        .ident = e.ident,
        .type = e.type,
        .machine = e.machine,
        .version = e.version,
        .entry = e.entry,
        .phoff = e.phoff,
        .shoff = e.shoff,
        .flags = e.flags,
        .ehsize = e.ehsize,
        .phentsize = e.phentsize,
        .phnum = e.phnum,
        .shentsize = e.shentsize,
        .shnum = e.shnum,
        .shstrndx = e.shstrndx,
    };
}

fn readPhdr(b: []const u8, class64: bool) Phdr {
    if (class64) return std.mem.bytesToValue(Phdr, b[0..@sizeOf(Phdr)]);
    const p = std.mem.bytesToValue(Phdr32, b[0..@sizeOf(Phdr32)]);
    return .{ .type = p.type, .flags = p.flags, .offset = p.offset, .vaddr = p.vaddr, .paddr = p.paddr, .filesz = p.filesz, .memsz = p.memsz, .@"align" = p.@"align" };
}

/// Validates an executable or shared object for `arch`: ELF64 for arm64
/// and amd64, ELF32 for i386.
pub fn check(bytes: []const u8, arch: engine.Arch) Error!Image {
    return checkHead(bytes, bytes.len, arch) catch |err| switch (err) {
        error.Short => error.BadElf,
        else => err,
    };
}

/// check, from the first bytes of a file of `size` bytes: Short when its
/// program headers or PT_INTERP aren't in them. elf.load then needs the
/// file as its Src for the rest.
pub fn checkHead(bytes: []const u8, size: u64, arch: engine.Arch) Error!Image {
    if (!isElf(bytes)) return error.NotElf;
    const class64 = arch != .i386;
    if (bytes.len < 6 or bytes[4] != @as(u8, if (class64) 2 else 1) or bytes[5] != 1) return error.BadElf; // ELFCLASS64 or 32, little-endian
    const eh = try readEhdr(bytes, class64);
    const machine: u16 = switch (arch) {
        .arm64 => EM_AARCH64,
        .amd64 => EM_X86_64,
        .i386 => EM_386,
    };
    if (eh.machine != machine) return error.BadElf;
    if (eh.type != ET_EXEC and eh.type != ET_DYN) return error.BadElf;
    const phent: u64 = if (class64) @sizeOf(Phdr) else @sizeOf(Phdr32);
    if (eh.phentsize != phent or eh.phnum == 0 or eh.phnum > max_phdrs) return error.BadElf;
    const ph_end = std.math.add(u64, eh.phoff, @as(u64, eh.phnum) * phent) catch return error.BadElf;
    if (ph_end > size) return error.BadElf;
    if (ph_end > bytes.len) return error.Short;
    const lay: mm.Layout = .of(arch);
    var img: Image = .{ .bytes = bytes, .size = size, .ehdr = eh, .lo = std.math.maxInt(u64), .hi = 0 };
    for (img.phbuf[0..eh.phnum], 0..) |*ph, i| ph.* = readPhdr(bytes[@intCast(eh.phoff + i * phent)..], class64);
    for (img.phdrs()) |ph| switch (ph.type) {
        PT_LOAD => {
            if (ph.filesz > ph.memsz) return error.BadElf;
            const fend = std.math.add(u64, ph.offset, ph.filesz) catch return error.BadElf;
            if (fend > size) return error.BadElf;
            if (ph.vaddr % page != ph.offset % page) return error.BadElf;
            const vend = std.math.add(u64, ph.vaddr, ph.memsz) catch return error.BadElf;
            if (vend > lay.user_top) return error.BadElf;
            img.lo = @min(img.lo, ph.vaddr - ph.vaddr % page);
            img.hi = @max(img.hi, std.mem.alignForward(u64, vend, page));
        },
        PT_INTERP => {
            const end = std.math.add(u64, ph.offset, ph.filesz) catch return error.BadElf;
            if (end > size or ph.filesz < 2) return error.BadElf;
            if (end > bytes.len) return error.Short;
            const s = bytes[@intCast(ph.offset)..@intCast(end)];
            img.interp = std.mem.sliceTo(s, 0);
            if (img.interp.?.len == 0) return error.BadElf;
        },
        PT_GNU_STACK => img.exec_stack = ph.flags & 1 != 0,
        else => {},
    };
    if (img.hi == 0) return error.BadElf;
    if (eh.type == ET_EXEC and img.lo < mm.min_addr) return error.BadElf;
    if (img.hi - img.lo > lay.mmap_base / 2) return error.BadElf;
    return img;
}

/// Where an image was loaded.
pub const Loaded = struct {
    /// Added to the image's addresses (0 for ET_EXEC).
    bias: u64,
    entry: u64,
    /// The program headers' address in memory, for AT_PHDR.
    phdr: u64,
    end: u64,
};

/// Maps `img`'s segments into `m`. A PIE goes at `base`, or for the
/// interpreter (base null) wherever mmap would put it.
///
/// With `src`, the image's file, each segment's whole file pages are
/// filled from it as the program touches them (`mm.Vma.src`), as Linux
/// maps them, rather than copied in now. A large executable runs a small
/// part of its pages, and every page copied counts against --memory: a
/// Bun program such as Claude Code (370 MB) that execs itself again ran
/// the machine out of guest memory. Pages that can't come from the file
/// alone are still copied: a page two segments share, and a segment's
/// last file page, whose bytes past p_filesz are the bss and read as
/// zero. Without `src` every segment is copied.
pub fn load(m: *mm.Mm, img: *const Image, base: ?u64, name: []const u8, src: ?*mm.Src) Error!Loaded {
    const span = img.hi - img.lo;
    const bias: u64 = if (img.ehdr.type == ET_EXEC) 0 else blk: {
        const at = base orelse (mm.findFree(m, span) orelse return error.NoSpace);
        break :blk at - img.lo;
    };
    var phdr: u64 = 0;
    var prev_end: u64 = 0;
    const phsize = @as(u64, img.ehdr.phnum) * img.ehdr.phentsize;
    for (img.phdrs(), 0..) |ph, i| {
        if (ph.type == PT_PHDR) phdr = bias + ph.vaddr;
        if (ph.type != PT_LOAD or ph.memsz == 0) continue;
        const prot: mm.Prot = .{ .read = ph.flags & 4 != 0, .write = ph.flags & 2 != 0, .exec = ph.flags & 1 != 0 };
        const seg_start = bias + ph.vaddr - ph.vaddr % page;
        var start = seg_start;
        const end = std.mem.alignForward(u64, bias + ph.vaddr + ph.memsz, page);
        // Segments that share a page: the page takes both permissions.
        if (start < prev_end) {
            if (m.find(start)) |v| {
                const both: mm.Prot = .{ .read = v.prot.read or prot.read, .write = v.prot.write or prot.write, .exec = v.prot.exec or prot.exec };
                try m.protect(start, prev_end, both);
            }
            start = prev_end;
        }
        // [lazy_lo, lazy_hi): the whole file pages filled from `src`.
        const file_end = bias + ph.vaddr + ph.filesz;
        var lazy_lo = start;
        var lazy_hi = start;
        if (src != null and ph.filesz > 0) {
            lazy_hi = @max(start, @min(end, file_end - file_end % page));
            if (lazy_lo < lazy_hi and sharesPage(img, bias, i, lazy_lo)) lazy_lo += page;
            if (lazy_lo < lazy_hi and sharesPage(img, bias, i, lazy_hi - page)) lazy_hi -= page;
            if (lazy_lo >= lazy_hi) {
                lazy_lo = start;
                lazy_hi = start;
            }
        }
        const v: mm.Vma = .{ .start = start, .end = end, .prot = prot, .kind = .file, .name = .init(name) };
        const offset = ph.offset - ph.offset % page;
        // The copied head, the lazy middle, and the copied tail, each its
        // own VMA, since only the middle reads from the file.
        const parts = [_]struct { lo: u64, hi: u64, lazy: bool }{
            .{ .lo = start, .hi = lazy_lo, .lazy = false },
            .{ .lo = lazy_lo, .hi = lazy_hi, .lazy = true },
            .{ .lo = lazy_hi, .hi = end, .lazy = false },
        };
        for (parts) |pt| {
            if (pt.lo >= pt.hi) continue;
            var w = v;
            w.start = pt.lo;
            w.end = pt.hi;
            w.offset = offset + (pt.lo - seg_start);
            if (pt.lazy) w.src = src;
            try m.insert(w);
        }
        prev_end = @max(prev_end, end);
        // The file bytes outside the lazy part: before it (in a page the
        // previous segment shares) and after it.
        if (ph.filesz > 0) {
            const seg_va = bias + ph.vaddr;
            if (lazy_lo == lazy_hi) {
                try copyIn(m, img, src, seg_va, ph.offset, ph.filesz);
            } else {
                if (seg_va < lazy_lo) try copyIn(m, img, src, seg_va, ph.offset, lazy_lo - seg_va);
                if (lazy_hi < file_end) try copyIn(m, img, src, lazy_hi, ph.offset + (lazy_hi - seg_va), file_end - lazy_hi);
            }
        }
        // The file's tail of the last page (the start of the bss) may
        // hold bytes past filesz in a page that's zero already.
        if (phdr == 0 and ph.offset <= img.ehdr.phoff and img.ehdr.phoff + phsize <= ph.offset + ph.filesz) {
            phdr = bias + ph.vaddr + (img.ehdr.phoff - ph.offset);
        }
    }
    return .{ .bias = bias, .entry = bias + img.ehdr.entry, .phdr = phdr, .end = bias + img.hi };
}

/// Writes the file's `len` bytes at `off` to `va`: from img.bytes where
/// they hold them, else read through `src` (an image from checkHead).
fn copyIn(m: *mm.Mm, img: *const Image, src: ?*mm.Src, va: u64, off: u64, len: u64) Error!void {
    if (off + len <= img.bytes.len) return m.hostWrite(va, img.bytes[@intCast(off)..][0..@intCast(len)]);
    const s = src orelse return error.BadElf;
    var buf: [page]u8 = undefined;
    var done: u64 = 0;
    while (done < len) {
        const n: usize = @intCast(@min(len - done, buf.len));
        if (s.fill(s, buf[0..n], off + done) != n) return error.BadElf;
        try m.hostWrite(va + done, buf[0..n]);
        done += n;
    }
}

/// Whether the page at `va` holds part of a PT_LOAD segment other than
/// `img`'s program header `which`.
fn sharesPage(img: *const Image, bias: u64, which: usize, va: u64) bool {
    for (img.phdrs(), 0..) |ph, i| {
        if (i == which or ph.type != PT_LOAD or ph.memsz == 0) continue;
        const lo = bias + ph.vaddr - ph.vaddr % page;
        const hi = std.mem.alignForward(u64, bias + ph.vaddr + ph.memsz, page);
        if (va + page > lo and va < hi) return true;
    }
    return false;
}

// auxv keys.
const AT_NULL = 0;
const AT_PHDR = 3;
const AT_PHENT = 4;
const AT_PHNUM = 5;
const AT_PAGESZ = 6;
const AT_BASE = 7;
const AT_FLAGS = 8;
const AT_ENTRY = 9;
const AT_UID = 11;
const AT_EUID = 12;
const AT_GID = 13;
const AT_EGID = 14;
const AT_PLATFORM = 15;
const AT_HWCAP = 16;
const AT_CLKTCK = 17;
const AT_SECURE = 23;
const AT_RANDOM = 25;
const AT_HWCAP2 = 26;
const AT_EXECFN = 31;
const AT_SYSINFO_EHDR = 33;

pub const StackInfo = struct {
    exe: Loaded,
    phnum: u64,
    /// The size of a program header: AT_PHENT.
    phent: u64,
    interp_base: u64,
    vdso: u64,
    hwcap: u64,
    hwcap2: u64,
    random: [16]u8,
    execfn: []const u8,
    arch: engine.Arch,
};

/// Builds the initial stack at the top of the stack VMA and returns SP.
/// Its words are the architecture's: 8 bytes, or 4 on i386.
pub fn buildStack(m: *mm.Mm, argv: []const []const u8, envp: []const []const u8, info: StackInfo) Error!u64 {
    const platform = switch (info.arch) {
        .arm64 => "aarch64",
        .amd64 => "x86_64",
        .i386 => "i686",
    };
    const ws: usize = @intCast(info.arch.wordSize());
    // Strings, from the top down: execfn, envp, argv, platform, random.
    var size: u64 = info.execfn.len + 1 + platform.len + 1 + 16;
    for (argv) |a| size += a.len + 1;
    for (envp) |e| size += e.len + 1;
    const nauxv = 20;
    const words = 1 + argv.len + 1 + envp.len + 1 + 2 * nauxv;
    const total = std.mem.alignForward(u64, size, 16) + words * ws + 16;
    if (total > mm.layout(m).stack_size / 4) return error.NoSpace;

    const top = mm.layout(m).stack_top;
    var buf = try m.gpa.alloc(u8, @intCast(std.mem.alignForward(u64, total, page)));
    defer m.gpa.free(buf);
    @memset(buf, 0);
    const base = top - buf.len;
    var at = buf.len;
    const put = struct {
        fn s(b: []u8, pos: *usize, str: []const u8) u64 {
            pos.* -= str.len + 1;
            @memcpy(b[pos.*..][0..str.len], str);
            b[pos.* + str.len] = 0;
            return pos.*;
        }
    };
    const execfn = base + put.s(buf, &at, info.execfn);
    var env_ptrs = try m.gpa.alloc(u64, envp.len);
    defer m.gpa.free(env_ptrs);
    var i = envp.len;
    while (i > 0) {
        i -= 1;
        env_ptrs[i] = base + put.s(buf, &at, envp[i]);
    }
    var arg_ptrs = try m.gpa.alloc(u64, argv.len);
    defer m.gpa.free(arg_ptrs);
    i = argv.len;
    while (i > 0) {
        i -= 1;
        arg_ptrs[i] = base + put.s(buf, &at, argv[i]);
    }
    const plat = base + put.s(buf, &at, platform);
    at -= 16;
    @memcpy(buf[at..][0..16], &info.random);
    const random = base + at;
    at &= ~@as(usize, 15);

    var auxv: [nauxv * 2]u64 = undefined;
    var n: usize = 0;
    const av = struct {
        fn add(a: []u64, k: *usize, key: u64, val: u64) void {
            a[k.*] = key;
            a[k.* + 1] = val;
            k.* += 2;
        }
    };
    av.add(&auxv, &n, AT_PHDR, info.exe.phdr);
    av.add(&auxv, &n, AT_PHENT, info.phent);
    av.add(&auxv, &n, AT_PHNUM, info.phnum);
    av.add(&auxv, &n, AT_PAGESZ, page);
    av.add(&auxv, &n, AT_BASE, info.interp_base);
    av.add(&auxv, &n, AT_FLAGS, 0);
    av.add(&auxv, &n, AT_ENTRY, info.exe.entry);
    av.add(&auxv, &n, AT_UID, 0);
    av.add(&auxv, &n, AT_EUID, 0);
    av.add(&auxv, &n, AT_GID, 0);
    av.add(&auxv, &n, AT_EGID, 0);
    av.add(&auxv, &n, AT_HWCAP, info.hwcap);
    av.add(&auxv, &n, AT_HWCAP2, info.hwcap2);
    av.add(&auxv, &n, AT_CLKTCK, 100);
    av.add(&auxv, &n, AT_SECURE, 0);
    av.add(&auxv, &n, AT_RANDOM, random);
    av.add(&auxv, &n, AT_PLATFORM, plat);
    av.add(&auxv, &n, AT_EXECFN, execfn);
    if (info.vdso != 0) av.add(&auxv, &n, AT_SYSINFO_EHDR, info.vdso);
    av.add(&auxv, &n, AT_NULL, 0);

    const nwords = 1 + argv.len + 1 + envp.len + 1 + n;
    at -= nwords * ws;
    at &= ~@as(usize, 15);
    const sp_off = at;
    var w = sp_off;
    const wr = struct {
        fn word(b: []u8, pos: *usize, size_: usize, v: u64) void {
            if (size_ == 4) std.mem.writeInt(u32, b[pos.*..][0..4], @truncate(v), .little) else std.mem.writeInt(u64, b[pos.*..][0..8], v, .little);
            pos.* += size_;
        }
    };
    wr.word(buf, &w, ws, argv.len);
    for (arg_ptrs) |p| wr.word(buf, &w, ws, p);
    wr.word(buf, &w, ws, 0);
    for (env_ptrs) |p| wr.word(buf, &w, ws, p);
    wr.word(buf, &w, ws, 0);
    for (auxv[0..n]) |v| wr.word(buf, &w, ws, v);

    try m.hostWrite(base, buf);
    return base + sp_off;
}

/// The arm64 vDSO image: one page holding a minimal ELF shared object
/// whose only symbol is `__kernel_rt_sigreturn`, the return address of
/// signal handlers installed without SA_RESTORER. It exports no clock, so
/// libc and Go make real syscalls for time.
pub const vdso_sigreturn_off = 0x300;

pub fn vdsoImage() [page]u8 {
    // mov x8, #139 (rt_sigreturn); svc #0
    const code = [_]u8{ 0x68, 0x11, 0x80, 0xd2, 0x01, 0x00, 0x00, 0xd4 };
    return vdsoBuild(EM_AARCH64, "LINUX_2.6.39", &.{
        .{ .name = "__kernel_rt_sigreturn", .off = vdso_sigreturn_off, .size = 8 },
    }, vdso_sigreturn_off, &code);
}

pub const VdsoSym = struct { name: []const u8, off: u64, size: u64 };

/// A vDSO image: one page holding a minimal ELF shared object, `syms` its
/// functions, all of version `version`, in `code`, which goes at
/// `code_off`. Its tables go below `code_off`.
pub fn vdsoBuild(machine: u16, comptime version: []const u8, comptime syms: []const VdsoSym, code_off: usize, code: []const u8) [page]u8 {
    var b: [page]u8 = @splat(0);
    const nsym = syms.len + 1; // symbol 0 is null
    const strtab = comptime blk: {
        var t: []const u8 = "\x00";
        for (syms) |s| t = t ++ s.name ++ "\x00";
        break :blk t ++ version ++ "\x00linux-vdso.so.1\x00";
    };
    const name_ver = strtab.len - version.len - 1 - "linux-vdso.so.1".len - 1;
    const name_base = strtab.len - "linux-vdso.so.1".len - 1;
    const ndyn = 9;
    const hash_off = @sizeOf(Ehdr) + 2 * @sizeOf(Phdr);
    const versym_off = std.mem.alignForward(usize, hash_off + 4 * (3 + nsym), 8);
    const sym_off = std.mem.alignForward(usize, versym_off + 2 * nsym, 8);
    const verdef_off = sym_off + 24 * nsym;
    const str_off = verdef_off + 2 * 28;
    const dyn_off = std.mem.alignForward(usize, str_off + strtab.len, 8);
    std.debug.assert(dyn_off + ndyn * 16 <= code_off and code_off + code.len <= page);
    var eh: Ehdr = .{
        .ident = .{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
        .type = ET_DYN,
        .machine = machine,
        .version = 1,
        .entry = 0,
        .phoff = @sizeOf(Ehdr),
        .shoff = 0,
        .flags = 0,
        .ehsize = @sizeOf(Ehdr),
        .phentsize = @sizeOf(Phdr),
        .phnum = 2,
        .shentsize = 0,
        .shnum = 0,
        .shstrndx = 0,
    };
    @memcpy(b[0..@sizeOf(Ehdr)], std.mem.asBytes(&eh));
    const phs = [2]Phdr{
        .{ .type = PT_LOAD, .flags = 5, .offset = 0, .vaddr = 0, .paddr = 0, .filesz = page, .memsz = page, .@"align" = page },
        .{ .type = PT_DYNAMIC, .flags = 4, .offset = dyn_off, .vaddr = dyn_off, .paddr = dyn_off, .filesz = ndyn * 16, .memsz = ndyn * 16, .@"align" = 8 },
    };
    @memcpy(b[@sizeOf(Ehdr)..][0 .. 2 * @sizeOf(Phdr)], std.mem.sliceAsBytes(&phs));
    // DT_HASH: one bucket holding the last symbol, each symbol's chain
    // the one before it, down to 0.
    const w32 = struct {
        fn f(buf: []u8, at: usize, v: u32) void {
            std.mem.writeInt(u32, buf[at..][0..4], v, .little);
        }
    }.f;
    w32(&b, hash_off, 1);
    w32(&b, hash_off + 4, nsym);
    w32(&b, hash_off + 8, nsym - 1);
    for (0..nsym) |i| w32(&b, hash_off + 12 + 4 * i, if (i == 0) 0 else @intCast(i - 1));
    // Elf64_Sym: name u32, info u8, other u8, shndx u16, value u64, size u64.
    var name_at: u32 = 1;
    inline for (syms, 1..) |s, i| {
        const sym = sym_off + 24 * i;
        w32(&b, sym, name_at);
        name_at += s.name.len + 1;
        b[sym + 4] = 0x12; // STB_GLOBAL, STT_FUNC
        std.mem.writeInt(u16, b[sym + 6 ..][0..2], 1, .little);
        std.mem.writeInt(u64, b[sym + 8 ..][0..8], s.off, .little);
        std.mem.writeInt(u64, b[sym + 16 ..][0..8], s.size, .little);
        // Symbol versions, as Linux's vDSO has them: Go's lookup expects
        // a version definition (and faults without one). Each symbol is
        // `version`, index 2; index 1 is the object's base.
        std.mem.writeInt(u16, b[versym_off + 2 * i ..][0..2], 2, .little);
    }
    @memcpy(b[str_off..][0..strtab.len], strtab);
    // Elf64_Verdef: version, flags, ndx, cnt u16; hash, aux, next u32;
    // then its Elf64_Verdaux: name, next u32.
    for ([_]struct { flags: u16, ndx: u16, name: u32, next: u32 }{
        .{ .flags = 1, .ndx = 1, .name = name_base, .next = 28 },
        .{ .flags = 0, .ndx = 2, .name = name_ver, .next = 0 },
    }, 0..) |d, i| {
        const o = verdef_off + 28 * i;
        std.mem.writeInt(u16, b[o..][0..2], 1, .little);
        std.mem.writeInt(u16, b[o + 2 ..][0..2], d.flags, .little);
        std.mem.writeInt(u16, b[o + 4 ..][0..2], d.ndx, .little);
        std.mem.writeInt(u16, b[o + 6 ..][0..2], 1, .little);
        w32(&b, o + 8, elfHash(std.mem.sliceTo(strtab[d.name..], 0)));
        w32(&b, o + 12, 20);
        w32(&b, o + 16, d.next);
        w32(&b, o + 20, d.name);
    }
    const DT_HASH = 4;
    const DT_STRTAB = 5;
    const DT_SYMTAB = 6;
    const DT_STRSZ = 10;
    const DT_SYMENT = 11;
    const DT_VERSYM = 0x6ffffff0;
    const DT_VERDEF = 0x6ffffffc;
    const DT_VERDEFNUM = 0x6ffffffd;
    for ([ndyn][2]u64{
        .{ DT_HASH, hash_off },     .{ DT_STRTAB, str_off }, .{ DT_SYMTAB, sym_off },
        .{ DT_STRSZ, strtab.len },  .{ DT_SYMENT, 24 },      .{ DT_VERSYM, versym_off },
        .{ DT_VERDEF, verdef_off }, .{ DT_VERDEFNUM, 2 },    .{ 0, 0 },
    }, 0..) |d, i| {
        std.mem.writeInt(u64, b[dyn_off + 16 * i ..][0..8], d[0], .little);
        std.mem.writeInt(u64, b[dyn_off + 16 * i + 8 ..][0..8], d[1], .little);
    }
    @memcpy(b[code_off..][0..code.len], code);
    return b;
}

/// The SysV ELF hash of a name, as symbol version definitions carry.
fn elfHash(name: []const u8) u32 {
    var h: u32 = 0;
    for (name) |ch| {
        h = (h << 4) +% ch;
        const g = h & 0xf0000000;
        if (g != 0) h ^= g >> 24;
        h &= ~g;
    }
    return h;
}

test "elf hash of the vDSO version" {
    // Go's vdso_linux_arm64.go has this one.
    try std.testing.expectEqual(@as(u32, 0x75fcb89), elfHash("LINUX_2.6.39"));
}

test "vdso has its symbol" {
    const v = vdsoImage();
    try std.testing.expect(isElf(&v));
    try std.testing.expectEqual(@as(u32, 0xd2801168), std.mem.readInt(u32, v[vdso_sigreturn_off..][0..4], .little));
}
