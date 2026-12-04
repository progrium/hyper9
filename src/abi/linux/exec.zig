//! Building a Linux process image (design/epoch-0/linux-personality.md,
//! "Loading"): a fresh address space with the stack, the vDSO, the
//! program and its interpreter, and the initial stack with argv, envp and
//! auxv. The process model commits it only once it's built.

const std = @import("std");
const engine = @import("../../engine.zig");
const mm = @import("mm.zig");
const elf = @import("elf.zig");
const vclock = @import("vclock.zig");
const hw = engine.arm64_hwcap;
pub const Hwcaps = hw.Hwcaps;

pub const Error = elf.Error || mm.Error || engine.CreateError;

pub const Program = struct {
    mm: *mm.Mm,
    entry: u64,
    sp: u64,
    vdso: u64,
};

pub const Args = struct {
    arch: engine.Arch,
    /// The program, checked by elf.check.
    exe: *const elf.Image,
    /// Its PT_INTERP, if it has one, checked.
    interp: ?*const elf.Image = null,
    /// The files `exe` and `interp` were read from, to fill their
    /// segments' pages from as they're touched (elf.load); null to copy
    /// them in. build takes its own references.
    exe_src: ?*mm.Src = null,
    interp_src: ?*mm.Src = null,
    /// The path exec was given (AT_EXECFN) and the mapping's name.
    path: []const u8,
    argv: []const []const u8,
    envp: []const []const u8,
    /// The program's AT_HWCAP and AT_HWCAP2; null for `hwcap`'s.
    hwcaps: ?Hwcaps = null,
    random: [16]u8,
};

/// The CPU features a Linux program is told about (AT_HWCAP and
/// AT_HWCAP2): on arm64, FP and ASIMD, which every engine has, and CPUID,
/// the emulated ID registers that say the same, and the optional
/// features `engine` runs (engine.Engine.hwcaps): the emulator's, or on
/// HVF and KVM the host CPU's. On amd64 and i386, AT_HWCAP is
/// CPUID.1:EDX, the baseline x86-64 features, which both the emulator has
/// (design/epoch-0/linux-i386.md).
pub fn hwcap(arch: engine.Arch, eng: engine.Engine) Hwcaps {
    return switch (arch) {
        .arm64 => hw.base.either(eng.hwcaps(arch)),
        else => .{ .hwcap = 0x078bfbff },
    };
}

pub fn build(gpa: std.mem.Allocator, eng: engine.Engine, a: Args) Error!Program {
    const m = try mm.Mm.create(gpa, eng, a.arch);
    errdefer m.put();
    // The stack: 8 MiB below the top, growing down within it.
    try m.insert(.{ .start = mm.layout(m).stack_top - mm.layout(m).stack_size, .end = mm.layout(m).stack_top, .prot = .rw, .kind = .stack });
    // The vDSO: the clock (vclock.zig), after its clock page, where the
    // engine can give it one, and on arm64 __kernel_rt_sigreturn, with
    // the clock or without it.
    var vdso: u64 = 0;
    if (a.arch != .i386 and vclock.supported(eng)) {
        const vvar = mm.findFree(m, 2 * engine.page_size) orelse return error.NoSpace;
        try m.insertFile(.{ .start = vvar, .end = vvar + engine.page_size, .prot = .{ .read = true }, .kind = .file, .shared = true, .name = .init("[vvar]") }, eng, vclock.pagesFor);
        vdso = vvar + engine.page_size;
        try m.insert(.{ .start = vdso, .end = vdso + engine.page_size, .prot = .{ .read = true, .exec = true }, .kind = .vdso });
        const img = if (a.arch == .arm64) vclock.imageArm64() else vclock.image();
        try m.hostWrite(vdso, &img);
    } else if (a.arch == .arm64) {
        vdso = mm.findFree(m, engine.page_size) orelse return error.NoSpace;
        try m.insert(.{ .start = vdso, .end = vdso + engine.page_size, .prot = .{ .read = true, .exec = true }, .kind = .vdso });
        const img = elf.vdsoImage();
        try m.hostWrite(vdso, &img);
    }
    const base: ?u64 = if (a.exe.ehdr.type == 3) mm.layout(m).pie_base else null;
    const exe = try elf.load(m, a.exe, base, a.path, a.exe_src);
    m.brk_start = std.mem.alignForward(u64, exe.end, engine.page_size);
    // A little randomness-free gap, as Linux leaves one, so a heap that
    // grows doesn't run into the image's last page.
    m.brk = m.brk_start;
    var entry = exe.entry;
    var interp_base: u64 = 0;
    if (a.interp) |ii| {
        // Named by its path, as Linux's /proc/n/maps names it.
        const l = try elf.load(m, ii, null, a.exe.interp orelse "ld.so", a.interp_src);
        interp_base = l.bias + ii.lo;
        entry = l.entry;
    }
    const caps = a.hwcaps orelse hwcap(a.arch, eng);
    const sp = try elf.buildStack(m, a.argv, a.envp, .{
        .exe = exe,
        .phnum = a.exe.ehdr.phnum,
        .phent = a.exe.ehdr.phentsize,
        .interp_base = interp_base,
        .vdso = vdso,
        .hwcap = caps.hwcap,
        .hwcap2 = caps.hwcap2,
        .random = a.random,
        .execfn = a.path,
        .arch = a.arch,
    });
    return .{ .mm = m, .entry = entry, .sp = sp, .vdso = vdso };
}

