//! arm64 CPU features as Linux names them to programs: its AT_HWCAP and
//! AT_HWCAP2 bits (arch/arm64/include/uapi/asm/hwcap.h), the ID register
//! fields that say the same (its arm64_elf_hwcaps, in
//! arch/arm64/kernel/cpufeature.c), and /proc/cpuinfo's names for them.
//!
//! The hardware engines tell Linux programs the host CPU's features
//! (engine.Engine.hwcaps): glibc and musl's atomics, OpenSSL, zstd, Go's
//! runtime, V8, and the JVM read AT_HWCAP once and take a slow path for
//! every feature it leaves out. `features` lists only those a guest can
//! use at EL0 under h9 as it sets up the vCPU: it leaves out the ones that
//! need the kernel's help (SVE, SME, and FPMR state; pointer
//! authentication keys; MTE tags; BTI pages; GCS), that trap or need
//! enabling where h9 doesn't (WFET and WFIT, the MOPS memory
//! instructions), that are the kernel's own (the event stream), or that
//! a hypervisor may hide from its guests (ECV). That's an allowlist, so a
//! feature Linux adds later stays hidden until it's added here.

const std = @import("std");
const builtin = @import("builtin");

/// A program's AT_HWCAP and AT_HWCAP2.
pub const Hwcaps = struct {
    hwcap: u64 = 0,
    hwcap2: u64 = 0,

    pub fn has(h: Hwcaps, f: Feature) bool {
        return h.word(f.word) & f.mask() != 0;
    }

    pub fn with(h: Hwcaps, f: Feature) Hwcaps {
        var r = h;
        if (f.word == 0) r.hwcap |= f.mask() else r.hwcap2 |= f.mask();
        return r;
    }

    pub fn both(a: Hwcaps, b: Hwcaps) Hwcaps {
        return .{ .hwcap = a.hwcap & b.hwcap, .hwcap2 = a.hwcap2 & b.hwcap2 };
    }

    pub fn either(a: Hwcaps, b: Hwcaps) Hwcaps {
        return .{ .hwcap = a.hwcap | b.hwcap, .hwcap2 = a.hwcap2 | b.hwcap2 };
    }

    fn word(h: Hwcaps, w: u1) u64 {
        return if (w == 0) h.hwcap else h.hwcap2;
    }
};

/// The ID registers EL0 may read (Linux's emulate_mrs) that say what
/// `features` do: op0 3, op1 0, CRn 0, and these CRm and op2.
pub const Reg = enum(u8) {
    pfr0 = 4 << 3 | 0,
    pfr1 = 4 << 3 | 1,
    isar0 = 6 << 3 | 0,
    isar1 = 6 << 3 | 1,
    isar2 = 6 << 3 | 2,
    mmfr1 = 7 << 3 | 1,
    mmfr2 = 7 << 3 | 2,
    /// HWCAP_CPUID's, which says only that EL0 reads of the rest work.
    none = 0xff,

    pub fn of(crm: u4, op2: u3) ?Reg {
        return std.enums.fromInt(Reg, @as(u8, crm) << 3 | op2);
    }
};

pub const Feature = struct {
    /// /proc/cpuinfo's name.
    name: []const u8,
    /// AT_HWCAP (0) or AT_HWCAP2 (1), and the bit.
    word: u1,
    bit: u6,
    /// The 4-bit field of `reg` at `shift` that is at least `min` when
    /// the CPU has it. FP's and AdvSIMD's are signed: 0 is there, and
    /// 0xf is not.
    reg: Reg,
    shift: u6 = 0,
    min: u4 = 1,
    signed: bool = false,

    pub fn mask(f: Feature) u64 {
        return @as(u64, 1) << f.bit;
    }

    /// Whether the ID register value `v` (of `f.reg`) says the CPU has it.
    pub fn in(f: Feature, v: u64) bool {
        const field: u4 = @truncate(v >> f.shift);
        if (f.signed) return @as(i4, @bitCast(field)) >= @as(i4, @bitCast(f.min));
        return field >= f.min;
    }
};

fn h1(name: []const u8, bit: u6, reg: Reg, shift: u6, min: u4) Feature {
    return .{ .name = name, .word = 0, .bit = bit, .reg = reg, .shift = shift, .min = min };
}

fn h2(name: []const u8, bit: u6, reg: Reg, shift: u6, min: u4) Feature {
    return .{ .name = name, .word = 1, .bit = bit, .reg = reg, .shift = shift, .min = min };
}

