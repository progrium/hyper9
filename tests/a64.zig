//! zig build a64-jit (and test): ha64's cases, tagged
//! [hcpu], each run through the engine interface on h9's own
//! emulator (hcpu and ha64), on T0 and on T1 (H9_HCPU_TIER at create).
//! T1 is this host's emitter: the x86-64 one here, the arm64 one on an
//! arm64 Mac. On a target without the emulator they skip.
//!
//! The machine: code at 0x10000 (two pages, read, write, and execute), data
//! at 0x20000 (a page), with x0 holding the data page's address, and
//! nothing mapped at 0x50000.

const std = @import("std");
const h9 = @import("h9");
const engine = h9.engine;
const testing = std.testing;

const code_va: u64 = 0x10000;
const data_va: u64 = 0x20000;
const bad_va: u64 = 0x50000;
const page = engine.page_size;

const Tier = enum { t0, t1 };

// hcpu reads these with getenv, so they go through the C library's
// environment: setenv and unsetenv, or the CRT's _putenv_s on Windows,
// where an empty value removes the variable.
extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
extern "c" fn unsetenv(name: [*:0]const u8) c_int;
extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;

fn setEnv(name: [*:0]const u8, value: [*:0]const u8) void {
    _ = if (@import("builtin").os.tag == .windows) _putenv_s(name, value) else setenv(name, value, 1);
}

fn unsetEnv(name: [*:0]const u8) void {
    _ = if (@import("builtin").os.tag == .windows) _putenv_s(name, "") else unsetenv(name);
}

/// Settings read when an engine is created.
const Env = struct {
    cache: ?[:0]const u8 = null,
    deterministic: bool = false,
};

/// An engine on one tier with the code and data pages mapped.
const M = struct {
    b: engine.Engine,
    as: engine.AddressSpace,
    code: []align(page) u8,
    data: []align(page) u8,

    /// Null where there's no hcpu with a JIT to test.
    fn init(t: Tier, prog: []const u32, env: Env) !?M {
        var buf: [32]u8 = undefined;
        const v = engine.hcpuVersion(&buf) orelse return null;
        if (!std.mem.eql(u8, v, "hcpu (jit)")) return null;
        setEnv("H9_HCPU_TIER", @tagName(t));
        if (env.cache) |c| setEnv("H9_HCPU_CACHE", c);
        if (env.deterministic) setEnv("H9_HCPU_DETERMINISTIC", "1");
        defer {
            unsetEnv("H9_HCPU_TIER");
            unsetEnv("H9_HCPU_CACHE");
            unsetEnv("H9_HCPU_DETERMINISTIC");
        }
        const b = try engine.create(testing.allocator, testing.io, .hcpu, .{ .arch = .arm64, .memory = 64 << 20 });
        errdefer b.destroy();
        const as = try b.newAddressSpace();
        errdefer as.destroy();
        const code = try b.allocPages(2);
        const data = try b.allocPages(1);
        @memset(code, 0);
        @memset(data, 0);
        for (prog, 0..) |w, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], w, .little);
        try as.map(code_va, code[0..page], .{ .write = true, .exec = true });
        try as.map(code_va + page, code[page..], .{ .write = true, .exec = true });
        try as.map(data_va, data, .{ .write = true });
        return .{ .b = b, .as = as, .code = code, .data = data };
    }

    fn deinit(m: *M) void {
        m.as.destroy();
        m.b.freePages(m.code);
        m.b.freePages(m.data);
        m.b.destroy();
    }

    /// A vCPU at the start of the code, x0 the data page, and `regs` in
    /// x1 on.
    fn vcpu(m: *M, regs: []const u64) !engine.Vcpu {
        var v = try m.b.createVcpu();
        errdefer v.destroy();
        try v.setAddressSpace(m.as);
        var u: engine.arm64.Ureg = .{ .pc = code_va, .sp = data_va + page };
        u.r[0] = data_va;
        for (regs, 1..) |r, i| u.r[i] = r;
        v.setUreg(&.{ .arm64 = u });
        return v;
    }

    fn word(m: *M, off: usize) *u64 {
        return @ptrCast(@alignCast(m.data[off..][0..8]));
    }
};

