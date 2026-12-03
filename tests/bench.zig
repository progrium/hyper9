//! The emulator speed benchmark behind SPEC.md's "Limits and selection":
//! a 2-instruction loop of 10⁹ iterations, 10⁶ one-byte pwrite round
//! trips, and 10⁶ _nsec calls (the cost of a system call itself), for
//! arm64 and amd64, and 10⁷ bare arm64 vCPU exits and re-entries (an SVC
//! that run returns, with no system call served) on every engine built in that can run them.
//! zig build bench builds it with ReleaseFast and runs it.
//!
//! Then the Linux system call benchmarks (tests/bench/linux.c, a static
//! Linux program build.zig embeds): starting a machine and the program,
//! getpid, open and close, stat of a host file and of a path in memory,
//! the difference between the two (the policy check), file creation, pipe and futex ping-pong,
//! fork and wait, fork and exec, and thread start, on every engine that
//! runs the host's architecture's Linux programs. Each times its loop
//! inside the guest.
//!
//! Then the compute benchmarks (tests/bench/*.c: fib, sieve, md5, qsort,
//! and a double-precision loop), built as arm64 and 386 text by build.zig,
//! on every engine that runs them, and on the emulator once per tier (T0
//! and T1, through H9_HCPU_TIER). Each run's exit message is
//! its checksum, which must match the same C run natively.

const std = @import("std");
const h9 = @import("h9");
const engine = h9.engine;
const aout = h9.aout;

const loop_iters = 1_000_000_000;
const syscall_iters = 1_000_000;

/// Counts x0 down from 10⁹, then exits(nil).
const loop_arm64 = words(&.{
    0xd2994000, // mov  x0, #0xca00
    0xf2a77340, // movk x0, #0x3b9a, lsl #16
    0xf1000400, // subs x0, x0, #1
    0x54ffffe1, // b.ne .-4
    0xd10083ff, // sub  sp, sp, #32
    0xf90007ff, // str  xzr, [sp, #8]      nil
    0xd2800100, // mov  x0, #8             EXITS
    0xd4000001, // svc  #0
});

const loop_amd64 = [_]u8{
    0xb9, 0x00, 0xca, 0x9a, 0x3b, // movl  $1000000000, %ecx
    0x48, 0xff, 0xc9, // decq  %rcx
    0x75, 0xfb, // jne   .-3
    0x48, 0x83, 0xec, 0x20, // subq  $0x20, %rsp
    0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)       nil
    0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
    0x0f, 0x05, // syscall
};

/// pwrite(1, "x", 1, -1) 10⁶ times, then exits(nil).
const syscall_arm64 = words(&.{
    0xd100c3ff, // sub  sp, sp, #48
    0xd2884813, // mov  x19, #0x4240
    0xf2a001f3, // movk x19, #0xf, lsl #16
    // loop:
    0xd2800021, // mov  x1, #1
    0xf90007e1, // str  x1, [sp, #8]       fd
    0x100001a2, // adr  x2, msg
    0xf9000be2, // str  x2, [sp, #16]      buf
    0xd2800023, // mov  x3, #1
    0xf9000fe3, // str  x3, [sp, #24]      n
    0x92800004, // mov  x4, #-1
    0xf90013e4, // str  x4, [sp, #32]      offset
    0xd2800660, // mov  x0, #51            PWRITE
    0xd4000001, // svc  #0
    0xf1000673, // subs x19, x19, #1
    0x54fffea1, // b.ne loop
    0xf90007ff, // str  xzr, [sp, #8]      nil
    0xd2800100, // mov  x0, #8             EXITS
    0xd4000001, // svc  #0
}) ++ "x".*;

// The amd64 programs keep what they count in R14 and R15: a system call returns
// with BX, DX, SI, DI, BP, and R8 to R13 zeroed, as 9front's does, so a
// counter there starts again on every call and the loop never ends.
const syscall_amd64 = [_]u8{
    0x48, 0x83, 0xec, 0x30, // subq  $0x30, %rsp
    0x41, 0xbf, 0x40, 0x42, 0x0f, 0x00, // movl  $1000000, %r15d
    // loop:
    0x48, 0xc7, 0x44, 0x24, 0x08, 0x01, 0x00, 0x00, 0x00, // movq  $1, 8(%rsp)       fd
    0x48, 0x8d, 0x05, 0x33, 0x00, 0x00, 0x00, // leaq  msg(%rip), %rax
    0x48, 0x89, 0x44, 0x24, 0x10, // movq  %rax, 16(%rsp)     buf
    0x48, 0xc7, 0x44, 0x24, 0x18, 0x01, 0x00, 0x00, 0x00, // movq  $1, 24(%rsp)      n
    0x48, 0xc7, 0x44, 0x24, 0x20, 0xff, 0xff, 0xff, 0xff, // movq  $-1, 32(%rsp)     offset
    0xbd, 0x33, 0x00, 0x00, 0x00, // movl  $51, %ebp          PWRITE
    0x0f, 0x05, // syscall
    0x49, 0xff, 0xcf, // decq  %r15
    0x75, 0xcd, // jne   loop
    0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)       nil
    0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
    0x0f, 0x05, // syscall
    'x',
};