/// The registers a Linux program starts with: zero but for the stack and
/// the entry point (and on x86 the user selectors).
pub fn initRegs(arch: engine.Arch, entry: u64, sp: u64) engine.Ureg {
    var u = engine.Ureg.initExec(arch, entry, sp, 0);
    switch (u) {
        .amd64 => |*r| r.flags = 0x202,
        .i386 => |*r| r.flags = 0x202,
        else => {},
    }
    return u;
}

/// HWCAP_CPUID: EL0 reads of the ID registers are emulated
/// (`emulateIdRead`), as Linux tells programs that check before they read
/// them.
pub const hwcap_cpuid: u64 = 1 << 11;

/// The value Linux gives an EL0 `mrs` of an ID register (its
/// emulate_mrs, Documentation/arch/arm64/cpu-feature-registers.rst), for
/// the `mrs` encoding `insn`, or null if it isn't one: the program gets
/// SIGILL then, as on Linux. Zig and LLVM read MIDR_EL1 and the
/// ID_AA64 registers to pick the host CPU's features, and an unhandled
/// read was a fault.
///
/// The values say what `hwcap`, the program's AT_HWCAP and AT_HWCAP2,
/// say: MIDR is an implementer-0 Armv8 part (as /proc/cpuinfo's), MPIDR
/// has only its RES1 bit, the feature registers have the fields of the
/// features `caps` names (arm64_hwcap.idReg), and every other field
/// reads 0, which is Armv8.0 with FP and Advanced SIMD (their fields are
/// 0 when implemented).
pub fn emulateIdRead(insn: u32, caps: Hwcaps) ?struct { rt: u5, value: u64 } {
    // MRS Xt, (op0 3, op1 0, CRn 0, CRm, op2): the ID space Linux emulates.
    if (insn & 0xffff_f000 != 0xd538_0000) return null;
    const crm: u4 = @truncate(insn >> 8);
    const op2: u3 = @truncate(insn >> 5);
    const rt: u5 = @truncate(insn);
    const value: u64 = switch (crm) {
        0 => switch (op2) {
            0 => 0x000f_0000, // MIDR_EL1: architecture 0xf (see the ID registers)
            5 => 0x8000_0000, // MPIDR_EL1
            6 => 0, // REVIDR_EL1
            else => return null,
        },
        // ID_AA64PFR0 and up, and the AArch32 ones, which read as 0 on an
        // AArch64-only CPU's EL0 as Linux sanitizes them.
        1...7 => if (hw.Reg.of(crm, op2)) |r| hw.idReg(r, caps) else 0,
        else => return null,
    };
    return .{ .rt = rt, .value = value };
}

fn caps1(h: u64) Hwcaps {
    return .{ .hwcap = h };
}

test "emulateIdRead decodes mrs of the ID registers" {
    // mrs x3, midr_el1
    const midr = emulateIdRead(0xd5380003, .{}).?;
    try std.testing.expectEqual(@as(u5, 3), midr.rt);
    try std.testing.expectEqual(@as(u64, 0x000f_0000), midr.value);
    // mrs x0, id_aa64isar0_el1 (CRm 6, op2 0)
    try std.testing.expectEqual(@as(u64, 0), emulateIdRead(0xd5380600, .{}).?.value);
    // ID_AA64ISAR0 says what AT_HWCAP does.
    try std.testing.expectEqual(@as(u64, 0x21_0000), emulateIdRead(0xd5380600, caps1(engine.hwcap_arm64_crc32 | engine.hwcap_arm64_atomics)).?.value);
    try std.testing.expectEqual(@as(u64, 0x21_1120), emulateIdRead(0xd5380600, caps1(0x1f8)).?.value);
    // ID_AA64ISAR1 says ILRCPC and AT_HWCAP2's DCPODP and BF16, and
    // ID_AA64PFR0 half precision.
    const h: Hwcaps = .{ .hwcap = 1 << 26, .hwcap2 = (1 << 0) | (1 << 14) };
    try std.testing.expectEqual(@as(u64, 0x0000_1000_0020_0002), emulateIdRead(0xd5380620, h).?.value);
    try std.testing.expectEqual(@as(u64, 0x11_0000), emulateIdRead(0xd5380400, caps1(3 << 9)).?.value);
    // mrs x1, mpidr_el1
    try std.testing.expectEqual(@as(u64, 0x8000_0000), emulateIdRead(0xd53800a1, .{}).?.value);
    // mrs x0, tpidr_el0 isn't one; nor is a nop.
    try std.testing.expect(emulateIdRead(0xd53bd040, .{}) == null);
    try std.testing.expect(emulateIdRead(0xd503201f, .{}) == null);
}