fn uregOf(v: *engine.Vcpu) engine.arm64.Ureg {
    var u: engine.Ureg = undefined;
    v.getUreg(&u);
    return u.arm64;
}

fn setPc(v: *engine.Vcpu, pc: u64, regs: []const u64) void {
    var u = uregOf(v);
    u.pc = pc;
    for (regs, 1..) |r, i| u.r[i] = r;
    v.setUreg(&.{ .arm64 = u });
}

// ---------------------------------------------------------------- encodings

const svc: u32 = 0xd4000001;
const ret: u32 = 0xd65f03c0;
const nop: u32 = 0xd503201f;
const isb: u32 = 0xd5033fdf;

fn movz(rd: u32, imm: u32) u32 {
    return 0xd2800000 | imm << 5 | rd;
}
fn movk16(rd: u32, imm: u32) u32 {
    return 0xf2a00000 | imm << 5 | rd;
}
fn ldr(rt: u32, rn: u32, off: u32) u32 {
    return 0xf9400000 | (off / 8) << 10 | rn << 5 | rt;
}
fn str(rt: u32, rn: u32, off: u32) u32 {
    return 0xf9000000 | (off / 8) << 10 | rn << 5 | rt;
}
fn strw(rt: u32, rn: u32) u32 {
    return 0xb9000000 | rn << 5 | rt;
}
fn strd(rt: u32, rn: u32, off: u32) u32 {
    return 0xfd000000 | (off / 8) << 10 | rn << 5 | rt;
}
fn addi(rd: u32, rn: u32, imm: u32) u32 {
    return 0x91000000 | imm << 10 | rn << 5 | rd;
}
fn subsi(rd: u32, rn: u32, imm: u32) u32 {
    return 0xf1000000 | imm << 10 | rn << 5 | rd;
}
fn adr(rd: u32, by: u32) u32 {
    return 0x10000000 | (by & 3) << 29 | (by >> 2) << 5 | rd;
}
fn br(by: i32) u32 {
    return 0x14000000 | (@as(u32, @bitCast(by)) & 0x3ffffff);
}
fn bl(by: i32) u32 {
    return 0x94000000 | (@as(u32, @bitCast(by)) & 0x3ffffff);
}
fn bne(by: i32) u32 {
    return 0x54000001 | (@as(u32, @bitCast(by)) & 0x7ffff) << 5;
}
fn cbnzw(rt: u32, by: i32) u32 {
    return 0x35000000 | (@as(u32, @bitCast(by)) & 0x7ffff) << 5 | rt;
}
fn ldxr(rt: u32, rn: u32) u32 {
    return 0xc85f7c00 | rn << 5 | rt;
}
fn stxr(rs: u32, rt: u32, rn: u32) u32 {
    return 0xc8007c00 | rs << 16 | rn << 5 | rt;
}
fn ldadd(rs: u32, rt: u32, rn: u32) u32 {
    return 0xf8200000 | rs << 16 | rn << 5 | rt;
}
fn fmovdx(rd: u32, rn: u32) u32 {
    return 0x9e670000 | rn << 5 | rd;
}
fn fp3(base: u32, rd: u32, rn: u32, rm: u32) u32 {
    return base | rm << 16 | rn << 5 | rd;
}
const fadd: u32 = 0x1e602800;
const fsub: u32 = 0x1e603800;
const fmul: u32 = 0x1e600800;
const fdiv: u32 = 0x1e601800;
fn fsqrt(rd: u32, rn: u32) u32 {
    return 0x1e61c000 | rn << 5 | rd;
}
fn fmadd(rd: u32, rn: u32, rm: u32, ra: u32) u32 {
    return 0x1f400000 | rm << 16 | ra << 10 | rn << 5 | rd;
}
fn mrsFpsr(rt: u32) u32 {
    return 0xd53b4420 | rt;
}
fn mrsCntvct(rt: u32) u32 {
    return 0xd53be040 | rt;
}