/// _nsec() 10⁶ times, then exits(nil): a system call that doesn't touch
/// the host beyond reading its clock, so the time is the emulator's exit
/// and re-entry.
const nsec_arm64 = words(&.{
    0xd100c3ff, // sub  sp, sp, #48
    0xd2884813, // mov  x19, #0x4240
    0xf2a001f3, // movk x19, #0xf, lsl #16
    // loop:
    0xd28006a0, // mov  x0, #53            _NSEC
    0xd4000001, // svc  #0
    0xf1000673, // subs x19, x19, #1
    0x54ffffa1, // b.ne loop
    0xf90007ff, // str  xzr, [sp, #8]      nil
    0xd2800100, // mov  x0, #8             EXITS
    0xd4000001, // svc  #0
});

const nsec_amd64 = [_]u8{
    0x48, 0x83, 0xec, 0x30, // subq  $0x30, %rsp
    0x41, 0xbf, 0x40, 0x42, 0x0f, 0x00, // movl  $1000000, %r15d
    // loop:
    0xbd, 0x35, 0x00, 0x00, 0x00, // movl  $53, %ebp          _NSEC
    0x0f, 0x05, // syscall
    0x49, 0xff, 0xcf, // decq  %r15
    0x75, 0xf4, // jne   loop
    0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)       nil
    0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
    0x0f, 0x05, // syscall
};

/// `n` processes sharing memory (rfork(RFPROC|RFMEM) n-1 times), each
/// counting RCX down from 2.5×10⁸; the first awaits the others, then all
/// exit(nil). Four against one shows whether vCPUs run in parallel.
fn procsAmd64(comptime n: u8) [0x7e]u8 {
    var t = [_]u8{
        0x48, 0x81, 0xec, 0x30, 0x01, 0x00, 0x00, // subq  $0x130, %rsp
        0x41, 0xbf, n - 1, 0x00, 0x00, 0x00, // movl  $n-1, %r15d       to fork
        0x41, 0xbe, 0x01, 0x00, 0x00, 0x00, // movl  $1, %r14d         the parent
        // fork:
        0x45, 0x85, 0xff, // testl %r15d, %r15d
        0x74, 0x1d, // je    work
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x30, 0x00, 0x00, 0x00, // movq  $48, 8(%rsp)      RFPROC|RFMEM
        0xbd, 0x13, 0x00, 0x00, 0x00, // movl  $19, %ebp          RFORK
        0x0f, 0x05, // syscall
        0x48, 0x85, 0xc0, // testq %rax, %rax
        0x74, 0x05, // je    child
        0x41, 0xff, 0xcf, // decl  %r15d
        0xeb, 0xe1, // jmp   fork
        // child:
        0x45, 0x31, 0xf6, // xorl  %r14d, %r14d
        // work:
        0xb9, 0x80, 0xb2, 0xe6, 0x0e, // movl  $250000000, %ecx
        0x48, 0xff, 0xc9, // decq  %rcx
        0x75, 0xfb, // jne   .-3
        0x45, 0x85, 0xf6, // testl %r14d, %r14d
        0x74, 0x2a, // je    done
        0x41, 0xbf, n - 1, 0x00, 0x00, 0x00, // movl  $n-1, %r15d       to await
        // wait:
        0x45, 0x85, 0xff, // testl %r15d, %r15d
        0x74, 0x1f, // je    done
        0x48, 0x8d, 0x44, 0x24, 0x40, // leaq  0x40(%rsp), %rax
        0x48, 0x89, 0x44, 0x24, 0x08, // movq  %rax, 8(%rsp)     buf
        0x48, 0xc7, 0x44, 0x24, 0x10, 0x80, 0x00, 0x00, 0x00, // movq  $0x80, 16(%rsp)   n
        0xbd, 0x2f, 0x00, 0x00, 0x00, // movl  $47, %ebp          AWAIT
        0x0f, 0x05, // syscall
        0x41, 0xff, 0xcf, // decl  %r15d
        0xeb, 0xdc, // jmp   wait
        // done:
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)       nil
        0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
        0x0f, 0x05, // syscall
    };
    _ = &t;
    return t;
}

const procs1_amd64 = procsAmd64(1);
const procs4_amd64 = procsAmd64(4);
const procs_iters = 250_000_000;

comptime {
    // adr's and leaq's displacements point at the trailing "x".
    // adr is at 0x14 with a +0x34 offset; leaq ends at 0x1a with +0x33.
    std.debug.assert(syscall_arm64.len == 0x14 + 0x34 + 1);
    std.debug.assert(syscall_amd64.len == 0x1a + 0x33 + 1);
}

fn words(comptime code: []const u32) [code.len * 4]u8 {
    var out: [code.len * 4]u8 = undefined;
    for (code, 0..) |w, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], w, .little);
    return out;
}