/// The features h9 may tell a program about, in /proc/cpuinfo's order
/// (AT_HWCAP's bits, then AT_HWCAP2's).
pub const features = [_]Feature{
    .{ .name = "fp", .word = 0, .bit = 0, .reg = .pfr0, .shift = 16, .min = 0, .signed = true },
    .{ .name = "asimd", .word = 0, .bit = 1, .reg = .pfr0, .shift = 20, .min = 0, .signed = true },
    h1("aes", 3, .isar0, 4, 1),
    h1("pmull", 4, .isar0, 4, 2),
    h1("sha1", 5, .isar0, 8, 1),
    h1("sha2", 6, .isar0, 12, 1),
    h1("crc32", 7, .isar0, 16, 1),
    h1("atomics", 8, .isar0, 20, 2),
    .{ .name = "fphp", .word = 0, .bit = 9, .reg = .pfr0, .shift = 16, .min = 1, .signed = true },
    .{ .name = "asimdhp", .word = 0, .bit = 10, .reg = .pfr0, .shift = 20, .min = 1, .signed = true },
    .{ .name = "cpuid", .word = 0, .bit = 11, .reg = .none },
    h1("asimdrdm", 12, .isar0, 28, 1),
    h1("jscvt", 13, .isar1, 12, 1),
    h1("fcma", 14, .isar1, 16, 1),
    h1("lrcpc", 15, .isar1, 20, 1),
    h1("dcpop", 16, .isar1, 0, 1),
    h1("sha3", 17, .isar0, 32, 1),
    h1("sm3", 18, .isar0, 36, 1),
    h1("sm4", 19, .isar0, 40, 1),
    h1("asimddp", 20, .isar0, 44, 1),
    h1("sha512", 21, .isar0, 12, 2),
    h1("asimdfhm", 23, .isar0, 48, 1),
    h1("dit", 24, .pfr0, 48, 1),
    h1("uscat", 25, .mmfr2, 32, 1),
    h1("ilrcpc", 26, .isar1, 20, 2),
    h1("flagm", 27, .isar0, 52, 1),
    h1("ssbs", 28, .pfr1, 4, 2),
    h1("sb", 29, .isar1, 36, 1),
    h2("dcpodp", 0, .isar1, 0, 2),
    h2("flagm2", 7, .isar0, 52, 2),
    h2("frint", 8, .isar1, 32, 1),
    h2("i8mm", 13, .isar1, 52, 1),
    h2("bf16", 14, .isar1, 44, 1),
    h2("dgh", 15, .isar1, 48, 1),
    h2("rng", 16, .isar0, 60, 1),
    h2("afp", 20, .mmfr1, 44, 1),
    h2("rpres", 21, .isar2, 4, 1),
    h2("ebf16", 32, .isar1, 44, 2),
    h2("cssc", 34, .isar2, 52, 1),
    h2("rprfm", 35, .isar2, 48, 1),
    h2("hbc", 44, .isar2, 20, 1),
    h2("lrcpc3", 46, .isar1, 20, 3),
    h2("lse128", 47, .isar0, 20, 3),
};

pub fn get(comptime name: []const u8) Feature {
    @setEvalBranchQuota(10_000);
    inline for (features) |f| if (comptime std.mem.eql(u8, f.name, name)) return f;
    @compileError("no arm64 feature " ++ name);
}

/// Every feature in `features`: what a host's own AT_HWCAP is masked
/// with before a guest sees it.
pub const allowed: Hwcaps = blk: {
    var h: Hwcaps = .{};
    for (features) |f| h = h.with(f);
    break :blk h;
};

/// FP, Advanced SIMD, and CPUID: what every engine has (Armv8.0's
/// baseline, and h9's emulated ID registers).
pub const base: Hwcaps = Hwcaps.with(Hwcaps.with(Hwcaps.with(.{}, get("fp")), get("asimd")), get("cpuid"));

/// The ID register `r` as a program with `h` reads it: each field the
/// features in `h` name at its least value that says so, and 0 (Armv8.0,
/// or for FP and AdvSIMD, there without half precision) for the rest.
pub fn idReg(r: Reg, h: Hwcaps) u64 {
    var v: u64 = 0;
    for (features) |f| {
        if (f.reg != r or !h.has(f)) continue;
        // Every field starts at 0, which for FP and AdvSIMD is "there".
        const cur: u4 = @truncate(v >> f.shift);
        if (f.min > cur) v = (v & ~(@as(u64, 0xf) << f.shift)) | (@as(u64, f.min) << f.shift);
    }
    return v;
}

/// The features the ID registers `regs` say a CPU has, among
/// `features`: `regs` reads one, and returns null for one it can't read,
/// whose features are left out. HWCAP_CPUID is always in.
pub fn fromIdRegs(ctx: anytype, comptime regs: fn (@TypeOf(ctx), Reg) ?u64) Hwcaps {
    var h: Hwcaps = .{};
    for (features) |f| {
        if (f.reg == .none) {
            h = h.with(f);
            continue;
        }
        const v = regs(ctx, f.reg) orelse continue;
        if (f.in(v)) h = h.with(f);
    }
    return h;
}