fn expectFault(e: engine.Exit, addr: u64) !void {
    switch (e) {
        .fault => |f| try testing.expectEqual(addr, f.addr),
        else => {
            std.debug.print("exit {any}, want a fault at {x}\n", .{ e, addr });
            return error.WrongExit;
        },
    }
}

// ---------------------------------------------------------------- cases

test "a store to a page of compiled code takes effect at the next instruction [hcpu]" {
    // x1 is an instruction, stored over `movz x2, #1` and then run: each
    // run's region was compiled with the last run's word there.
    const prog = [_]u32{
        adr(3, 16), // 0x00: x3 = 0x10010
        strw(1, 3), // 0x04
        isb, // 0x08
        nop, // 0x0c
        movz(2, 1), // 0x10: overwritten
        svc,
    };
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        errdefer std.debug.print("on {t}\n", .{t});
        var v = try m.vcpu(&.{movz(2, 2)});
        defer v.destroy();
        for (2..6) |n| {
            setPc(&v, code_va, &.{movz(2, @intCast(n))});
            try testing.expectEqual(engine.Exit.syscall, try v.run());
            try testing.expectEqual(@as(u64, n), uregOf(&v).r[2]);
        }
    }
}

test "a call's RET goes back to the caller, or wherever X30 says [hcpu]" {
    // A loop calling f 4,000 times. The lifter follows the BL into f and
    // its RET back, guarded on X30, which the second program's f points
    // at another landing instead.
    for ([_]bool{ false, true }) |moved| {
        const prog = [_]u32{
            bl(4), // 0x00: call f
            subsi(31, 5, 4000), // 0x04
            bne(-2), // 0x08
            svc, // 0x0c
            addi(5, 5, 1), // 0x10: f
            if (moved) adr(30, 12) else nop, // 0x14: x30 = 0x10020
            ret, // 0x18
            nop, // 0x1c
            addi(6, 6, 1), // 0x20: the other landing
            br(-8), // 0x24: to 0x04
        };
        for (std.enums.values(Tier)) |t| {
            var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
            defer m.deinit();
            errdefer std.debug.print("on {t}, moved {}\n", .{ t, moved });
            var v = try m.vcpu(&.{});
            defer v.destroy();
            try testing.expectEqual(engine.Exit.syscall, try v.run());
            const u = uregOf(&v);
            try testing.expectEqual(@as(u64, 4000), u.r[5]);
            try testing.expectEqual(@as(u64, if (moved) 4000 else 0), u.r[6]);
            try testing.expectEqual(code_va + if (moved) @as(u64, 0x20) else 4, u.r[30]);
        }
    }
}

test "a call through a PLT stub goes where the GOT says now [hcpu]" {
    // The lifter follows the stub's BR X17 to the target the GOT entry
    // (the data page's first word) holds when it lifts, guarded on X17;
    // the second run points the entry at another function.
    const prog = [_]u32{
        bl(5), // 0x00: call the stub
        subsi(31, 5, 4000), // 0x04
        bne(-2), // 0x08
        svc, // 0x0c
        nop, // 0x10
        0x90000090, // 0x14: adrp x16, 0x20000
        ldr(17, 16, 0), // 0x18
        addi(16, 16, 0), // 0x1c
        0xd61f0220, // 0x20: br x17
        addi(5, 5, 1), // 0x24: f1
        ret, // 0x28
        addi(5, 5, 1), // 0x2c: f2
        addi(6, 6, 1), // 0x30
        ret, // 0x34
    };
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        errdefer std.debug.print("on {t}\n", .{t});
        var v = try m.vcpu(&.{});
        defer v.destroy();
        m.word(0).* = code_va + 0x24;
        try testing.expectEqual(engine.Exit.syscall, try v.run());
        try testing.expectEqual(@as(u64, 4000), uregOf(&v).r[5]);
        try testing.expectEqual(@as(u64, 0), uregOf(&v).r[6]);
        m.word(0).* = code_va + 0x2c;
        var u = uregOf(&v);
        u.pc = code_va;
        u.r[5] = 0;
        v.setUreg(&.{ .arm64 = u });
        try testing.expectEqual(engine.Exit.syscall, try v.run());
        try testing.expectEqual(@as(u64, 4000), uregOf(&v).r[5]);
        try testing.expectEqual(@as(u64, 4000), uregOf(&v).r[6]);
    }
}