extern "c" fn bench_fib() u32;
extern "c" fn bench_sieve() u32;
extern "c" fn bench_md5() u32;
extern "c" fn bench_qsort() u32;
extern "c" fn bench_fp() u32;
/// Sets H9_HCPU_TIER for the next machine (hcpu reads it with getenv),
/// or unsets it. Windows' C runtime has _putenv_s, where an empty value
/// unsets, and no setenv.
fn setTier(tier: ?[:0]const u8) void {
    const name = "H9_HCPU_TIER";
    if (comptime @import("builtin").os.tag == .windows) {
        _ = crt._putenv_s(name, if (tier) |t| t.ptr else "");
    } else if (tier) |t| _ = crt.setenv(name, t.ptr, 1) else _ = crt.unsetenv(name);
}
const crt = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
    extern "c" fn _putenv_s(name: [*:0]const u8, value: [*:0]const u8) c_int;
};

const Compute = struct {
    name: []const u8,
    native: *const fn () callconv(.c) u32,
    arm64: []const u8,
    i386: []const u8,
};

const computes = [_]Compute{
    .{ .name = "fib", .native = bench_fib, .arm64 = @embedFile("bench_fib_arm64"), .i386 = @embedFile("bench_fib_386") },
    .{ .name = "sieve", .native = bench_sieve, .arm64 = @embedFile("bench_sieve_arm64"), .i386 = @embedFile("bench_sieve_386") },
    .{ .name = "md5", .native = bench_md5, .arm64 = @embedFile("bench_md5_arm64"), .i386 = @embedFile("bench_md5_386") },
    .{ .name = "qsort", .native = bench_qsort, .arm64 = @embedFile("bench_qsort_arm64"), .i386 = @embedFile("bench_qsort_386") },
    .{ .name = "fp", .native = bench_fp, .arm64 = @embedFile("bench_fp_arm64"), .i386 = @embedFile("bench_fp_386") },
};

/// Counts ECX down from 10⁹, then exits(nil).
const loop_386 = [_]u8{
    0xb9, 0x00, 0xca, 0x9a, 0x3b, // movl  $1000000000, %ecx
    0x49, // decl  %ecx
    0x75, 0xfd, // jne   .-1
    0x83, 0xec, 0x10, // subl  $16, %esp
    0xc7, 0x44, 0x24, 0x04, 0x00, 0x00, 0x00, 0x00, // movl  $0, 4(%esp)        nil
    0xb8, 0x08, 0x00, 0x00, 0x00, // movl  $8, %eax           EXITS
    0xcd, 0x40, // int   $64
};

const Case = struct {
    name: []const u8,
    arch: aout.Arch,
    text: []const u8,
};