/// The host's own features, as its kernel tells programs: on Linux its
/// AT_HWCAP and AT_HWCAP2, and on macOS its hw.optional sysctls, among
/// `features` either way. Only on an arm64 host; others have none.
pub fn host() Hwcaps {
    const S = struct {
        var once: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 known
        var value: Hwcaps = .{};
    };
    if (S.once.load(.acquire) == 1) return S.value;
    const h = detect().both(allowed);
    S.value = h;
    S.once.store(1, .release);
    return h;
}

fn detect() Hwcaps {
    if (builtin.cpu.arch != .aarch64) return .{};
    return switch (builtin.os.tag) {
        .linux => .{
            .hwcap = auxval(std.elf.AT.HWCAP),
            .hwcap2 = auxval(std.elf.AT.HWCAP2),
        },
        .macos => if (builtin.link_libc) darwin() else .{},
        else => .{},
    };
}

/// An auxv entry of this process. Where libc is linked (h9 itself),
/// libc's getauxval: std.os.linux's reads the auxv Zig's own _start
/// records, which libc's start doesn't, and is 0 for every entry then.
pub fn auxval(t: usize) usize {
    if (builtin.link_libc) return std.c.getauxval(t);
    return std.os.linux.getauxval(t);
}

/// macOS's names for each feature (any of them), as
/// "Determining Instruction Set Characteristics" lists them; the older
/// armv8_* names are the ones macOS 11 has.
const darwin_names = [_]struct { []const u8, []const [:0]const u8 }{
    .{ "fp", &.{"hw.optional.floatingpoint"} },
    .{ "asimd", &.{ "hw.optional.AdvSIMD", "hw.optional.arm.AdvSIMD", "hw.optional.neon" } },
    .{ "aes", &.{"hw.optional.arm.FEAT_AES"} },
    .{ "pmull", &.{"hw.optional.arm.FEAT_PMULL"} },
    .{ "sha1", &.{"hw.optional.arm.FEAT_SHA1"} },
    .{ "sha2", &.{"hw.optional.arm.FEAT_SHA256"} },
    .{ "crc32", &.{ "hw.optional.arm.FEAT_CRC32", "hw.optional.armv8_crc32" } },
    .{ "atomics", &.{ "hw.optional.arm.FEAT_LSE", "hw.optional.armv8_1_atomics" } },
    .{ "fphp", &.{ "hw.optional.arm.FEAT_FP16", "hw.optional.neon_fp16" } },
    .{ "asimdhp", &.{ "hw.optional.arm.FEAT_FP16", "hw.optional.neon_fp16" } },
    .{ "asimdrdm", &.{"hw.optional.arm.FEAT_RDM"} },
    .{ "jscvt", &.{"hw.optional.arm.FEAT_JSCVT"} },
    .{ "fcma", &.{ "hw.optional.arm.FEAT_FCMA", "hw.optional.armv8_3_compnum" } },
    .{ "lrcpc", &.{"hw.optional.arm.FEAT_LRCPC"} },
    .{ "dcpop", &.{"hw.optional.arm.FEAT_DPB"} },
    .{ "sha3", &.{ "hw.optional.arm.FEAT_SHA3", "hw.optional.armv8_2_sha3" } },
    .{ "asimddp", &.{"hw.optional.arm.FEAT_DotProd"} },
    .{ "sha512", &.{ "hw.optional.arm.FEAT_SHA512", "hw.optional.armv8_2_sha512" } },
    .{ "asimdfhm", &.{ "hw.optional.arm.FEAT_FHM", "hw.optional.armv8_2_fhm" } },
    .{ "dit", &.{"hw.optional.arm.FEAT_DIT"} },
    .{ "uscat", &.{"hw.optional.arm.FEAT_LSE2"} },
    .{ "ilrcpc", &.{"hw.optional.arm.FEAT_LRCPC2"} },
    .{ "flagm", &.{"hw.optional.arm.FEAT_FlagM"} },
    .{ "ssbs", &.{"hw.optional.arm.FEAT_SSBS"} },
    .{ "sb", &.{"hw.optional.arm.FEAT_SB"} },
    .{ "dcpodp", &.{"hw.optional.arm.FEAT_DPB2"} },
    .{ "flagm2", &.{"hw.optional.arm.FEAT_FlagM2"} },
    .{ "frint", &.{"hw.optional.arm.FEAT_FRINTTS"} },
    .{ "i8mm", &.{"hw.optional.arm.FEAT_I8MM"} },
    .{ "bf16", &.{"hw.optional.arm.FEAT_BF16"} },
    .{ "afp", &.{"hw.optional.arm.FEAT_AFP"} },
    .{ "rpres", &.{"hw.optional.arm.FEAT_RPRES"} },
    .{ "ebf16", &.{"hw.optional.arm.FEAT_EBF16"} },
    .{ "cssc", &.{"hw.optional.arm.FEAT_CSSC"} },
    .{ "hbc", &.{"hw.optional.arm.FEAT_HBC"} },
};