test "a fault in a compiled region reports the exact PC and registers [hcpu]" {
    const prog = [_]u32{
        movz(1, 5), // 0x00
        addi(2, 1, 1), // 0x04
        ldr(3, 4, 0), // 0x08: x4 is unmapped
        addi(1, 1, 100),
        svc,
    };
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        var v = try m.vcpu(&.{ 0, 0, 77, bad_va });
        defer v.destroy();
        // Twice: the second runs the region compiled by the first.
        for (0..2) |_| {
            setPc(&v, code_va, &.{ 0, 0, 77, bad_va });
            try expectFault(try v.run(), bad_va);
            const u = uregOf(&v);
            try testing.expectEqual(code_va + 8, u.pc);
            try testing.expectEqual(@as(u64, 5), u.r[1]);
            try testing.expectEqual(@as(u64, 6), u.r[2]);
            try testing.expectEqual(@as(u64, 77), u.r[3]);
        }
    }
}

const Runner = struct {
    v: engine.Vcpu,
    exit: engine.Exit = .halted,
    interrupts: u32 = 0,
    stop: std.atomic.Value(bool) = .init(false),

    fn main(r: *Runner) void {
        while (true) {
            const e = r.v.run() catch |err| std.debug.panic("run: {t}", .{err});
            if (e == .interrupted) {
                r.interrupts += 1;
                if (r.stop.load(.acquire)) return;
                continue;
            }
            r.exit = e;
            return;
        }
    }
};

test "a kick stops a compiled loop that makes no system calls [hcpu]" {
    const prog = [_]u32{
        addi(5, 5, 1), // loop
        str(5, 0, 0),
        br(-2),
    };
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        var r: Runner = .{ .v = try m.vcpu(&.{}) };
        defer r.v.destroy();
        r.stop.store(true, .release);
        const th = try std.Thread.spawn(.{}, Runner.main, .{&r});
        while (@atomicLoad(u64, m.word(0), .monotonic) < 100_000) std.atomic.spinLoopHint();
        r.v.kick();
        th.join();
        try testing.expectEqual(@as(u32, 1), r.interrupts);
        // Stopped where the loop was: x5 is what it stored.
        const u = uregOf(&r.v);
        try testing.expect(u.pc >= code_va and u.pc < code_va + 12);
        try testing.expect(u.r[5] >= 100_000);
    }
}

const counter_n = 100_000;

fn counterTest(prog: []const u32) !void {
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        var runners: [4]Runner = undefined;
        for (&runners) |*r| r.* = .{ .v = try m.vcpu(&.{}) };
        defer for (&runners) |*r| r.v.destroy();
        var threads: [4]std.Thread = undefined;
        for (&threads, &runners) |*th, *r| th.* = try std.Thread.spawn(.{}, Runner.main, .{r});
        for (threads) |th| th.join();
        for (runners) |r| try testing.expectEqual(engine.Exit.syscall, r.exit);
        try testing.expectEqual(@as(u64, 4 * counter_n), m.word(0).*);
    }
}

test "four LDXR/STXR threads lose no increments [hcpu]" {
    try counterTest(&.{
        movz(5, counter_n & 0xffff),
        movk16(5, counter_n >> 16),
        ldxr(1, 0), // loop
        addi(1, 1, 1),
        stxr(2, 1, 0),
        cbnzw(2, -3),
        subsi(5, 5, 1),
        bne(-5),
        svc,
    });
}

test "four LDADD threads lose no increments [hcpu]" {
    try counterTest(&.{
        movz(1, 1),
        movz(5, counter_n & 0xffff),
        movk16(5, counter_n >> 16),
        ldadd(1, 2, 0), // loop
        subsi(5, 5, 1),
        bne(-2),
        svc,
    });
}