const cases = [_]Case{
    .{ .name = "loop", .arch = .arm64, .text = &loop_arm64 },
    .{ .name = "loop", .arch = .amd64, .text = &loop_amd64 },
    .{ .name = "loop", .arch = .i386, .text = &loop_386 },
    .{ .name = "pwrite", .arch = .arm64, .text = &syscall_arm64 },
    .{ .name = "pwrite", .arch = .amd64, .text = &syscall_amd64 },
    .{ .name = "nsec", .arch = .arm64, .text = &nsec_arm64 },
    .{ .name = "nsec", .arch = .amd64, .text = &nsec_amd64 },
    .{ .name = "procs1", .arch = .amd64, .text = &procs1_amd64 },
    .{ .name = "procs4", .arch = .amd64, .text = &procs4_amd64 },
};

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    var buf: [256]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buf);
    var table_discard: std.Io.Writer.Discarding = .init(&.{});
    var w = &stdout.interface;

    var bad = false;
    var rows: std.ArrayList(Row) = .empty;
    const arena = init.arena.allocator();
    // zig build bench -- [compute | loop | syscall | linux] [--engine E]
    // [--arch A] [--tier T] [--repeat N] [--json FILE]: the compute
    // benchmarks only, the loop rows only without T0, the system call rows
    // only (pwrite and nsec), or the Linux system call benchmarks only;
    // --engine, --arch, and --tier run one engine's, one architecture's,
    // or one hcpu tier's rows only; each timing N runs (default 3). The
    // table shows the fastest run of the first rows, and of the compute
    // benchmarks, and the median of the Linux rows. --json writes every
    // row's median and fastest run to FILE (`-` for stdout, which then
    // gets no table), for tracking them over time.
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var compute_only = false;
    var loop_only = false;
    var syscall_only = false;
    var only_engine: ?engine.Choice = null;
    var only_arch: ?aout.Arch = null;
    var only_tier: ?[]const u8 = null;
    var linux_only = false;
    var json_path: ?[]const u8 = null;
    var repeat: usize = 3;
    var ai: usize = 1;
    while (ai < argv.len) : (ai += 1) {
        if (std.mem.eql(u8, argv[ai], "compute")) {
            compute_only = true;
        } else if (std.mem.eql(u8, argv[ai], "loop")) {
            loop_only = true;
        } else if (std.mem.eql(u8, argv[ai], "syscall")) {
            syscall_only = true;
        } else if (std.mem.eql(u8, argv[ai], "linux")) {
            linux_only = true;
        } else if (std.mem.eql(u8, argv[ai], "--json") and ai + 1 < argv.len) {
            ai += 1;
            json_path = argv[ai];
        } else if (std.mem.eql(u8, argv[ai], "--engine") and ai + 1 < argv.len) {
            ai += 1;
            only_engine = std.meta.stringToEnum(engine.Choice, argv[ai]) orelse {
                std.debug.print("bench: no engine {s}\n", .{argv[ai]});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, argv[ai], "--arch") and ai + 1 < argv.len) {
            ai += 1;
            only_arch = std.meta.stringToEnum(aout.Arch, argv[ai]) orelse {
                std.debug.print("bench: no arch {s}\n", .{argv[ai]});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, argv[ai], "--tier") and ai + 1 < argv.len) {
            ai += 1;
            only_tier = argv[ai];
        } else if (std.mem.eql(u8, argv[ai], "--repeat") and ai + 1 < argv.len) {
            ai += 1;
            repeat = std.math.clamp(try std.fmt.parseUnsigned(usize, argv[ai], 10), 1, max_repeat);
        } else {
            std.debug.print("usage: bench [compute | loop | syscall | linux] [--engine E] [--arch A] [--tier T] [--repeat N] [--json FILE]\n", .{});
            std.process.exit(2);
        }
    }
    if (json_path) |jp| if (std.mem.eql(u8, jp, "-")) {
        w = &table_discard.writer;
    };
    const first_rows = !compute_only and !linux_only;
    if (first_rows) try w.print("{s: <7} {s: <6} {s: <7} {s: >8}  {s}\n", .{ "case", "arch", "engine", "time", "rate" });
    if (first_rows) for (cases) |c| for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| for (tiersOf(kind)) |tier| {
        if (loop_only and (!std.mem.eql(u8, c.name, "loop") or (tier != null and std.mem.eql(u8, tier.?, "t0")))) continue;
        if (syscall_only and !std.mem.eql(u8, c.name, "pwrite") and !std.mem.eql(u8, c.name, "nsec")) continue;
        if (only_engine) |e| if (e != kind) continue;
        if (only_arch) |a| if (a != c.arch) continue;
        if (only_tier) |t| if (tier == null or !std.mem.eql(u8, t, tier.?)) continue;
        setTier(tier);
        defer setTier(null);
        var sm: Samples = .{};
        sm.add(try runOne(gpa, io, kind, c) orelse continue);
        for (1..repeat) |_| sm.add((try runOne(gpa, io, kind, c)).?);
        const s = @as(f64, @floatFromInt(sm.min())) / 1e9;
        var lb: [16]u8 = undefined;
        const label = tierLabel(&lb, kind, tier);
        try rows.append(arena, .{ .case = c.name, .arch = @tagName(c.arch), .engine = try arena.dupe(u8, label), .iters = caseIters(c.name), .samples = sm });
        try w.print("{s: <7} {t: <6} {s: <7} {d: >7.2}s  ", .{ c.name, c.arch, label, s });
        if (std.mem.eql(u8, c.name, "loop")) {
            try w.print("{d:.2} G instructions/s\n", .{2 * loop_iters / s / 1e9});
        } else if (std.mem.startsWith(u8, c.name, "procs")) {
            // Each process's loop: equal to procs1's when they run in parallel.
            const n: f64 = if (std.mem.eql(u8, c.name, "procs4")) 4 else 1;
            try w.print("{d:.2} G instructions/s in all\n", .{n * 2 * procs_iters / s / 1e9});
        } else if (std.mem.eql(u8, c.name, "nsec")) {
            try w.print("{d:.1} ns per system call\n", .{s * 1e9 / syscall_iters});
        } else {
            try w.print("{d:.3} µs per round trip\n", .{s * 1e6 / syscall_iters});
        }
        try w.flush();
    };
    try w.flush();

    // The bare vCPU round trip: run returning .syscall and run again,
    // with no system call served (SVC or SYSCALL, and a branch back).
    if (loop_only or syscall_only) return finish(io, w, json_path, repeat, rows.items, bad);
    if (first_rows) for ([_]aout.Arch{ .arm64, .amd64 }) |arch| for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| for (tiersOf(kind)) |tier| {
        if (only_engine) |e| if (e != kind) continue;
        if (only_arch) |a| if (a != arch) continue;
        if (only_tier) |t| if (tier == null or !std.mem.eql(u8, t, tier.?)) continue;
        setTier(tier);
        defer setTier(null);
        var sm: Samples = .{};
        sm.add(try bareRoundTrip(gpa, io, kind, arch) orelse continue);
        for (1..repeat) |_| sm.add((try bareRoundTrip(gpa, io, kind, arch)).?);
        const ns = sm.min();
        var lb: [16]u8 = undefined;
        const label = tierLabel(&lb, kind, tier);
        try rows.append(arena, .{ .case = "bare", .arch = @tagName(arch), .engine = try arena.dupe(u8, label), .iters = bare_iters, .samples = sm });
        try w.print("{s: <7} {t: <6} {s: <7} {d: >7.2}s  {d:.0} ns per exit and re-entry\n", .{ "bare", arch, label, @as(f64, @floatFromInt(ns)) / 1e9, @as(f64, @floatFromInt(ns)) / bare_iters });
        try w.flush();
    };

    if (!compute_only) try runLinuxCases(gpa, io, arena, w, &rows, repeat, only_engine, only_arch, only_tier);
    if (linux_only) return finish(io, w, json_path, repeat, rows.items, bad);

    try w.print("\n{s: <7} {s: <6} {s: <7} {s: >8}  {s: <10} {s}\n", .{ "compute", "arch", "engine", "time", "vs native", "rate (where the emulator counts)" });
    for (computes) |c| {
        var want: u32 = undefined;
        var native: Samples = .{};
        for (0..repeat) |_| {
            const t0 = std.Io.Timestamp.now(io, .awake);
            want = c.native();
            native.add(t0.untilNow(io, .awake).toNanoseconds());
        }
        const native_ns = native.min();
        try rows.append(arena, .{ .case = c.name, .arch = "host", .engine = "native", .iters = 1, .samples = native });
        try w.print("{s: <7} {s: <6} {s: <7} {d: >7.3}s\n", .{ c.name, "host", "native", @as(f64, @floatFromInt(native_ns)) / 1e9 });
        var hex: [8]u8 = undefined;
        _ = std.fmt.bufPrint(&hex, "{x:0>8}", .{want}) catch unreachable;
        for ([_]aout.Arch{ .arm64, .i386 }) |arch| {
            if (only_arch) |a| if (a != arch) continue;
            const text = if (arch == .arm64) c.arm64 else c.i386;
            for ([_]engine.Choice{ .hvf, .kvm, .sud, .hcpu }) |kind| {
                if (only_engine) |e| if (e != kind) continue;
                for (tiersOf(kind)) |tier| {
                    if (only_tier) |t| if (tier == null or !std.mem.eql(u8, t, tier.?)) continue;
                    setTier(tier);
                    defer setTier(null);
                    const before = engine.hcpuRetired();
                    const st0 = engine.hcpuT1Stats();
                    var r = try runText(gpa, io, kind, arch, text) orelse continue;
                    var sm: Samples = .{};
                    sm.add(r.ns);
                    // T1's dispatch counts for the first run: a run whose
                    // regions differ shows here (compiled, region entries,
                    // links, and instructions handed to T0).
                    var st: ?[4]u64 = null;
                    if (st0) |a| if (engine.hcpuT1Stats()) |b| if (tier != null and std.mem.eql(u8, tier.?, "t1")) {
                        st = .{ b[0] - a[0], b[1] - a[1], b[2] - a[2], b[3] - a[3] };
                    };
                    const insns: ?u64 = if (kind == .hcpu) if (engine.hcpuRetired()) |n| n - before.? else null else null;
                    for (1..repeat) |_| {
                        const again = (try runText(gpa, io, kind, arch, text)).?;
                        sm.add(again.ns);
                        if (again.ns < r.ns) r = again;
                    }
                    const s = @as(f64, @floatFromInt(r.ns)) / 1e9;
                    const label = if (tier) |t| try std.fmt.allocPrint(gpa, "hcpu/{s}", .{t}) else try std.fmt.allocPrint(gpa, "{t}", .{kind});
                    defer gpa.free(label);
                    try rows.append(arena, .{ .case = c.name, .arch = @tagName(arch), .engine = try arena.dupe(u8, label), .iters = 1, .samples = sm });
                    try w.print("{s: <7} {t: <6} {s: <7} {d: >7.3}s  {d: <10.1}", .{ c.name, arch, label, s, s / (@as(f64, @floatFromInt(native_ns)) / 1e9) });
                    if (insns) |n| try w.print(" {d:.2} G instructions/s ({d} M)", .{ @as(f64, @floatFromInt(n)) / s / 1e9, n / 1_000_000 });
                    if (st) |v| try w.print("  [compiled {d}, entries {d}, linked {d}, t0 {d}]", .{ v[0], v[1], v[2], v[3] });
                    // Where things sat, modulo 16 KiB, for runs that vary
                    // from process to process.
                    if (st != null) if (engine.hcpuLayout()) |l| try w.print("  [mod 16K: cpu.v 0x{x}, arena 0x{x}, code 0x{x}, stack 0x{x}]", .{ l[0] % 16384, l[1] % 16384, l[2] % 16384, l[3] % 16384 });
                    if (!std.mem.eql(u8, r.msg[0..@min(r.msg.len, 8)], &hex) or r.msg.len != 8) {
                        try w.print("  WRONG: exited \"{s}\", want {s}\n", .{ r.msg, &hex });
                        bad = true;
                    } else try w.writeAll("\n");
                    try w.flush();
                }
            }
        }
    }
    return finish(io, w, json_path, repeat, rows.items, bad);
}