fn darwin() Hwcaps {
    const sysctlbyname = @extern(*const fn ([*:0]const u8, ?*anyopaque, ?*usize, ?*anyopaque, usize) callconv(.c) c_int, .{ .name = "sysctlbyname" });
    var h: Hwcaps = .{ .hwcap = get("cpuid").mask() };
    inline for (darwin_names) |e| {
        const f = comptime get(e[0]);
        for (e[1]) |name| {
            var v: u32 = 0;
            var len: usize = @sizeOf(u32);
            if (sysctlbyname(name.ptr, &v, &len, null, 0) == 0 and v != 0) {
                h = h.with(f);
                break;
            }
        }
    }
    return h;
}

/// Writes /proc/cpuinfo's Features line's value for `h`.
pub fn writeNames(w: *std.Io.Writer, h: Hwcaps) std.Io.Writer.Error!void {
    var first = true;
    for (features) |f| {
        if (!h.has(f)) continue;
        if (!first) try w.writeByte(' ');
        try w.writeAll(f.name);
        first = false;
    }
}

test "the allowlist leaves out what h9 can't give a guest" {
    // SVE, PACA, PACG, GCS; BTI, MTE, ECV, WFXT, MOPS; EVTSTRM.
    try std.testing.expectEqual(@as(u64, 0), allowed.hwcap & ((1 << 22) | (1 << 30) | (1 << 31) | (1 << 32) | (1 << 2)));
    try std.testing.expectEqual(@as(u64, 0), allowed.hwcap2 & ((1 << 17) | (1 << 18) | (1 << 19) | (1 << 31) | (1 << 43) | (1 << 1) | (1 << 23)));
    try std.testing.expect(allowed.has(get("atomics")) and allowed.has(get("lse128")));
}

test "idReg and fromIdRegs agree" {
    // An M1's: AES with PMULL, SHA1, SHA512, CRC32, atomics, RDM, SHA3,
    // DP, FHM, FlagM2; and FP and AdvSIMD with half precision, and DIT.
    const isar0: u64 = 0x0021_1001_1021_2120;
    const pfr0: u64 = 0x1001_0000_0011_0011;
    const Ctx = struct {
        fn read(_: void, r: Reg) ?u64 {
            return switch (r) {
                .isar0 => isar0,
                .pfr0 => pfr0,
                else => 0,
            };
        }
    };
    const h = fromIdRegs({}, Ctx.read);
    for ([_][]const u8{ "fp", "asimd", "fphp", "asimdhp", "aes", "pmull", "sha1", "sha2", "sha512", "crc32", "atomics", "asimdrdm", "sha3", "asimddp", "asimdfhm", "flagm", "flagm2", "dit", "cpuid" }) |n| {
        const f = for (features) |f| {
            if (std.mem.eql(u8, f.name, n)) break f;
        } else unreachable;
        errdefer std.debug.print("missing {s}\n", .{n});
        try std.testing.expect(h.has(f));
    }
    try std.testing.expect(!h.has(get("sm3")) and !h.has(get("rng")) and !h.has(get("lse128")));
    // The fields h9 reports are the ones the features need.
    try std.testing.expectEqual(isar0, idReg(.isar0, h));
    try std.testing.expectEqual(@as(u64, 0x0001_0000_0011_0000), idReg(.pfr0, h));
    // And they say the same features again.
    const Again = struct {
        fn read(hh: Hwcaps, r: Reg) ?u64 {
            return idReg(r, hh);
        }
    };
    try std.testing.expectEqual(h, fromIdRegs(h, Again.read));
}

test "an ID register reads Armv8.0 for the baseline" {
    try std.testing.expectEqual(@as(u64, 0), idReg(.pfr0, base));
    try std.testing.expectEqual(@as(u64, 0), idReg(.isar0, base));
    try std.testing.expectEqual(Reg.isar1, Reg.of(6, 1).?);
    try std.testing.expect(Reg.of(6, 3) == null);
}

test "an arm64 Linux host reports its features" {
    if (builtin.cpu.arch != .aarch64 or builtin.os.tag != .linux) return error.SkipZigTest;
    // Every arm64 Linux kernel says FP and ASIMD; none was read at all
    // when getauxval came up empty.
    try std.testing.expect(host().has(get("fp")) and host().has(get("asimd")));
}

test "cpuinfo names" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeNames(&w, base.with(get("atomics")).with(get("lse128")));
    try std.testing.expectEqualStrings("fp asimd atomics cpuid lse128", w.buffered());
}