test "unmapping a page another vCPU has cached faults its next access [hcpu]" {
    // Each vCPU counts in its own word, forever.
    const prog = [_]u32{
        ldr(1, 0, 0), // loop
        addi(1, 1, 1),
        str(1, 0, 0),
        br(-3),
    };
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        var runners: [4]Runner = undefined;
        for (&runners, 0..) |*r, i| {
            r.* = .{ .v = try m.vcpu(&.{}) };
            var u = uregOf(&r.v);
            u.r[0] = data_va + 8 * i;
            r.v.setUreg(&.{ .arm64 = u });
        }
        defer for (&runners) |*r| r.v.destroy();
        var threads: [4]std.Thread = undefined;
        for (&threads, &runners) |*th, *r| th.* = try std.Thread.spawn(.{}, Runner.main, .{r});
        for (0..4) |i| while (@atomicLoad(u64, m.word(8 * i), .monotonic) < 1000) std.atomic.spinLoopHint();
        m.as.unmap(data_va);
        m.as.shootdown();
        var after: [4]u64 = undefined;
        for (0..4) |i| after[i] = @atomicLoad(u64, m.word(8 * i), .monotonic);
        for (threads) |th| th.join();
        for (runners, 0..) |r, i| {
            try expectFault(r.exit, data_va + 8 * i);
            try testing.expectEqual(after[i], m.word(8 * i).*);
        }
    }
}

test "a full code cache flushes while other vCPUs run [hcpu]" {
    // Four vCPUs count; a fifth runs 1000 regions over and over, through a
    // cache too small for them, so it fills and flushes again and again.
    var prog: [2 * page / 4]u32 = undefined;
    prog[0] = ldr(1, 0, 0); // counters: loop
    prog[1] = addi(1, 1, 1);
    prog[2] = str(1, 0, 0);
    prog[3] = br(-3);
    // The fifth, from 0x10010: x6 rounds of add, b .+4 pairs.
    const start = 4;
    const pairs = (prog.len - start - 4) / 2;
    for (0..pairs) |i| {
        prog[start + 2 * i] = addi(7, 7, 1);
        prog[start + 2 * i + 1] = br(1);
    }
    const end = start + 2 * pairs;
    prog[end] = subsi(6, 6, 1);
    prog[end + 1] = bne(-@as(i32, @intCast(end + 1 - start)));
    prog[end + 2] = svc;
    prog[end + 3] = svc;
    const rounds = 20;
    for (std.enums.values(Tier)) |t| {
        var m = try M.init(t, &prog, .{ .cache = "0x10000" }) orelse return error.SkipZigTest;
        defer m.deinit();
        var runners: [4]Runner = undefined;
        for (&runners, 0..) |*r, i| {
            r.* = .{ .v = try m.vcpu(&.{}) };
            var u = uregOf(&r.v);
            u.r[0] = data_va + 8 * i;
            r.v.setUreg(&.{ .arm64 = u });
        }
        defer for (&runners) |*r| r.v.destroy();
        var threads: [4]std.Thread = undefined;
        for (&threads, &runners) |*th, *r| th.* = try std.Thread.spawn(.{}, Runner.main, .{r});
        for (0..4) |i| while (@atomicLoad(u64, m.word(8 * i), .monotonic) < 100) std.atomic.spinLoopHint();
        var v = try m.vcpu(&.{ 0, 0, 0, 0, 0, rounds, 0 });
        defer v.destroy();
        setPc(&v, code_va + 4 * start, &.{ 0, 0, 0, 0, 0, rounds, 0 });
        while (true) {
            const e = try v.run();
            if (e == .interrupted) continue;
            try testing.expectEqual(engine.Exit.syscall, e);
            break;
        }
        try testing.expectEqual(@as(u64, rounds * pairs), uregOf(&v).r[7]);
        // Everyone is still counting.
        var before: [4]u64 = undefined;
        for (0..4) |i| before[i] = @atomicLoad(u64, m.word(8 * i), .monotonic);
        for (0..4) |i| while (@atomicLoad(u64, m.word(8 * i), .monotonic) == before[i]) std.atomic.spinLoopHint();
        for (&runners) |*r| {
            r.stop.store(true, .release);
            r.v.kick();
        }
        for (threads) |th| th.join();
    }
}