/// The emulator once per tier (H9_HCPU_TIER) where it's built in; every
/// other engine once.
fn tiersOf(kind: engine.Choice) []const ?[:0]const u8 {
    return if (kind == .hcpu and engine.hcpu != null) &.{ "t0", "t1" } else &.{null};
}

fn tierLabel(buf: []u8, kind: engine.Choice, tier: ?[]const u8) []const u8 {
    const t = tier orelse return @tagName(kind);
    return std.fmt.bufPrint(buf, "{t}/{s}", .{ kind, t }) catch @tagName(kind);
}

/// The most runs `--repeat` takes.
const max_repeat = 64;

/// One row's run times, in nanoseconds.
const Samples = struct {
    ns: [max_repeat]i96 = undefined,
    n: usize = 0,

    fn add(s: *Samples, ns: i96) void {
        s.ns[s.n] = ns;
        s.n += 1;
    }

    fn min(s: *const Samples) i96 {
        return std.mem.min(i96, s.ns[0..s.n]);
    }

    /// The middle run, or the mean of the two middle runs.
    fn median(s: *const Samples) i96 {
        var sorted = s.ns;
        std.mem.sortUnstable(i96, sorted[0..s.n], {}, std.sort.asc(i96));
        const mid = s.n / 2;
        return if (s.n % 2 == 1) sorted[mid] else @divTrunc(sorted[mid - 1] + sorted[mid], 2);
    }
};

/// A row of the table, for --json: `iters` is how many times its case
/// did the thing it measures in each run (1 for a whole run).
const Row = struct {
    case: []const u8,
    arch: []const u8,
    engine: []const u8,
    iters: u64,
    samples: Samples,
};

fn caseIters(name: []const u8) u64 {
    if (std.mem.eql(u8, name, "loop")) return loop_iters;
    if (std.mem.startsWith(u8, name, "procs")) return procs_iters;
    return syscall_iters;
}

/// Writes the JSON for --json, if it was asked for, and exits 1 if a
/// compute run's checksum was wrong.
fn finish(io: std.Io, w: *std.Io.Writer, json_path: ?[]const u8, repeat: usize, rows: []const Row, bad: bool) !void {
    try w.flush();
    if (json_path) |jp| {
        var jbuf: [4096]u8 = undefined;
        const to_stdout = std.mem.eql(u8, jp, "-");
        const file = if (to_stdout) std.Io.File.stdout() else try std.Io.Dir.cwd().createFile(io, jp, .{});
        defer if (!to_stdout) file.close(io);
        var fw = file.writer(io, &jbuf);
        try writeJson(&fw.interface, repeat, rows);
        try fw.interface.flush();
    }
    if (bad) std.process.exit(1);
}

/// The rows as JSON: one object per row, with its median and fastest
/// run in nanoseconds, and the median divided by `iters` (`op_ns`).
fn writeJson(w: *std.Io.Writer, repeat: usize, rows: []const Row) !void {
    const builtin = @import("builtin");
    try w.print("{{\n  \"host\": {{ \"os\": \"{t}\", \"arch\": \"{t}\" }},\n  \"repeat\": {d},\n  \"results\": [", .{ builtin.os.tag, builtin.cpu.arch, repeat });
    for (rows, 0..) |r, i| {
        const med = r.samples.median();
        try w.print("{s}\n    {{ \"case\": \"{s}\", \"arch\": \"{s}\", \"engine\": \"{s}\", \"iters\": {d}, \"median_ns\": {d}, \"min_ns\": {d}, \"op_ns\": {d:.1} }}", .{
            if (i == 0) "" else ",",
            r.case,
            r.arch,
            r.engine,
            r.iters,
            med,
            r.samples.min(),
            @as(f64, @floatFromInt(med)) / @as(f64, @floatFromInt(r.iters)),
        });
    }
    try w.writeAll("\n  ]\n}\n");
}

/// A case of tests/bench/linux.c, run with `iters` as its N. `start` is
/// timed from the host: a machine's setup, the program's start (`nop`),
/// and its exit. `policy` is what a stat of a host path costs beyond one
/// of a path in memory: resolving it on the host and checking it against
/// a policy with `policy_rules` more read-only rules than the default,
/// plus the host's stat itself.
const LinuxCase = struct { name: []const u8, iters: u32 };

const linux_cases = [_]LinuxCase{
    .{ .name = "start", .iters = 1 },
    .{ .name = "getpid", .iters = 100_000 },
    .{ .name = "open_close", .iters = 20_000 },
    .{ .name = "stat", .iters = 20_000 },
    .{ .name = "stat_root", .iters = 20_000 },
    .{ .name = "policy", .iters = 20_000 },
    .{ .name = "create", .iters = 5_000 },
    .{ .name = "pipe", .iters = 20_000 },
    .{ .name = "futex", .iters = 20_000 },
    .{ .name = "fork_wait", .iters = 1_000 },
    .{ .name = "fork_exec", .iters = 500 },
    .{ .name = "thread", .iters = 2_000 },
};