test "FP results and FPSR are the same bits on T0 and T1 [hcpu]" {
    const prog = [_]u32{
        fmovdx(0, 1),
        fmovdx(1, 2),
        fp3(fadd, 2, 0, 1),
        fp3(fsub, 3, 0, 1),
        fp3(fmul, 4, 0, 1),
        fp3(fdiv, 5, 0, 1),
        fsqrt(6, 0),
        fmadd(7, 0, 1, 2),
        strd(2, 0, 0),
        strd(3, 0, 8),
        strd(4, 0, 16),
        strd(5, 0, 24),
        strd(6, 0, 32),
        strd(7, 0, 40),
        mrsFpsr(8),
        str(8, 0, 48),
        svc,
    };
    const inputs = [_][2]f64{
        .{ 1.0 / 3.0, std.math.pi },
        .{ 2.0, 3.0 },
        .{ 1e308, 1e308 },
        .{ 5e-324, 0.5 },
        .{ -0.0, 0.0 },
        .{ 1.0, 0.0 },
        .{ -1.0, 3.0 },
        .{ std.math.nan(f64), 1.0 },
        .{ 0x1.fffffffffffffp-1022, 0x1p-52 },
    };
    var out: [2][inputs.len][7]u64 = undefined;
    for (std.enums.values(Tier), 0..) |t, ti| {
        var m = try M.init(t, &prog, .{}) orelse return error.SkipZigTest;
        defer m.deinit();
        var v = try m.vcpu(&.{});
        defer v.destroy();
        for (inputs, 0..) |in, k| {
            setPc(&v, code_va, &.{ @bitCast(in[0]), @bitCast(in[1]) });
            // FPSR's sticky bits start clear each time.
            var x: engine.Extra = .{ .arm64 = .{} };
            try v.setExtra(&x);
            try testing.expectEqual(engine.Exit.syscall, try v.run());
            for (0..7) |j| out[ti][k][j] = m.word(8 * j).*;
        }
    }
    for (inputs, 0..) |in, k| {
        const a = in[0];
        const c = in[1];
        const want = [_]f64{ a + c, a - c, a * c, a / c, @sqrt(a), @mulAdd(f64, a, c, a + c) };
        for (want, 0..) |w, j| {
            if (std.math.isNan(w)) continue;
            try testing.expectEqual(@as(u64, @bitCast(w)), out[0][k][j]);
        }
        if (!std.mem.eql(u64, &out[0][k], &out[1][k])) {
            std.debug.print("inputs {any}: T0 {any}, T1 {any}\n", .{ in, out[0][k], out[1][k] });
            return error.TiersDiffer;
        }
    }
}

test "deterministic mode counts the same instructions on T0 and T1 [hcpu]" {
    // CNTVCT_EL0 is instructions retired: read after a loop, it's the
    // count so far, which must not depend on the tier.
    const prog = [_]u32{
        movz(5, 1000),
        addi(6, 6, 3), // loop
        str(6, 0, 0),
        subsi(5, 5, 1),
        bne(-3),
        mrsCntvct(9),
        svc,
    };
    var got: [2]u64 = undefined;
    for (std.enums.values(Tier), 0..) |t, ti| {
        var m = try M.init(t, &prog, .{ .deterministic = true }) orelse return error.SkipZigTest;
        defer m.deinit();
        var v = try m.vcpu(&.{});
        defer v.destroy();
        try testing.expectEqual(engine.Exit.syscall, try v.run());
        got[ti] = uregOf(&v).r[9];
    }
    try testing.expectEqual(got[0], got[1]);
    // movz and 1000 rounds of four, before the MRS.
    try testing.expectEqual(@as(u64, 1 + 4 * 1000), got[0]);
}