const policy_rules = 64;

const linux_arm64 = @embedFile("bench_linux_arm64");
const linux_amd64 = @embedFile("bench_linux_amd64");

/// The Linux system call benchmarks, on every engine that runs Linux
/// programs of the host's architecture (on h9's own CPUs, both
/// architectures). The program is written to a scratch directory, which
/// is the guest's cwd, writable on the host.
fn runLinuxCases(gpa: std.mem.Allocator, io: std.Io, arena: std.mem.Allocator, w: *std.Io.Writer, rows: *std.ArrayList(Row), repeat: usize, only_engine: ?engine.Choice, only_arch: ?aout.Arch, only_tier: ?[]const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const scratch = ".zig-cache/bench-linux";
    cwd.deleteTree(io, scratch) catch {};
    try cwd.createDirPath(io, scratch ++ "/rules");
    defer cwd.deleteTree(io, scratch) catch {};
    var dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var dir = try cwd.openDir(io, scratch, .{});
    defer dir.close(io);
    const dir_path = dir_buf[0..try dir.realPath(io, &dir_buf)];
    // The policy case's rules: read-only directories beside the program,
    // none of which holds it, so every check compares against them all.
    var rules: [policy_rules][]const u8 = undefined;
    for (&rules, 0..) |*r, i| {
        r.* = try std.fmt.allocPrint(arena, "{s}/rules/{d}", .{ dir_path, i });
        try std.Io.Dir.cwd().createDirPath(io, r.*);
    }

    try w.print("\n{s: <10} {s: <6} {s: <7} {s: >9}  {s}\n", .{ "linux", "arch", "engine", "median", "per operation" });
    for ([_]aout.Arch{ .arm64, .amd64 }) |arch| {
        if (only_arch) |a| if (a != arch) continue;
        try dir.writeFile(io, .{ .sub_path = "linux", .data = if (arch == .arm64) linux_arm64 else linux_amd64, .flags = .{ .permissions = .executable_file } });
        for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| for (tiersOf(kind)) |tier| {
            if (only_engine) |e| if (e != kind) continue;
            if (only_tier) |t| if (tier == null or !std.mem.eql(u8, t, tier.?)) continue;
            setTier(tier);
            defer setTier(null);
            var lb: [16]u8 = undefined;
            const label = tierLabel(&lb, kind, tier);
            for (linux_cases) |c| {
                var sm: Samples = .{};
                var unavailable = false;
                var failed = false;
                for (0..repeat) |_| {
                    const ns = runLinux(gpa, io, kind, arch, dir_path, c, &rules) catch |e| {
                        try w.print("{s: <10} {t: <6} {s: <7} failed: {t}\n", .{ c.name, arch, label, e });
                        failed = true;
                        break;
                    } orelse {
                        unavailable = true;
                        break;
                    };
                    sm.add(ns);
                }
                // An engine that can't run this architecture's Linux
                // programs here gives null on the first case: skip it.
                if (unavailable) break;
                if (failed) continue;
                try rows.append(arena, .{ .case = try std.fmt.allocPrint(arena, "linux_{s}", .{c.name}), .arch = @tagName(arch), .engine = try arena.dupe(u8, label), .iters = c.iters, .samples = sm });
                const med = sm.median();
                const op = @as(f64, @floatFromInt(med)) / @as(f64, @floatFromInt(c.iters));
                try w.print("{s: <10} {t: <6} {s: <7} {d: >8.3}s  ", .{ c.name, arch, label, @as(f64, @floatFromInt(med)) / 1e9 });
                if (op >= 1e6) {
                    try w.print("{d:.2} ms\n", .{op / 1e6});
                } else if (op >= 1e3) {
                    try w.print("{d:.2} µs\n", .{op / 1e3});
                } else try w.print("{d:.0} ns\n", .{op});
                try w.flush();
            }
        };
    }
}

/// One run of a Linux case on `kind`: the time the guest gives for its
/// loop, or for `start`, the wall time from creating the machine to the
/// end of the run. Null if `kind` can't run `arch` here.
fn runLinux(gpa: std.mem.Allocator, io: std.Io, kind: engine.Choice, arch: aout.Arch, dir: []const u8, c: LinuxCase, rules: []const []const u8) !?i96 {
    const is_start = std.mem.eql(u8, c.name, "start");
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var nb: [16]u8 = undefined;
    const n = try std.fmt.bufPrint(&nb, "{d}", .{c.iters});
    const argv: []const []const u8 = if (is_start) &.{ "./linux", "nop" } else &.{ "./linux", c.name, n };
    const start: std.Io.Timestamp = .now(io, .awake);
    var m = h9.Machine.init(gpa, io, .{
        .engine = kind,
        .arch = arch,
        .cwd = dir,
        .policy = .{
            .write = .scope,
            .cwd_writable = true,
            .readable = if (std.mem.eql(u8, c.name, "policy")) rules else &.{},
        },
        .stdio = .{ .out = &out.writer, .err = &err.writer },
    }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer m.deinit();
    const status = try m.run(.{ .guest = "./linux" }, argv);
    const wall = start.untilNow(io, .awake).toNanoseconds();
    switch (status) {
        .exited => |msg| if (msg.len != 0) {
            std.debug.print("bench: linux {s} on {t}: exited \"{s}\"\n{s}", .{ c.name, kind, msg, err.written() });
            return error.BenchFailed;
        },
        .killed => |msg| {
            std.debug.print("bench: linux {s} on {t}: killed \"{s}\"\n{s}", .{ c.name, kind, msg, err.written() });
            return error.BenchFailed;
        },
    }
    if (is_start) return wall;
    const text = std.mem.trim(u8, out.written(), " \r\n");
    return std.fmt.parseInt(i96, text, 10) catch {
        std.debug.print("bench: linux {s} on {t}: printed \"{s}\"\n", .{ c.name, kind, text });
        return error.BenchFailed;
    };
}

var msg_buf: [64]u8 = undefined;

/// One run of a compute text segment: its wall time and exit message.
const bare_iters = 10_000_000;

/// The time of `bare_iters` exits and re-entries of a vCPU on `kind`, at
/// 0x10000: SVC then B back to it on arm64, SYSCALL then JMP back to it on
/// amd64.
fn bareRoundTrip(gpa: std.mem.Allocator, io: std.Io, kind: engine.Choice, arch: aout.Arch) !?i96 {
    var b = engine.create(gpa, io, kind, .{ .arch = arch }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer b.destroy();
    const page = try b.allocPages(1);
    defer b.freePages(page);
    switch (arch) {
        .arm64 => {
            std.mem.writeInt(u32, page[0..4], 0xd4000001, .little); // svc #0
            std.mem.writeInt(u32, page[4..8], 0x17ffffff, .little); // b .-4
        },
        // syscall; jmp .-4
        else => @memcpy(page[0..4], &[_]u8{ 0x0f, 0x05, 0xeb, 0xfc }),
    }
    const as = try b.newAddressSpace();
    defer as.destroy();
    try as.map(0x10000, page, .{ .exec = true });
    defer as.unmap(0x10000);
    var v = try b.createVcpu();
    defer v.destroy();
    try v.setAddressSpace(as);
    var u: engine.Ureg = .initExec(arch, 0x10000, 0, 0);
    v.setUreg(&u);
    const start: std.Io.Timestamp = .now(io, .awake);
    for (0..bare_iters) |_| {
        if (try v.run() != .syscall) return error.BenchFailed;
    }
    return start.untilNow(io, .awake).toNanoseconds();
}

fn runText(gpa: std.mem.Allocator, io: std.Io, kind: engine.Choice, arch: aout.Arch, text: []const u8) !?struct { ns: i96, msg: []const u8 } {
    const bytes = try gpa.alloc(u8, aout.header_size + text.len);
    defer gpa.free(bytes);
    const hs = arch.headerSize();
    aout.writeTextHeader(bytes[0..hs], arch, text.len);
    @memcpy(bytes[hs..][0..text.len], text);
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const start: std.Io.Timestamp = .now(io, .awake);
    var m = h9.Machine.init(gpa, io, .{
        .engine = kind,
        .arch = arch,
        .stdio = .{ .out = &discard.writer, .err = &discard.writer },
    }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer m.deinit();
    const status = try m.run(.{ .bytes = bytes[0 .. hs + text.len] }, &.{"bench"});
    const ns = start.untilNow(io, .awake).toNanoseconds();
    const msg = switch (status) {
        .exited => |x| x,
        .killed => "killed",
    };
    const n = @min(msg.len, msg_buf.len);
    @memcpy(msg_buf[0..n], msg[0..n]);
    return .{ .ns = ns, .msg = msg_buf[0..n] };
}

/// The wall time of one run of `c` on `kind`, including machine setup, or
/// null if `kind` can't run `c.arch` here.
fn runOne(gpa: std.mem.Allocator, io: std.Io, kind: engine.Choice, c: Case) !?i96 {
    const hs = c.arch.headerSize();
    const bytes = try gpa.alloc(u8, hs + c.text.len);
    defer gpa.free(bytes);
    aout.writeTextHeader(bytes[0..hs], c.arch, c.text.len);
    @memcpy(bytes[hs..], c.text);

    var discard: std.Io.Writer.Discarding = .init(&.{});
    const start: std.Io.Timestamp = .now(io, .awake);
    var m = h9.Machine.init(gpa, io, .{
        .engine = kind,
        .arch = c.arch,
        .stdio = .{ .out = &discard.writer, .err = &discard.writer },
    }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer m.deinit();
    const status = try m.run(.{ .bytes = bytes }, &.{"bench"});
    const ns = start.untilNow(io, .awake).toNanoseconds();
    switch (status) {
        .exited => |msg| if (msg.len != 0) return error.BenchFailed,
        .killed => return error.BenchFailed,
    }
    return ns;
}
