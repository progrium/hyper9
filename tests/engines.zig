//! Runs the same programs on every engine built into this h9 and checks
//! that each one produces the expected output and syscall trace. Engines
//! that can't run here (no hypervisor, not built, wrong architecture) are
//! skipped; the test fails if none can.

const std = @import("std");
const builtin = @import("builtin");
const h9 = @import("h9");
const hello = @import("hello");
const engine = h9.engine;
const aout = h9.aout;

const Result = struct {
    status: []const u8,
    out: []const u8,
    trace: []const u8,
    /// Whether `trace` need only start the trace, as a fault's register
    /// dump, which varies by engine, follows it.
    trace_prefix: bool = false,
};

/// Runs `bytes` on engine `kind`, or returns null if that engine can't run
/// `arch` binaries on this host.
fn runOn(gpa: std.mem.Allocator, kind: engine.Choice, arch: aout.Arch, bytes: []const u8) !?Result {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var trace: std.Io.Writer.Allocating = .init(gpa);
    defer trace.deinit();

    var m = h9.Machine.init(gpa, std.testing.io, .{
        .engine = kind,
        .arch = arch,
        .trace = &trace.writer,
        .stdio = .{ .out = &out.writer, .err = &err.writer },
    }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer m.deinit();

    const status = try m.run(.{ .bytes = bytes }, &.{"hello"});
    const s = switch (status) {
        .exited => |msg| try std.fmt.allocPrint(gpa, "exited \"{s}\"", .{msg}),
        .killed => |msg| try std.fmt.allocPrint(gpa, "killed \"{s}\"", .{msg}),
    };
    return .{ .status = s, .out = try out.toOwnedSlice(), .trace = try trace.toOwnedSlice() };
}

fn image(gpa: std.mem.Allocator, arch: aout.Arch, text: []const u8) ![]u8 {
    const hsize = arch.headerSize();
    const buf = try gpa.alloc(u8, hsize + text.len);
    aout.writeTextHeader(buf[0..hsize], arch, text.len);
    @memcpy(buf[hsize..], text);
    return buf;
}

/// Little-endian bytes of arm64 instruction words.
fn words(comptime code: []const u32) [code.len * 4]u8 {
    var out: [code.len * 4]u8 = undefined;
    for (code, 0..) |w, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], w, .little);
    return out;
}

fn expectAll(arch: aout.Arch, bytes: []const u8, want: Result) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        const got = try runOn(gpa, kind, arch, bytes) orelse continue;
        ran += 1;
        errdefer std.debug.print("engine {t}, {t} binary\n", .{ kind, arch });
        try std.testing.expectEqualStrings(want.status, got.status);
        try std.testing.expectEqualStrings(want.out, got.out);
        if (want.trace_prefix) {
            try std.testing.expectStringStartsWith(got.trace, want.trace);
        } else try std.testing.expectEqualStrings(want.trace, got.trace);
    }
    if (ran == 0) return error.SkipZigTest;
}

const hello_result: Result = .{
    .status = "exited \"\"",
    .out = hello.msg,
    .trace = "1 pwrite 1 6 = 6\n1 exits \"\"\n",
};

test "hello arm64" {
    const bytes = try image(std.testing.allocator, .arm64, &hello.arm64_text);
    defer std.testing.allocator.free(bytes);
    try expectAll(.arm64, bytes, hello_result);
}

test "hello amd64" {
    const bytes = try image(std.testing.allocator, .amd64, &hello.amd64_text);
    defer std.testing.allocator.free(bytes);
    try expectAll(.amd64, bytes, hello_result);
}

test "hello 386 [i386]" {
    const bytes = try image(std.testing.allocator, .i386, &hello.i386_text);
    defer std.testing.allocator.free(bytes);
    try expectAll(.i386, bytes, hello_result);
}

const exits_msg = "failed\x00";
const exits_result: Result = .{ .status = "exited \"failed\"", .out = "", .trace = "1 exits \"failed\"\n" };

test "exits with a message arm64" {
    // exits(msg). The message follows the code.
    const code = [_]u32{
        0xd10083ff, // sub  sp, sp, #32
        0x10000081, // adr  x1, msg (16 bytes ahead)
        0xf90007e1, // str  x1, [sp, #8]
        0xd2800100, // mov  x0, #8   EXITS
        0xd4000001, // svc  #0
    };
    const bytes = try image(std.testing.allocator, .arm64, &(words(&code) ++ exits_msg.*));
    defer std.testing.allocator.free(bytes);
    try expectAll(.arm64, bytes, exits_result);
}

test "exits with a message amd64" {
    const code = [_]u8{
        0x48, 0x83, 0xec, 0x20, // subq  $0x20, %rsp
        0x48, 0x8d, 0x05, 0x0e, 0x00, 0x00, 0x00, // leaq  msg(%rip), %rax
        0x48, 0x89, 0x44, 0x24, 0x08, // movq  %rax, 8(%rsp)
        0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp   EXITS
        0x0f, 0x05, // syscall
        0xeb, 0xfe, // jmp   .
    };
    const bytes = try image(std.testing.allocator, .amd64, &(code ++ exits_msg.*));
    defer std.testing.allocator.free(bytes);
    try expectAll(.amd64, bytes, exits_result);
}

test "a guest syscall with any value in AX traps to h9 [native-backend]" {
    // 9front takes the number from BP and ignores AX, so a guest may leave
    // anything there; on native, the host kernel mustn't act on any of
    // them (a patched kernel ran 335 and 336 before seccomp saw them).
    // Each value goes in AX for a pwrite of one byte. The table pointer
    // and the count live in R15 and R14, which a syscall preserves.
    const ax = [_]u64{ 0, 39, 60, 231, 335, 336, 0x4000_0027, 0x7fff_ffff, 0x1_0000_0027, std.math.maxInt(u64) };
    const code = [_]u8{
        0x48, 0x83, 0xec, 0x30, // subq  $0x30, %rsp
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x01, 0x00, 0x00, 0x00, // movq  $1, 8(%rsp)       fd
        0x48, 0x8d, 0x05, 0x4c, 0x00, 0x00, 0x00, // leaq  msg(%rip), %rax
        0x48, 0x89, 0x44, 0x24, 0x10, // movq  %rax, 16(%rsp)     buf
        0x48, 0xc7, 0x44, 0x24, 0x18, 0x01, 0x00, 0x00, 0x00, // movq  $1, 24(%rsp)      n
        0x48, 0xc7, 0x44, 0x24, 0x20, 0xff, 0xff, 0xff, 0xff, // movq  $-1, 32(%rsp)     offset
        0x4c, 0x8d, 0x3d, 0x36, 0x00, 0x00, 0x00, // leaq  table(%rip), %r15
        0x41, 0xbe, 0x0a, 0x00, 0x00, 0x00, // movl  $10, %r14d
        0x49, 0x8b, 0x07, // 1: movq  (%r15), %rax     AX from the table
        0xbd, 0x33, 0x00, 0x00, 0x00, // movl  $51, %ebp          PWRITE
        0x0f, 0x05, // syscall
        0x49, 0x83, 0xc7, 0x08, // addq  $8, %r15
        0x41, 0xff, 0xce, // decl  %r14d
        0x75, 0xed, // jnz   1b
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)       nil
        0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
        0x0f, 0x05, // syscall
        0xeb, 0xfe, // jmp   .
        0x90, 0x90, 0x90, // to msg, 8-aligned
    };
    comptime std.debug.assert(code.len == 96);
    var text: [code.len + 8 + 8 * ax.len]u8 = undefined;
    @memcpy(text[0..code.len], &code);
    @memcpy(text[code.len..][0..8], "x" ++ &@as([7]u8, @splat('\x00')));
    for (ax, 0..) |v, i| std.mem.writeInt(u64, text[code.len + 8 + 8 * i ..][0..8], v, .little);
    const bytes = try image(std.testing.allocator, .amd64, &text);
    defer std.testing.allocator.free(bytes);
    try expectAll(.amd64, bytes, .{
        .status = "exited \"\"",
        .out = &@as([ax.len]u8, @splat('x')),
        .trace = rep("1 pwrite 1 1 = 1\n", ax.len) ++ "1 exits \"\"\n",
    });
}

/// The sud engine's guests: the host's own architecture.
const sud_arch: engine.Arch = if (builtin.cpu.arch == .aarch64) .arm64 else .amd64;

/// A guest that makes syscalls in a loop: `1: syscall; jmp 1b`, or
/// `1: svc #0; b 1b` on arm64.
const sud_loop = if (builtin.cpu.arch == .aarch64)
    std.mem.toBytes([2]u32{ 0xd4000001, 0x17ffffff })
else
    [_]u8{ 0x0f, 0x05, 0xeb, 0xfc };

/// Registers to start a sud guest at `pc`.
fn sudUreg(pc: u64) engine.Ureg {
    return if (builtin.cpu.arch == .aarch64) .{ .arm64 = .{ .pc = pc } } else .{ .amd64 = .{ .pc = pc, .flags = 0x202 } };
}

/// arm64's escape: finds an SVC in the stub's code and jumps to it with
/// openat(AT_FDCWD, path, O_WRONLY|O_CREAT, 0644) set up, path after it.
const escape_a64 = std.mem.toBytes([15]u32{
    0xd2a00029, // movz x9, #0x1, lsl #16       the text, past a 64 KiB gap
    0xf2cc0009, // movk x9, #0x6000, lsl #32
    0x5280002b, // movz w11, #1
    0x72ba800b, // movk w11, #0xd400, lsl #16      svc #0
    0xb940012a, // 1: ldr w10, [x9]
    0x6b0b015f, // cmp w10, w11
    0x54000060, // b.eq 2f
    0x91001129, // add x9, x9, #4
    0x17fffffc, // b 1b
    0x100000c1, // 2: adr x1, path
    0x92800c60, // movn x0, #99                   AT_FDCWD
    0xd2800822, // movz x2, #0x41                 O_WRONLY|O_CREAT
    0xd2803483, // movz x3, #0644
    0xd2800708, // movz x8, #56                   openat
    0xd61f0120, // br x9
});

test "a guest that jumps into the stub can't open a host file [native-backend]" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var b = engine.create(gpa, io, .sud, .{ .arch = sud_arch }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    defer b.destroy();
    // Finds a SYSCALL (an SVC on arm64) in the stub's code (linked at
    // 0x600000000000, engine/sud_abi.zig) and jumps to it to create
    // `path`. The stub's seccomp filter must kill it there.
    const code = if (builtin.cpu.arch == .aarch64) escape_a64 else [_]u8{
        0x48, 0xbf, 0x00, 0x10, 0x00, 0x00, 0x00, 0x60, 0x00, 0x00, // movabsq $0x600000001000, %rdi
        0x66, 0x81, 0x3f, 0x0f, 0x05, // 1: cmpw  $0x050f, (%rdi)
        0x74, 0x05, // je    2f
        0x48, 0xff, 0xc7, // incq  %rdi
        0xeb, 0xf4, // jmp   1b
        0x49, 0x89, 0xfb, // 2: movq  %rdi, %r11
        0x48, 0x8d, 0x35, 0x1a, 0x00, 0x00, 0x00, // leaq  path(%rip), %rsi
        0x48, 0xc7, 0xc7, 0x9c, 0xff, 0xff, 0xff, // movq  $-100, %rdi        AT_FDCWD
        0xba, 0x41, 0x00, 0x00, 0x00, // movl  $0x41, %edx        O_WRONLY|O_CREAT
        0x41, 0xba, 0xa4, 0x01, 0x00, 0x00, // movl  $0644, %r10d
        0xb8, 0x01, 0x01, 0x00, 0x00, // movl  $257, %eax         openat
        0x41, 0xff, 0xe3, // jmp   *%r11
    };
    comptime std.debug.assert(code.len == 58 or code.len == 60);
    var path_buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/h9-native-escape-{d}", .{std.os.linux.getpid()});
    const page = try b.allocPages(1);
    defer b.freePages(page);
    @memcpy(page[0..code.len], &code);
    @memcpy(page[code.len..][0..path.len], path);
    page[code.len + path.len] = 0;
    const as = try b.newAddressSpace();
    defer as.destroy();
    try as.map(0x200000, page, .{ .exec = true });
    defer as.unmap(0x200000);
    var v = try b.createVcpu();
    defer v.destroy();
    try v.setAddressSpace(as);
    const u = sudUreg(0x200000);
    v.setUreg(&u);
    try std.testing.expectError(error.HypervisorFailed, v.run());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, path, .{}));
}

test "a stub killed from outside is noticed with no run waiting on it [native-backend]" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const linux = std.os.linux;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var b = engine.create(gpa, io, .sud, .{ .arch = sud_arch }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    defer b.destroy();
    const code = sud_loop;
    const page = try b.allocPages(1);
    defer b.freePages(page);
    @memcpy(page[0..code.len], &code);
    const as = try b.newAddressSpace();
    defer as.destroy();
    try as.map(0x200000, page, .{ .exec = true });
    defer as.unmap(0x200000);
    const Seen = struct {
        calls: std.atomic.Value(u32) = .init(0),
        as: ?engine.AddressSpace = null,
        fn call(ctx: *anyopaque, lost: engine.AddressSpace) void {
            const s: *@This() = @ptrCast(@alignCast(ctx));
            s.as = lost;
            _ = s.calls.fetchAdd(1, .release);
            _ = linux.futex_3arg(&s.calls.raw, .{ .cmd = .WAKE, .private = true }, 1);
        }
    };
    var seen: Seen = .{};
    as.setLostHook(.{ .ctx = &seen, .call = Seen.call });
    var v = try b.createVcpu();
    defer v.destroy();
    try v.setAddressSpace(as);
    const u = sudUreg(0x200000);
    v.setUreg(&u);
    // The stub starts on the first run; then nothing waits on it.
    try std.testing.expect(try v.run() == .syscall);
    try std.testing.expect(!as.lost());
    // The stub is this process's only child now: the probe's has gone.
    const stub = try onlyChild();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(stub, .KILL)));
    const ts: linux.timespec = .{ .sec = 10, .nsec = 0 };
    while (seen.calls.load(.acquire) == 0) {
        const rc = linux.futex_4arg(&seen.calls.raw, .{ .cmd = .WAIT, .private = true }, 0, &ts);
        if (linux.errno(rc) == .TIMEDOUT) return error.Timeout;
    }
    try std.testing.expectEqual(1, seen.calls.load(.acquire));
    try std.testing.expect(std.meta.eql(seen.as.?, as));
    try std.testing.expect(as.lost());
    try std.testing.expectError(error.HypervisorFailed, v.run());
}

test "a vfork child's stub thread goes to the next child [native-backend]" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var b = engine.create(gpa, io, .sud, .{ .arch = sud_arch }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    defer b.destroy();
    const code = sud_loop;
    const page = try b.allocPages(1);
    defer b.freePages(page);
    @memcpy(page[0..code.len], &code);
    const as = try b.newAddressSpace();
    defer as.destroy();
    try as.map(0x200000, page, .{ .exec = true });
    defer as.unmap(0x200000);
    const u = sudUreg(0x200000);
    var parent = try b.createVcpu();
    defer parent.destroy();
    try parent.setAddressSpace(as);
    parent.setUreg(&u);
    try std.testing.expect(try parent.run() == .syscall);
    const stub = try onlyChild();
    // Each child runs in the parent's space on a vCPU of its own, then
    // exits there, or execs: moves to a space of its own, which goes
    // first, before the vCPU.
    for (0..8) |i| {
        var child = try b.createVcpu();
        try child.setAddressSpace(as);
        child.setUreg(&u);
        try std.testing.expect(try child.run() == .syscall);
        if (i % 2 == 1) {
            const nas = try b.newAddressSpace();
            try nas.map(0x200000, page, .{ .exec = true });
            try child.setAddressSpace(nas);
            child.setUreg(&u);
            try std.testing.expect(try child.run() == .syscall);
            nas.unmap(0x200000);
            nas.destroy();
        }
        child.destroy();
        try std.testing.expect(try parent.run() == .syscall);
    }
    // The control thread, the parent's, and the one the children took
    // in turn.
    try std.testing.expectEqual(3, try taskCount(stub));
}

/// How many threads process `pid` has.
fn taskCount(pid: i32) !usize {
    const io = std.testing.io;
    var pb: [64]u8 = undefined;
    var dir = try std.Io.Dir.openDirAbsolute(io, try std.fmt.bufPrint(&pb, "/proc/{d}/task", .{pid}), .{ .iterate = true });
    defer dir.close(io);
    var n: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| n += 1;
    return n;
}

/// The pid of this process's one child, from /proc's stat files.
fn onlyChild() !i32 {
    const io = std.testing.io;
    const me = std.os.linux.getpid();
    var proc = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer proc.close(io);
    var found: ?i32 = null;
    var it = proc.iterate();
    while (try it.next(io)) |ent| {
        const pid = std.fmt.parseInt(i32, ent.name, 10) catch continue;
        var pb: [64]u8 = undefined;
        var buf: [1024]u8 = undefined;
        const stat = proc.readFile(io, try std.fmt.bufPrint(&pb, "{d}/stat", .{pid}), &buf) catch continue;
        // State, then the parent's pid, after the command's parenthesis.
        const rest = stat[(std.mem.lastIndexOfScalar(u8, stat, ')') orelse continue) + 1 ..];
        var f = std.mem.tokenizeScalar(u8, rest, ' ');
        _ = f.next();
        const ppid = std.fmt.parseInt(i32, f.next() orelse continue, 10) catch continue;
        if (ppid != me) continue;
        if (found != null) return error.TooManyChildren;
        found = pid;
    }
    return found orelse error.NoChild;
}

test "a stopped stub's threads leave the spin budget [native-backend]" {
    if (comptime builtin.os.tag != .linux) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var b = engine.create(gpa, io, .sud, .{ .arch = sud_arch }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    defer b.destroy();
    const before = engine.sudSpinBusy().?;
    const code = sud_loop;
    const page = try b.allocPages(1);
    defer b.freePages(page);
    @memcpy(page[0..code.len], &code);
    // Stopped right after a syscall, while its thread may still be
    // spinning for h9, and so counted.
    for (0..20) |_| {
        const as = try b.newAddressSpace();
        try as.map(0x200000, page, .{ .exec = true });
        var v = try b.createVcpu();
        try v.setAddressSpace(as);
        const u = sudUreg(0x200000);
        v.setUreg(&u);
        for (0..3) |_| try std.testing.expect(try v.run() == .syscall);
        v.destroy();
        as.unmap(0x200000);
        as.destroy();
    }
    try std.testing.expectEqual(before, engine.sudSpinBusy().?);
}

test "two vCPUs run one address space at once, and a shootdown reaches both [native-backend]" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // A sets the first word of data and waits for the second; B waits for
    // the first and sets the second. Run one after the other, neither
    // ends; a watchdog kicks them after 5 s, which fails the test.
    const code = [_]u8{
        0x48, 0xbb, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, // A: movabsq $0x400000, %rbx
        0xc7, 0x03, 0x01, 0x00, 0x00, 0x00, // movl  $1, (%rbx)
        0x83, 0x7b, 0x04, 0x01, // 1: cmpl  $1, 4(%rbx)
        0x75, 0xfa, // jne   1b
        0x0f, 0x05, // syscall
        0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, 0x90, // to B, at 0x20
        0x48, 0xbb, 0x00, 0x00, 0x40, 0x00, 0x00, 0x00, 0x00, 0x00, // B: movabsq $0x400000, %rbx
        0x83, 0x3b, 0x01, // 1: cmpl  $1, (%rbx)
        0x75, 0xfb, // jne   1b
        0xc7, 0x43, 0x04, 0x01, 0x00, 0x00, 0x00, // movl  $1, 4(%rbx)
        0x0f, 0x05, // syscall
    };
    const text_va = 0x200000;
    const data_va = 0x400000;
    var ran: usize = 0;
    for ([_]engine.Choice{ .kvm, .sud }) |kind| {
        var b = engine.create(gpa, io, kind, .{ .arch = .amd64 }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer b.destroy();
        errdefer std.debug.print("engine {t}\n", .{kind});
        const text = try b.allocPages(1);
        defer b.freePages(text);
        @memcpy(text[0..code.len], &code);
        const data = try b.allocPages(1);
        defer b.freePages(data);
        @memset(data, 0);
        const as = try b.newAddressSpace();
        defer as.destroy();
        try as.map(text_va, text, .{ .read = true, .exec = true });
        defer as.unmap(text_va);
        try as.map(data_va, data, .{ .read = true, .write = true });
        var va = try b.createVcpu();
        defer va.destroy();
        var vb = try b.createVcpu();
        defer vb.destroy();
        try va.setAddressSpace(as);
        try vb.setAddressSpace(as);
        const ua: engine.Ureg = .{ .amd64 = .{ .pc = text_va, .flags = 0x202, .sp = data_va + 0x800 } };
        const ub: engine.Ureg = .{ .amd64 = .{ .pc = text_va + 0x20, .flags = 0x202, .sp = data_va + 0x800 } };
        va.setUreg(&ua);
        vb.setUreg(&ub);

        var done: std.atomic.Value(bool) = .init(false);
        const Watchdog = struct {
            fn run(d: *std.atomic.Value(bool), x: *engine.Vcpu, y: *engine.Vcpu, i: std.Io) void {
                var n: usize = 0;
                while (!d.load(.acquire) and n < 500) : (n += 1) std.Io.sleep(i, .fromMilliseconds(10), .awake) catch {};
                if (d.load(.acquire)) return;
                x.kick();
                y.kick();
            }
        };
        const Runner = struct {
            fn run(x: *engine.Vcpu, out: *engine.Error!engine.Exit) void {
                out.* = x.run();
            }
        };
        const dog = try std.Thread.spawn(.{}, Watchdog.run, .{ &done, &va, &vb, io });
        var exit_a: engine.Error!engine.Exit = undefined;
        const ta = try std.Thread.spawn(.{}, Runner.run, .{ &va, &exit_a });
        const exit_b = vb.run();
        ta.join();
        done.store(true, .release);
        dog.join();
        try std.testing.expectEqual(engine.Exit.syscall, try exit_a);
        try std.testing.expectEqual(engine.Exit.syscall, try exit_b);

        // Gone for both once the shootdown returns.
        as.unmap(data_va);
        as.shootdown();
        for ([_]*engine.Vcpu{ &va, &vb }) |v| {
            v.setUreg(&ua);
            const exit = try v.run();
            try std.testing.expect(exit == .fault);
            try std.testing.expectEqual(data_va, exit.fault.addr);
        }
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "exits with a message 386 [i386]" {
    // The syscall number in AX, arguments from SP+4; call/pop finds msg.
    const code = [_]u8{
        0x83, 0xec, 0x10, // subl  $0x10, %esp
        0xe8, 0x00, 0x00, 0x00, 0x00, // call  1f
        0x58, // 1: popl  %eax
        0x05, 0x13, 0x00, 0x00, 0x00, // addl  $(msg-1b), %eax
        0x89, 0x44, 0x24, 0x04, // movl  %eax, 4(%esp)
        0xb8, 0x08, 0x00, 0x00, 0x00, // movl  $8, %eax   EXITS
        0xcd, 0x40, // int   $64
        0xeb, 0xfe, // jmp   .
    };
    comptime std.debug.assert(code.len == 8 + 0x13);
    const bytes = try image(std.testing.allocator, .i386, &(code ++ exits_msg.*));
    defer std.testing.allocator.free(bytes);
    try expectAll(.i386, bytes, exits_result);
}

fn expectFault(arch: aout.Arch, text: []const u8, pc_off: u64) !void {
    const bytes = try image(std.testing.allocator, arch, text);
    defer std.testing.allocator.free(bytes);
    var buf: [128]u8 = undefined;
    const pc = aout.layout(arch).utzero + arch.headerSize() + pc_off;
    try expectAll(arch, bytes, .{
        .status = try std.fmt.bufPrint(&buf, "killed \"sys: trap: fault read addr=0x0 pc=0x{x}\"", .{pc}),
        .out = "",
        // The trace dumps the fault (`dumpFault` in src/machine.zig).
        .trace = "h9: fault: read addr=0x0 ",
        .trace_prefix = true,
    });
}

test "fault on unmapped memory arm64" {
    try expectFault(.arm64, &words(&.{
        0xd2800001, // mov  x1, #0
        0xf9400022, // ldr  x2, [x1]
    }), 4);
}

test "fault on unmapped memory amd64" {
    try expectFault(.amd64, &[_]u8{
        0x31, 0xc9, // xorl  %ecx, %ecx
        0x48, 0x8b, 0x01, // movq  (%rcx), %rax
    }, 2);
}

test "fault on unmapped memory 386 [i386]" {
    try expectFault(.i386, &[_]u8{
        0x31, 0xc9, // xorl  %ecx, %ecx
        0x8b, 0x01, // movl  (%ecx), %eax
    }, 2);
}

/// Runs `text`, which ends in a breakpoint instruction at `bp_off`: the
/// vCPU exits with `.breakpoint`, the PC left at a BRK and past an INT3
/// (`pc_off`), and a process with no debugger or note handler dies with
/// `sys: breakpoint` (design/epoch-0/self-host.md).
fn expectBreakpoint(arch: aout.Arch, text: []const u8, pc_off: u64) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const bytes = try image(gpa, arch, text);
    defer gpa.free(bytes);
    const pc = aout.layout(arch).utzero + arch.headerSize() + pc_off;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .sud, .hcpu }) |kind| {
        var b = engine.create(gpa, io, kind, .{ .arch = arch }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer b.destroy();
        const as = try b.newAddressSpace();
        defer as.destroy();
        var img = try h9.loader.load(gpa, b, as, bytes, &.{"brk"}, 1, null);
        defer img.space.release(as);
        try prefault(&img);
        var v = try b.createVcpu();
        defer v.destroy();
        try v.setAddressSpace(as);
        var u: engine.Ureg = .initExec(arch, img.entry, img.sp, img.tos);
        v.setUreg(&u);
        errdefer std.debug.print("engine {t}, {t} binary\n", .{ kind, arch });
        try std.testing.expectEqual(engine.Exit.breakpoint, try v.run());
        v.getUreg(&u);
        try std.testing.expectEqual(pc, u.pc());
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    try expectAll(arch, bytes, .{
        .status = try std.fmt.bufPrint(&buf, "killed \"sys: breakpoint pc=0x{x}\"", .{pc}),
        .out = "",
        .trace = "",
    });
}

test "BRK exits as a breakpoint on every engine [self-host]" {
    try expectBreakpoint(.arm64, &words(&.{
        0xd503201f, // nop
        0xd4200000, // brk  #0 (libmach's bpinst64)
    }), 4);
    try expectBreakpoint(.amd64, &[_]u8{
        0x90, // nop
        0xcc, // int3
        0xeb, 0xfe, // jmp  .
    }, 2);
    try expectBreakpoint(.i386, &[_]u8{
        0x90, // nop
        0xcc, // int3
        0xeb, 0xfe, // jmp  .
    }, 2);
}

/// Loops until kicked from another thread; `run` must return `.interrupted`.
fn expectKick(arch: aout.Arch, text: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const bytes = try image(gpa, arch, text);
    defer gpa.free(bytes);
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var b = engine.create(gpa, io, kind, .{ .arch = arch }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer b.destroy();
        const as = try b.newAddressSpace();
        defer as.destroy();
        var img = try h9.loader.load(gpa, b, as, bytes, &.{"spin"}, 1, null);
        defer img.space.release(as);
        try prefault(&img);
        var v = try b.createVcpu();
        defer v.destroy();
        try v.setAddressSpace(as);
        var u: engine.Ureg = .initExec(arch, img.entry, img.sp, img.tos);
        v.setUreg(&u);

        const Kicker = struct {
            fn run(vc: *engine.Vcpu, i: std.Io) void {
                std.Io.sleep(i, .fromMilliseconds(50), .awake) catch {};
                vc.kick();
            }
        };
        const t = try std.Thread.spawn(.{}, Kicker.run, .{ &v, io });
        const exit = v.run();
        t.join();
        errdefer std.debug.print("engine {t}, {t} binary\n", .{ kind, arch });
        try std.testing.expectEqual(engine.Exit.interrupted, try exit);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "kick interrupts a running vcpu arm64" {
    try expectKick(.arm64, &words(&.{0x14000000})); // b .
}

test "kick interrupts a running vcpu amd64" {
    try expectKick(.amd64, &[_]u8{ 0xeb, 0xfe }); // jmp .
}

test "kick interrupts a running vcpu 386 [i386]" {
    try expectKick(.i386, &[_]u8{ 0xeb, 0xfe }); // jmp .
}

/// Kicks with no delay, many times over, so some kicks land while `run` is
/// starting. Every run must still return `.interrupted`; a lost kick hangs.
fn expectKickRace(arch: aout.Arch, text: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const bytes = try image(gpa, arch, text);
    defer gpa.free(bytes);
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var b = engine.create(gpa, io, kind, .{ .arch = arch }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer b.destroy();
        const as = try b.newAddressSpace();
        defer as.destroy();
        var img = try h9.loader.load(gpa, b, as, bytes, &.{"spin"}, 1, null);
        defer img.space.release(as);
        try prefault(&img);
        var v = try b.createVcpu();
        defer v.destroy();
        try v.setAddressSpace(as);
        const u: engine.Ureg = .initExec(arch, img.entry, img.sp, img.tos);

        const Kicker = struct {
            fn run(vc: *engine.Vcpu, go: *std.atomic.Value(u32), n: u32) void {
                for (0..n) |i| {
                    while (go.load(.acquire) <= i) std.atomic.spinLoopHint();
                    vc.kick();
                }
            }
        };
        const rounds = 200;
        var go: std.atomic.Value(u32) = .init(0);
        const t = try std.Thread.spawn(.{}, Kicker.run, .{ &v, &go, rounds });
        defer t.join();
        errdefer std.debug.print("engine {t}, {t} binary\n", .{ kind, arch });
        for (0..rounds) |_| {
            v.setUreg(&u);
            _ = go.fetchAdd(1, .release);
            try std.testing.expectEqual(engine.Exit.interrupted, try v.run());
        }
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a kick racing the start of a run isn't lost arm64" {
    try expectKickRace(.arm64, &words(&.{0x14000000})); // b .
}

test "a kick racing the start of a run isn't lost amd64" {
    try expectKickRace(.amd64, &[_]u8{ 0xeb, 0xfe }); // jmp .
}

test "a kick racing the start of a run isn't lost 386 [i386]" {
    try expectKickRace(.i386, &[_]u8{ 0xeb, 0xfe }); // jmp .
}

/// Runs `bytes` as a machine with `pol` on every engine that can, and
/// returns the statuses.
fn runPolicy(arch: aout.Arch, bytes: []const u8, pol: h9.Policy, want: []const u8) !void {
    const gpa = std.testing.allocator;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = arch,
            .policy = pol,
            .stdio = .{ .out = &out.writer, .err = &out.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .bytes = bytes }, &.{"t"});
        errdefer std.debug.print("engine {t}, {t} binary\n", .{ kind, arch });
        try std.testing.expectEqualStrings(want, switch (status) {
            .exited => |s| s,
            .killed => |s| s,
        });
        try std.testing.expect(!m.stuck);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a timeout stops a spinning process arm64" {
    const bytes = try image(std.testing.allocator, .arm64, &words(&.{0x14000000})); // b .
    defer std.testing.allocator.free(bytes);
    try runPolicy(.arm64, bytes, .{ .timeout_ns = 100 * std.time.ns_per_ms }, "h9: timeout");
}

test "a timeout stops a spinning process amd64" {
    const bytes = try image(std.testing.allocator, .amd64, &[_]u8{ 0xeb, 0xfe }); // jmp .
    defer std.testing.allocator.free(bytes);
    try runPolicy(.amd64, bytes, .{ .timeout_ns = 100 * std.time.ns_per_ms }, "h9: timeout");
}

test "a timeout interrupts sleep arm64" {
    // sleep(100000), then spin.
    const code = words(&.{
        0xd10083ff, // sub  sp, sp, #32
        0xd290d401, // mov  x1, #0x86a0
        0xf2a00021, // movk x1, #1, lsl #16
        0xf90007e1, // str  x1, [sp, #8]
        0xd2800220, // mov  x0, #17   SLEEP
        0xd4000001, // svc  #0
        0x14000000, // b    .
    });
    const img = try image(std.testing.allocator, .arm64, &code);
    defer std.testing.allocator.free(img);
    try runPolicy(.arm64, img, .{ .timeout_ns = 100 * std.time.ns_per_ms }, "h9: timeout");
}

/// Runs `bytes` on every engine that can, with the default executors and
/// with one, and checks the status (prefix) and output.
fn expectNotes(arch: aout.Arch, bytes: []const u8, want_status: []const u8, want_out: []const u8) !void {
    const gpa = std.testing.allocator;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| for ([_]?u32{ null, 1 }) |cpus| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = arch,
            .policy = .{ .timeout_ns = 10 * std.time.ns_per_s, .cpus = cpus },
            .stdio = .{ .out = &out.writer, .err = &err.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .bytes = bytes }, &.{"t"});
        errdefer std.debug.print("engine {t}, {t} binary, cpus {?d}\n", .{ kind, arch, cpus });
        var sb: [300]u8 = undefined;
        const got = switch (status) {
            .exited => |t| try std.fmt.bufPrint(&sb, "exited {s}", .{t}),
            .killed => |t| try std.fmt.bufPrint(&sb, "killed {s}", .{t}),
        };
        if (!std.mem.startsWith(u8, got, want_status)) {
            std.debug.print("status: want prefix \"{s}\", got \"{s}\"\n", .{ want_status, got });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqualStrings(want_out, out.written());
        ran += 1;
    };
    if (ran == 0) return error.SkipZigTest;
}

/// notify(handler); a bad syscall, whose note the handler catches: it
/// writes the note's first 17 bytes to fd 1 and calls noted(NCONT), and
/// the program carries on after the syscall to exits(nil). With
/// `with_handler` false, the notify is skipped (its svc becomes a nop).
fn noteProgramArm64(comptime with_handler: bool) [26 * 4]u8 {
    return words(&.{
        0xd100c3ff, // sub  sp, sp, #48
        0x10000141, // adr  x1, handler
        0xf90007e1, // str  x1, [sp, #8]
        0xd2800380, // mov  x0, #28           NOTIFY
        if (with_handler) 0xd4000001 else 0xd503201f, // svc #0 (or nop)
        0xd2800c60, // mov  x0, #99           no such call
        0xd4000001, // svc  #0
        0xf90007ff, // str  xzr, [sp, #8]     exits(nil)
        0xd2800100, // mov  x0, #8            EXITS
        0xd4000001, // svc  #0
        0x14000000, // b    .
        // handler(ureg, msg): msg is at sp+16.
        0xf9400be2, // ldr  x2, [sp, #16]
        0xd100c3ff, // sub  sp, sp, #48
        0xd2800021, // mov  x1, #1
        0xf90007e1, // str  x1, [sp, #8]      fd 1
        0xf9000be2, // str  x2, [sp, #16]     buf = msg
        0xd2800223, // mov  x3, #17
        0xf9000fe3, // str  x3, [sp, #24]     len
        0x92800004, // mov  x4, #-1
        0xf90013e4, // str  x4, [sp, #32]     offset
        0xd2800660, // mov  x0, #51           PWRITE
        0xd4000001, // svc  #0
        0xf90007ff, // str  xzr, [sp, #8]     NCONT
        0xd28003a0, // mov  x0, #29           NOTED
        0xd4000001, // svc  #0
        0x14000000, // b    .
    });
}

test "a note handler catches a note and noted(NCONT) resumes arm64" {
    const img = try image(std.testing.allocator, .arm64, &noteProgramArm64(true));
    defer std.testing.allocator.free(img);
    try expectNotes(.arm64, img, "exited ", "sys: bad sys call");
}

test "an unhandled note kills the process with the note and pc arm64" {
    const img = try image(std.testing.allocator, .arm64, &noteProgramArm64(false));
    defer std.testing.allocator.free(img);
    try expectNotes(.arm64, img, "killed sys: bad sys call pc=0x", "");
}

test "a note handler catches a note and noted(NCONT) resumes amd64" {
    // As noteProgramArm64; the handler's msg is at sp+16, its Ureg in BP.
    const code = [_]u8{
        0x48, 0x83, 0xec, 0x30, // subq  $0x30, %rsp
        0x48, 0x8d, 0x05, 0x25, 0x00, 0x00, 0x00, // leaq  handler(%rip), %rax
        0x48, 0x89, 0x44, 0x24, 0x08, // movq  %rax, 8(%rsp)
        0xbd, 0x1c, 0x00, 0x00, 0x00, // movl  $28, %ebp          NOTIFY
        0x0f, 0x05, // syscall
        0xbd, 0x63, 0x00, 0x00, 0x00, // movl  $99, %ebp          no such call
        0x0f, 0x05, // syscall
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)
        0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
        0x0f, 0x05, // syscall
        0xeb, 0xfe, // jmp   .
        // handler:
        0x48, 0x8b, 0x54, 0x24, 0x10, // movq  16(%rsp), %rdx     msg
        0x48, 0x83, 0xec, 0x30, // subq  $0x30, %rsp
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x01, 0x00, 0x00, 0x00, // movq  $1, 8(%rsp)
        0x48, 0x89, 0x54, 0x24, 0x10, // movq  %rdx, 16(%rsp)
        0x48, 0xc7, 0x44, 0x24, 0x18, 0x11, 0x00, 0x00, 0x00, // movq  $17, 24(%rsp)
        0x48, 0xc7, 0x44, 0x24, 0x20, 0xff, 0xff, 0xff, 0xff, // movq  $-1, 32(%rsp)
        0xbd, 0x33, 0x00, 0x00, 0x00, // movl  $51, %ebp          PWRITE
        0x0f, 0x05, // syscall
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq  $0, 8(%rsp)  NCONT
        0xbd, 0x1d, 0x00, 0x00, 0x00, // movl  $29, %ebp          NOTED
        0x0f, 0x05, // syscall
        0xeb, 0xfe, // jmp   .
    };
    comptime std.debug.assert(code[48] == 0x48 and code[49] == 0x8b); // handler at 0x30
    const img = try image(std.testing.allocator, .amd64, &code);
    defer std.testing.allocator.free(img);
    try expectNotes(.amd64, img, "exited ", "sys: bad sys call");
}

/// As noteProgramArm64, for 386: the handler finds its Ureg at SP+4 and
/// the note at SP+8, with no register carrying either.
fn noteProgramI386(comptime with_handler: bool) [0x74]u8 {
    return .{
        0x83, 0xec, 0x20, // subl  $0x20, %esp
        0xe8, 0x00, 0x00, 0x00, 0x00, // call  1f
        0x58, // 1: popl  %eax
        0x05, 0x29, 0x00, 0x00, 0x00, // addl  $(handler-1b), %eax
        0x89, 0x44, 0x24, 0x04, // movl  %eax, 4(%esp)
        0xb8, 0x1c, 0x00, 0x00, 0x00, // movl  $28, %eax          NOTIFY
    } ++ (if (with_handler) [2]u8{ 0xcd, 0x40 } else [2]u8{ 0x90, 0x90 }) ++ .{ // int $64 (or nops)
        0xb8, 0x63, 0x00, 0x00, 0x00, // movl  $99, %eax          no such call
        0xcd, 0x40, // int   $64
        0xc7, 0x44, 0x24, 0x04, 0x00, 0x00, 0x00, 0x00, // movl  $0, 4(%esp)        exits(nil)
        0xb8, 0x08, 0x00, 0x00, 0x00, // movl  $8, %eax           EXITS
        0xcd, 0x40, // int   $64
        0xeb, 0xfe, // jmp   .
        // handler (0x31):
        0x8b, 0x54, 0x24, 0x08, // movl  8(%esp), %edx       msg
        0x83, 0xec, 0x20, // subl  $0x20, %esp
        0xc7, 0x44, 0x24, 0x04, 0x01, 0x00, 0x00, 0x00, // movl  $1, 4(%esp)        fd 1
        0x89, 0x54, 0x24, 0x08, // movl  %edx, 8(%esp)      buf = msg
        0xc7, 0x44, 0x24, 0x0c, 0x11, 0x00, 0x00, 0x00, // movl  $17, 12(%esp)      len
        0xc7, 0x44, 0x24, 0x10, 0xff, 0xff, 0xff, 0xff, // movl  $-1, 16(%esp)      offset (low)
        0xc7, 0x44, 0x24, 0x14, 0xff, 0xff, 0xff, 0xff, // movl  $-1, 20(%esp)      offset (high)
        0xb8, 0x33, 0x00, 0x00, 0x00, // movl  $51, %eax          PWRITE
        0xcd, 0x40, // int   $64
        0xc7, 0x44, 0x24, 0x04, 0x00, 0x00, 0x00, 0x00, // movl  $0, 4(%esp)        NCONT
        0xb8, 0x1d, 0x00, 0x00, 0x00, // movl  $29, %eax          NOTED
        0xcd, 0x40, // int   $64
        0xeb, 0xfe, // jmp   .
    };
}

test "a note handler catches a note and noted(NCONT) resumes 386 [i386]" {
    const img = try image(std.testing.allocator, .i386, &noteProgramI386(true));
    defer std.testing.allocator.free(img);
    try expectNotes(.i386, img, "exited ", "sys: bad sys call");
}

test "an unhandled note kills the process with the note and pc 386 [i386]" {
    const img = try image(std.testing.allocator, .i386, &noteProgramI386(false));
    defer std.testing.allocator.free(img);
    try expectNotes(.i386, img, "killed sys: bad sys call pc=0x", "");
}

test "noted outside a handler fails, and a fault's note reaches the handler arm64" {
    // noted(NCONT) with no note fails and returns -1; then a fault on
    // address 0, which the handler from notify ends with noted(NDFLT).
    const code = words(&.{
        0xd100c3ff, // sub  sp, sp, #48
        0xf90007ff, // str  xzr, [sp, #8]     NCONT
        0xd28003a0, // mov  x0, #29           NOTED
        0xd4000001, // svc  #0
        0xb100041f, // cmn  x0, #1
        0x54000040, // b.eq +8
        0x14000000, // b    .                 (noted didn't fail)
        0x100000c1, // adr  x1, handler (+24)
        0xf90007e1, // str  x1, [sp, #8]
        0xd2800380, // mov  x0, #28           NOTIFY
        0xd4000001, // svc  #0
        0xf940001f, // ldr  xzr, [x0]         fault (x0 = 0)
        0x14000000, // b    .
        // handler: noted(NDFLT)
        0xd100c3ff, // sub  sp, sp, #48
        0xd2800021, // mov  x1, #1
        0xf90007e1, // str  x1, [sp, #8]      NDFLT
        0xd28003a0, // mov  x0, #29           NOTED
        0xd4000001, // svc  #0
        0x14000000, // b    .
    });
    const img = try image(std.testing.allocator, .arm64, &code);
    defer std.testing.allocator.free(img);
    try expectNotes(.arm64, img, "killed sys: trap: fault read addr=0x0 pc=0x", "");
}

/// A console input that blocks until cancelled, then gives `after` once.
const BlockingInput = struct {
    io: std.Io,
    after: []const u8,
    cancelled: std.atomic.Value(u32) = .init(0),
    served: bool = false,
    reads: std.atomic.Value(u32) = .init(0),
    interface: std.Io.Reader,

    fn init(b: *BlockingInput, io: std.Io, after: []const u8, buf: []u8) void {
        b.* = .{ .io = io, .after = after, .interface = .{ .vtable = &.{ .stream = stream }, .buffer = buf, .seek = 0, .end = 0 } };
    }

    fn stream(r: *std.Io.Reader, w: *std.Io.Writer, limit: std.Io.Limit) std.Io.Reader.StreamError!usize {
        const b: *BlockingInput = @alignCast(@fieldParentPtr("interface", r));
        _ = b.reads.fetchAdd(1, .release);
        if (b.cancelled.load(.acquire) != 0) {
            if (b.served) return error.EndOfStream;
            b.served = true;
            return w.write(limit.sliceConst(b.after)) catch error.WriteFailed;
        }
        b.io.futexWaitUncancelable(u32, &b.cancelled.raw, 0);
        return error.ReadFailed;
    }

    fn cancel(ctx: *anyopaque, _: std.Thread) void {
        const b: *BlockingInput = @ptrCast(@alignCast(ctx));
        b.cancelled.store(1, .release);
        b.io.futexWake(u32, &b.cancelled.raw, 1);
    }

    fn reset(_: *anyopaque) void {}
};

/// pread(0, buf, 16, -1), then write what it read to fd 1 and exit.
const read_echo_arm64 = words(&.{
    0xd10103ff, // sub  sp, sp, #64
    0xf90007ff, // str  xzr, [sp, #8]     fd 0
    0x9100c3e1, // add  x1, sp, #48
    0xf9000be1, // str  x1, [sp, #16]     buf
    0xd2800202, // mov  x2, #16
    0xf9000fe2, // str  x2, [sp, #24]     len
    0x92800003, // mov  x3, #-1
    0xf90013e3, // str  x3, [sp, #32]     offset
    0xd2800640, // mov  x0, #50           PREAD
    0xd4000001, // svc  #0
    0xf9000fe0, // str  x0, [sp, #24]     len = bytes read
    0xd2800021, // mov  x1, #1
    0xf90007e1, // str  x1, [sp, #8]      fd 1
    0xd2800660, // mov  x0, #51           PWRITE
    0xd4000001, // svc  #0
    0xf90007ff, // str  xzr, [sp, #8]     exits(nil)
    0xd2800100, // mov  x0, #8            EXITS
    0xd4000001, // svc  #0
    0x14000000, // b    .
});

test "a timeout interrupts a console read, and its reader thread is cancelled" {
    const gpa = std.testing.allocator;
    const img = try image(gpa, .arm64, &read_echo_arm64);
    defer gpa.free(img);
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var in_buf: [64]u8 = undefined;
        var in: BlockingInput = undefined;
        in.init(std.testing.io, "", &in_buf);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = .arm64,
            .policy = .{ .timeout_ns = 100 * std.time.ns_per_ms },
            .stdio = .{
                .in = &in.interface,
                .in_cancel = .{ .ctx = &in, .func = BlockingInput.cancel, .reset = BlockingInput.reset },
                .out = &out.writer,
                .err = &out.writer,
            },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        errdefer std.debug.print("engine {t}\n", .{kind});
        const status = try m.run(.{ .bytes = img }, &.{"t"});
        try std.testing.expectEqualStrings("h9: timeout", status.killed);
        try std.testing.expect(!m.stuck);
        try std.testing.expect(in.reads.load(.acquire) >= 1);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a console read returns input from the reader thread, and a later run sees EOF" {
    const gpa = std.testing.allocator;
    const img = try image(gpa, .arm64, &read_echo_arm64);
    defer gpa.free(img);
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var src: std.Io.Reader = .fixed("one\ntwo\n");
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = .arm64,
            .stdio = .{ .in = &src, .out = &out.writer, .err = &out.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        errdefer std.debug.print("engine {t}\n", .{kind});
        // A fixed reader gives everything in one read; the guest reads 16
        // bytes, so a second run gets EOF and writes nothing.
        _ = try m.run(.{ .bytes = img }, &.{"t"});
        try std.testing.expectEqualStrings("one\ntwo\n", out.written());
        _ = try m.run(.{ .bytes = img }, &.{"t"});
        try std.testing.expectEqualStrings("one\ntwo\n", out.written());
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "the memory cap is exact" {
    const bytes = try image(std.testing.allocator, .arm64, &hello.arm64_text);
    defer std.testing.allocator.free(bytes);
    // The text page and the stack's first 68 KiB don't fit in 64 KiB (on
    // HVF, the kernel's page tables count too).
    const gpa = std.testing.allocator;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = .arm64,
            .policy = .{ .memory = 64 << 10 },
            .stdio = .{ .out = &out.writer, .err = &out.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        try std.testing.expectError(error.OutOfGuestMemory, m.run(.{ .bytes = bytes }, &.{"hello"}));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

/// Fills an image's text and the top of its stack, which a process's
/// faults would (src/segment.zig), for the cases that run a vCPU on its
/// address space with no process around it.
fn prefault(img: *const h9.loader.Image) !void {
    const l = aout.layout(img.arch);
    try img.space.touch(l.utzero, engine.page_size, false);
    try img.space.touch(img.sp & ~@as(u64, engine.page_size - 1), l.ustktop - (img.sp & ~@as(u64, engine.page_size - 1)), true);
}

/// Runs `f(engine)` on each engine that can run arm64 here.
fn eachEngine(comptime f: fn (engine.Engine) anyerror!void) !void {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var b = engine.create(std.testing.allocator, std.testing.io, kind, .{ .arch = .arm64, .memory = 64 << 20 }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer b.destroy();
        errdefer std.debug.print("engine {t}\n", .{kind});
        try f(b);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

/// The byte at `va` as the process's syscalls see it, filling the page
/// if it's mapped but not yet touched; null if nothing maps it.
fn byteAt(sp: *const segment.Space, va: u64) ?u8 {
    var b: [1]u8 = undefined;
    sp.read(va, &b) catch return null;
    return b[0];
}

fn setByte(sp: *const segment.Space, va: u64, v: u8) void {
    sp.write(va, &.{v}) catch unreachable;
}

/// Loads hello into `as`, for the segment tests below.
fn loadHello(b: engine.Engine, as: engine.AddressSpace) !h9.loader.Image {
    const gpa = std.testing.allocator;
    const bytes = try image(gpa, .arm64, &hello.arm64_text);
    defer gpa.free(bytes);
    return h9.loader.load(gpa, b, as, bytes, &.{"hello"}, 1, null);
}

const segment = h9.segment;

test "segments: fork shares text, copies the stack, and shares data only with RFMEM" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            // hello has no data or bss, so give it some.
            const data = s.brkTop();
            try s.brk(io, data + engine.page_size);
            const sp = img.sp;
            setByte(s, data, 1);
            setByte(s, sp, 1);

            for ([_]bool{ false, true }) |share| {
                const cas = try b.newAddressSpace();
                defer cas.destroy();
                var c = try s.fork(cas, share);
                defer c.release(cas);
                try std.testing.expectEqual(share, s.mm == c.mm);
                try std.testing.expect(s.stack != c.stack);
                // The child sees the parent's memory at fork time...
                try std.testing.expectEqual(@as(?u8, 1), byteAt(&c, data));
                try std.testing.expectEqual(@as(?u8, 1), byteAt(&c, sp));
                // ...and then only what's shared follows the other.
                setByte(&c, data, 2);
                setByte(&c, sp, 2);
                try std.testing.expectEqual(@as(?u8, if (share) 2 else 1), byteAt(s, data));
                try std.testing.expectEqual(@as(?u8, 1), byteAt(s, sp));
                setByte(s, data, 1);
                // A shared break is the same in both.
                const top = s.brkTop();
                const far = top + (1 << 20);
                try c.brk(io, far + 1);
                try std.testing.expectEqual(share, byteAt(s, far) != null);
                try std.testing.expectEqual(@as(?u8, 0), byteAt(&c, far));
                // 9front won't shrink a segment others share.
                if (share) try std.testing.expectError(error.InUse, c.brk(io, top)) else try c.brk(io, top);
            }
        }
    }.f);
}

test "segments: brk grows and shrinks, and memory above the break is zeroed" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            const base = s.brkTop();
            try std.testing.expectEqual(@as(?u8, null), byteAt(s, base));

            for (1..9) |i| try s.brk(io, base + i * 100);
            try std.testing.expectEqual(base + engine.page_size, s.brkTop());
            try s.brk(io, base + (1 << 20) + 1);
            try std.testing.expectEqual(base + (1 << 20) + engine.page_size, s.brkTop());
            // Nothing's allocated until it's touched.
            try std.testing.expect(s.bytes() < 1 << 20);
            setByte(s, base + 10, 7);
            setByte(s, base + (1 << 20), 7);

            try s.brk(io, base);
            try std.testing.expectEqual(base, s.brkTop());
            try std.testing.expectEqual(@as(?u8, null), byteAt(s, base));
            try s.brk(io, base + (1 << 20) + 1);
            try std.testing.expectEqual(@as(?u8, 0), byteAt(s, base + 10));
            try std.testing.expectEqual(@as(?u8, 0), byteAt(s, base + (1 << 20)));

            try std.testing.expectError(error.NoVmem, s.brk(io, base - 1));
            try std.testing.expectError(error.NoVmem, s.brk(io, s.floor() + 1));
            try std.testing.expectError(error.NoVmem, s.brk(io, std.math.maxInt(u64)));
        }
    }.f);
}

test "segments: the stack is its whole 16 MiB, with pages on first touch" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            const l = aout.layout(.arm64);
            const before = s.bytes();
            const deep = l.ustktop - (8 << 20);
            try std.testing.expectEqual(@as(?u8, 0), byteAt(s, deep));
            try std.testing.expectEqual(@as(?u8, 0), byteAt(s, s.floor()));
            try std.testing.expect(s.bytes() > before);
            try std.testing.expect(s.writable(s.floor(), 8));
            try std.testing.expectEqual(@as(?u8, null), byteAt(s, s.floor() - 1));
            try std.testing.expectEqual(@as(?u8, null), byteAt(s, l.ustktop));
        }
    }.f);
}

test "segments: releasing a process's segments frees its memory" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            // 64 MiB of guest memory, so 200 processes' worth only fits if
            // each one's pages come back.
            for (0..200) |_| {
                const as = try b.newAddressSpace();
                defer as.destroy();
                var img = try loadHello(b, as);
                defer img.space.release(as);
                const s = &img.space;
                try s.brk(io, s.brkTop() + (1 << 20));
                try s.touch(s.brkTop() - (1 << 20), 1 << 20, true);
                try s.touch(img.sp - (1 << 20), 1 << 20, true);
                const cas = try b.newAddressSpace();
                defer cas.destroy();
                var c = try s.fork(cas, false);
                // The child's writes copy what they touch.
                try c.touch(img.sp - (1 << 20), 1 << 20, true);
                c.release(cas);
            }
        }
    }.f);
}


// A syscall returns with the registers 9front's doesn't preserve zeroed,
// as its forkret leaves them, so a program that wrongly keeps a value in
// one fails here as it would on 9front, and not only there: sleep(0) is
// made with each of them set to 1, and the ones that survive set to
// markers. The program exits cleanly only if all of the first are 0 and
// the markers are intact.
const clobber_result: Result = .{ .status = "exited \"\"", .out = "", .trace = "1 sleep 0 = 0\n1 exits \"\"\n" };

test "a syscall zeroes BX, DX, SI, DI, R8 to R10, R12, R13, and BP, and keeps R14 and R15 amd64" {
    const code = [_]u8{
        0x48, 0x83, 0xec, 0x20, // subq $0x20, %rsp
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq $0x0, 0x8(%rsp)
        0xbb, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %ebx
        0xba, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %edx
        0xbe, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %esi
        0xbf, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %edi
        0x41, 0xb8, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %r8d
        0x41, 0xb9, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %r9d
        0x41, 0xba, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %r10d
        0x41, 0xbc, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %r12d
        0x41, 0xbd, 0x01, 0x00, 0x00, 0x00, // movl $0x1, %r13d
        0x41, 0xbe, 0x4e, 0x00, 0x00, 0x00, // movl $0x4e, %r14d
        0x41, 0xbf, 0x4f, 0x00, 0x00, 0x00, // movl $0x4f, %r15d
        0xbd, 0x11, 0x00, 0x00, 0x00, // movl $0x11, %ebp
        0x0f, 0x05, // syscall
        0x48, 0x09, 0xd8, // orq %rbx, %rax
        0x48, 0x09, 0xd0, // orq %rdx, %rax
        0x48, 0x09, 0xf0, // orq %rsi, %rax
        0x48, 0x09, 0xf8, // orq %rdi, %rax
        0x4c, 0x09, 0xc0, // orq %r8, %rax
        0x4c, 0x09, 0xc8, // orq %r9, %rax
        0x4c, 0x09, 0xd0, // orq %r10, %rax
        0x4c, 0x09, 0xe0, // orq %r12, %rax
        0x4c, 0x09, 0xe8, // orq %r13, %rax
        0x48, 0x09, 0xe8, // orq %rbp, %rax
        0x75, 0x1c, // jne bad
        0x49, 0x83, 0xfe, 0x4e, // cmpq $0x4e, %r14
        0x75, 0x16, // jne bad
        0x49, 0x83, 0xff, 0x4f, // cmpq $0x4f, %r15
        0x75, 0x10, // jne bad
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq $0x0, 0x8(%rsp)
        0xbd, 0x08, 0x00, 0x00, 0x00, // movl $0x8, %ebp
        0x0f, 0x05, // syscall
        // bad:
        0x48, 0x8b, 0x04, 0x25, 0x00, 0x00, 0x00, 0x00, // movq 0x0, %rax
    };
    const bytes = try image(std.testing.allocator, .amd64, &code);
    defer std.testing.allocator.free(bytes);
    try expectAll(.amd64, bytes, clobber_result);
}

test "a syscall zeroes X1 to X17 and keeps X18 to X25 arm64" {
    const code = words(&.{
        0xd10083ff, // sub sp, sp, #0x20
        0xf90007ff, // str xzr, [sp, #0x8]
        0xd2800021, // mov x1, #0x1
        0xd2800022, // mov x2, #0x1
        0xd2800023, // mov x3, #0x1
        0xd2800024, // mov x4, #0x1
        0xd2800025, // mov x5, #0x1
        0xd2800026, // mov x6, #0x1
        0xd2800027, // mov x7, #0x1
        0xd2800028, // mov x8, #0x1
        0xd2800029, // mov x9, #0x1
        0xd280002a, // mov x10, #0x1
        0xd280002b, // mov x11, #0x1
        0xd280002c, // mov x12, #0x1
        0xd280002d, // mov x13, #0x1
        0xd280002e, // mov x14, #0x1
        0xd280002f, // mov x15, #0x1
        0xd2800030, // mov x16, #0x1
        0xd2800031, // mov x17, #0x1
        0xd2800a52, // mov x18, #0x52
        0xd2800b39, // mov x25, #0x59
        0xd2800220, // mov x0, #0x11
        0xd4000001, // svc #0
        0xaa010000, // orr x0, x0, x1
        0xaa020000, // orr x0, x0, x2
        0xaa030000, // orr x0, x0, x3
        0xaa040000, // orr x0, x0, x4
        0xaa050000, // orr x0, x0, x5
        0xaa060000, // orr x0, x0, x6
        0xaa070000, // orr x0, x0, x7
        0xaa080000, // orr x0, x0, x8
        0xaa090000, // orr x0, x0, x9
        0xaa0a0000, // orr x0, x0, x10
        0xaa0b0000, // orr x0, x0, x11
        0xaa0c0000, // orr x0, x0, x12
        0xaa0d0000, // orr x0, x0, x13
        0xaa0e0000, // orr x0, x0, x14
        0xaa0f0000, // orr x0, x0, x15
        0xaa100000, // orr x0, x0, x16
        0xaa110000, // orr x0, x0, x17
        0xb5000100, // cbnz x0, bad
        0xf1014a5f, // cmp x18, #0x52
        0x540000c1, // b.ne bad
        0xf101673f, // cmp x25, #0x59
        0x54000081, // b.ne bad
        0xf90007ff, // str xzr, [sp, #0x8]
        0xd2800100, // mov x0, #0x8
        0xd4000001, // svc #0
        // bad:
        0xaa1f03e0, // mov x0, xzr
        0xf9400000, // ldr x0, [x0]
    });
    const bytes = try image(std.testing.allocator, .arm64, &code);
    defer std.testing.allocator.free(bytes);
    try expectAll(.arm64, bytes, clobber_result);
}

test "pooled vCPUs carry FP state, the thread pointer and fork across processes arm64" {
    // Forks four times (16 processes), then each sets d8 and TPIDR_EL0 from
    // its Tos pid and makes 2000 syscalls, on one or two executors, so
    // processes keep landing on vCPUs others last used. Each checks both registers at the end, and
    // faults if either is wrong.
    const code = words(&.{
        0xaa0003f7, // mov  x23, x0            Tos
        0xd10083ff, // sub  sp, sp, #32
        0xd2800098, // mov  x24, #4
        // fork:
        0xd2800281, // mov  x1, #0x14          RFPROC|RFFDG
        0xf90007e1, // str  x1, [sp, #8]
        0xd2800260, // mov  x0, #19            RFORK
        0xd4000001, // svc  #0
        0xf1000718, // subs x24, x24, #1
        0x54ffff61, // b.ne fork
        0xb94042f4, // ldr  w20, [x23, #64]    Tos.pid
        0x91019294, // add  x20, x20, #100
        0x9e670288, // fmov d8, x20
        0xd51bd054, // msr  tpidr_el0, x20
        0xd280fa15, // mov  x21, #2000
        // loop:
        0xf90007ff, // str  xzr, [sp, #8]
        0xd2800220, // mov  x0, #17            SLEEP(0)
        0xd4000001, // svc  #0
        0xf10006b5, // subs x21, x21, #1
        0x54ffff81, // b.ne loop
        0x9e660116, // fmov x22, d8
        0xeb1402df, // cmp  x22, x20
        0x540000c1, // b.ne bad
        0xd53bd056, // mrs  x22, tpidr_el0
        0xeb1402df, // cmp  x22, x20
        0x54000061, // b.ne bad
        0xf90007ff, // str  xzr, [sp, #8]      exits(nil)
        0x14000002, // b    exit
        // bad:
        0xf9400000, // ldr  x0, [x0]           x0 is 0: a fault kills it
        // exit:
        0xd2800100, // mov  x0, #8             EXITS
        0xd4000001, // svc  #0
    });
    try expectPooled(.arm64, &code);
}

test "pooled vCPUs carry FP state and fork across processes amd64" {
    // As the arm64 test, with xmm8, MXCSR, the x87 control word and ST0
    // (FS base isn't used by 9front binaries). A syscall zeroes RBX, RBP,
    // R12 and R13, as 9front's does, so the Tos and the counters live in
    // R14 and R15, and RBX is reloaded after the loop.
    const code = [_]u8{
        0x49, 0x89, 0xc7, // movq  %rax, %r15          Tos
        0x48, 0x83, 0xec, 0x20, // subq  $0x20, %rsp
        0x49, 0xc7, 0xc6, 0x04, 0x00, 0x00, 0x00, // movq  $4, %r14
        // fork:
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x14, 0x00, 0x00, 0x00, // movq $0x14, 8(%rsp)  RFPROC|RFFDG
        0xbd, 0x13, 0x00, 0x00, 0x00, // movl  $19, %ebp          RFORK
        0x0f, 0x05, // syscall
        0x49, 0xff, 0xce, // decq  %r14
        0x75, 0xeb, // jne   fork
        0x41, 0x8b, 0x5f, 0x40, // movl  64(%r15), %ebx     Tos.pid
        0x48, 0x83, 0xc3, 0x64, // addq  $100, %rbx
        0x66, 0x4c, 0x0f, 0x6e, 0xc3, // movq  %rbx, %xmm8
        0xc7, 0x44, 0x24, 0x10, 0x80, 0x7f, 0x00, 0x00, // movl $0x7f80, 16(%rsp)
        0x0f, 0xae, 0x54, 0x24, 0x10, // ldmxcsr 16(%rsp)          round down
        0x48, 0x89, 0x5c, 0x24, 0x18, // movq  %rbx, 24(%rsp)
        0xdf, 0x6c, 0x24, 0x18, // fildq 24(%rsp)           ST0 = pid+100
        0x66, 0xc7, 0x44, 0x24, 0x18, 0x7f, 0x0f, // movw  $0x0f7f, 24(%rsp)
        0xd9, 0x6c, 0x24, 0x18, // fldcw 24(%rsp)           truncate, extended
        0x49, 0xc7, 0xc6, 0xd0, 0x07, 0x00, 0x00, // movq  $2000, %r14
        // loop:
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq $0, 8(%rsp)
        0xbd, 0x11, 0x00, 0x00, 0x00, // movl  $17, %ebp          SLEEP(0)
        0x0f, 0x05, // syscall
        0x49, 0xff, 0xce, // decq  %r14
        0x75, 0xeb, // jne   loop
        0x41, 0x8b, 0x5f, 0x40, // movl  64(%r15), %ebx     Tos.pid again
        0x48, 0x83, 0xc3, 0x64, // addq  $100, %rbx
        0x66, 0x4c, 0x0f, 0x7e, 0xc1, // movq  %xmm8, %rcx
        0x48, 0x39, 0xd9, // cmpq  %rbx, %rcx
        0x75, 0x32, // jne   bad
        0x0f, 0xae, 0x5c, 0x24, 0x10, // stmxcsr 16(%rsp)
        0x81, 0x7c, 0x24, 0x10, 0x80, 0x7f, 0x00, 0x00, // cmpl $0x7f80, 16(%rsp)
        0x75, 0x23, // jne   bad
        0xd9, 0x7c, 0x24, 0x18, // fnstcw 24(%rsp)
        0x66, 0x81, 0x7c, 0x24, 0x18, 0x7f, 0x0f, // cmpw  $0x0f7f, 24(%rsp)
        0x75, 0x16, // jne   bad
        0xdf, 0x7c, 0x24, 0x18, // fistpq 24(%rsp)
        0x48, 0x39, 0x5c, 0x24, 0x18, // cmpq  %rbx, 24(%rsp)
        0x75, 0x0b, // jne   bad
        0x48, 0xc7, 0x44, 0x24, 0x08, 0x00, 0x00, 0x00, 0x00, // movq $0, 8(%rsp)  exits(nil)
        0xeb, 0x05, // jmp   exit
        // bad:
        0x31, 0xc0, // xorl  %eax, %eax
        0x48, 0x8b, 0x00, // movq  (%rax), %rax       a fault kills it
        // exit:
        0xbd, 0x08, 0x00, 0x00, 0x00, // movl  $8, %ebp           EXITS
        0x0f, 0x05, // syscall
    };
    try expectPooled(.amd64, &code);
}

test "pooled vCPUs carry FP state and fork across processes 386 [i386]" {
    // As the amd64 test, with xmm3, MXCSR, the x87 control word and ST0.
    // The Tos comes in AX, and its pid is at 48 with 4-byte pointers.
    const code = [_]u8{
        0x89, 0xc7, // movl  %eax, %edi          Tos
        0x83, 0xec, 0x20, // subl  $0x20, %esp
        0xbe, 0x04, 0x00, 0x00, 0x00, // movl  $4, %esi
        // fork:
        0xc7, 0x44, 0x24, 0x04, 0x14, 0x00, 0x00, 0x00, // movl  $0x14, 4(%esp)     RFPROC|RFFDG
        0xb8, 0x13, 0x00, 0x00, 0x00, // movl  $19, %eax          RFORK
        0xcd, 0x40, // int   $64
        0x4e, // decl  %esi
        0x75, 0xee, // jne   fork
        0x8b, 0x5f, 0x30, // movl  48(%edi), %ebx      Tos.pid
        0x83, 0xc3, 0x64, // addl  $100, %ebx
        0x89, 0x5c, 0x24, 0x10, // movl  %ebx, 16(%esp)
        0xdb, 0x44, 0x24, 0x10, // fildl 16(%esp)           ST0 = pid+100
        0x66, 0x0f, 0x6e, 0xdb, // movd  %ebx, %xmm3
        0xc7, 0x44, 0x24, 0x10, 0x80, 0x7f, 0x00, 0x00, // movl  $0x7f80, 16(%esp)
        0x0f, 0xae, 0x54, 0x24, 0x10, // ldmxcsr 16(%esp)          round down
        0x66, 0xc7, 0x44, 0x24, 0x10, 0x7f, 0x0f, // movw  $0x0f7f, 16(%esp)
        0xd9, 0x6c, 0x24, 0x10, // fldcw 16(%esp)           truncate, extended
        0xbd, 0xd0, 0x07, 0x00, 0x00, // movl  $2000, %ebp
        // loop:
        0xc7, 0x44, 0x24, 0x04, 0x00, 0x00, 0x00, 0x00, // movl  $0, 4(%esp)
        0xb8, 0x11, 0x00, 0x00, 0x00, // movl  $17, %eax          SLEEP(0)
        0xcd, 0x40, // int   $64
        0x4d, // decl  %ebp
        0x75, 0xee, // jne   loop
        0x66, 0x0f, 0x7e, 0xd9, // movd  %xmm3, %ecx
        0x39, 0xd9, // cmpl  %ebx, %ecx
        0x75, 0x30, // jne   bad
        0x0f, 0xae, 0x5c, 0x24, 0x10, // stmxcsr 16(%esp)
        0x81, 0x7c, 0x24, 0x10, 0x80, 0x7f, 0x00, 0x00, // cmpl  $0x7f80, 16(%esp)
        0x75, 0x21, // jne   bad
        0xd9, 0x7c, 0x24, 0x10, // fnstcw 16(%esp)
        0x66, 0x81, 0x7c, 0x24, 0x10, 0x7f, 0x0f, // cmpw  $0x0f7f, 16(%esp)
        0x75, 0x14, // jne   bad
        0xdb, 0x5c, 0x24, 0x10, // fistpl 16(%esp)
        0x39, 0x5c, 0x24, 0x10, // cmpl  %ebx, 16(%esp)
        0x75, 0x0a, // jne   bad
        0xc7, 0x44, 0x24, 0x04, 0x00, 0x00, 0x00, 0x00, // movl  $0, 4(%esp)        exits(nil)
        0xeb, 0x04, // jmp   exit
        // bad:
        0x31, 0xc0, // xorl  %eax, %eax
        0x8b, 0x00, // movl  (%eax), %eax       a fault kills it
        // exit:
        0xb8, 0x08, 0x00, 0x00, 0x00, // movl  $8, %eax           EXITS
        0xcd, 0x40, // int   $64
    };
    try expectPooled(.i386, &code);
}

/// Runs `code` on one executor and on two, so processes keep landing on
/// vCPUs others last used, on every engine that can, and expects a clean
/// exit.
fn expectPooled(arch: aout.Arch, code: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = try image(gpa, arch, code);
    defer gpa.free(bytes);
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| for ([_]u32{ 1, 2 }) |cpus| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = arch,
            .policy = .{ .cpus = cpus },
            .stdio = .{ .out = &out.writer, .err = &out.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .bytes = bytes }, &.{"t"});
        errdefer std.debug.print("engine {t}, {t}, cpus {d}\n", .{ kind, arch, cpus });
        var sb: [300]u8 = undefined;
        try std.testing.expectEqualStrings("exited ", switch (status) {
            .exited => |t| try std.fmt.bufPrint(&sb, "exited {s}", .{t}),
            .killed => |t| try std.fmt.bufPrint(&sb, "killed {s}", .{t}),
        });
        ran += 1;
    };
    if (ran == 0) return error.SkipZigTest;
}

/// Runs segattach fixture `text` (tests/fixtures/segattach) on every
/// engine that can, and checks its status and output. A `want_status`
/// ending in "pc=" is a fault note, matched up to the pc. `root`, if
/// given, is the guest's /.
fn expectSeg(text: []const u8, root: ?[]const u8, want_status: []const u8, want_out: []const u8) !void {
    return expectRun(text, root, 10 * std.time.ns_per_s, want_status, want_out);
}

/// `expectSeg`, with the machine's timeout.
fn expectRun(text: []const u8, root: ?[]const u8, timeout_ns: u64, want_status: []const u8, want_out: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = try image(gpa, .arm64, text);
    defer gpa.free(bytes);
    var ran: usize = 0;
    const root_mount = [1]h9.Machine.Mount{.{ .kind = .dir, .src = root orelse "" }};
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = .arm64,
            .mounts = if (root != null) &root_mount else &.{},
            .policy = .{ .timeout_ns = timeout_ns },
            .stdio = .{ .out = &out.writer, .err = &err.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .bytes = bytes }, &.{"t"});
        errdefer std.debug.print("engine {t}\n", .{kind});
        var sb: [300]u8 = undefined;
        const got = switch (status) {
            .exited => |t| try std.fmt.bufPrint(&sb, "exited {s}", .{t}),
            .killed => |t| try std.fmt.bufPrint(&sb, "killed {s}", .{t}),
        };
        if (std.mem.endsWith(u8, want_status, "pc=")) {
            if (!std.mem.startsWith(u8, got, want_status)) {
                std.debug.print("status: want prefix \"{s}\", got \"{s}\"\n", .{ want_status, got });
                return error.TestUnexpectedResult;
            }
        } else try std.testing.expectEqualStrings(want_status, got);
        try std.testing.expectEqualStrings(want_out, out.written());
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

/// Where segattach with va 0 puts the first segment on arm64: just below
/// the stack's 16 MiB.
const seg_low = "0x7fefef000";

test "a shared segment is the same pages in an rfork child [segattach]" {
    try expectSeg(@embedFile("seg_shared_rfork"), null, "exited ", "");
}

test "a memory segment is copied by rfork and shared with RFMEM [segattach]" {
    try expectSeg(@embedFile("seg_memory_rfork"), null, "exited ", "");
}

test "segattach at 0 goes below the stack, and an overlap fails [segattach]" {
    try expectSeg(@embedFile("seg_place"), null, "exited segments overlap", "");
}

test "a sixth segment fails with virtual memory allocation failed [segattach]" {
    try expectSeg(@embedFile("seg_sixth"), null, "exited virtual memory allocation failed", "");
}

test "segdetach unmaps, and the stack can't be detached [segattach]" {
    try expectSeg(@embedFile("seg_detach"), null, "killed sys: trap: fault read addr=" ++ seg_low ++ " pc=", "");
}

test "segbrk grows and shrinks, and won't shrink a shared segment [segattach]" {
    try expectSeg(@embedFile("seg_segbrk"), null, "exited device or object already in use", "");
}

test "segfree zeroes the span [segattach]" {
    try expectSeg(@embedFile("seg_segfree"), null, "exited ", "");
}

test "a write to an SG_RONLY segment faults [segattach]" {
    try expectSeg(@embedFile("seg_ronly"), null, "killed sys: trap: fault write addr=" ++ seg_low ++ " pc=", "");
}

test "executing from an attached segment posts an exec fault [segattach]" {
    try expectSeg(@embedFile("seg_execfault"), null, "killed sys: trap: fault exec addr=" ++ seg_low ++ " pc=", "");
}

test "segattach just above the break trims the headroom, and the data survives [segattach]" {
    try expectSeg(@embedFile("seg_headroom"), null, "exited ", "");
}

test "exec keeps segments and drops SG_CEXEC ones [segattach]" {
    // exec_a execs /b, which is exec_b.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "dev");
    const b = try image(gpa, .arm64, @embedFile("seg_exec_b"));
    defer gpa.free(b);
    try tmp.dir.writeFile(io, .{ .sub_path = "b", .data = b });
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try tmp.dir.realPath(io, &buf);
    var root_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    try expectSeg(@embedFile("seg_exec_a"), kernPath(&root_buf, buf[0..n]), "killed sys: trap: fault read addr=0x100100000 pc=", "");
}

/// A resolved host path in the form Options.root takes, as the CLI's
/// kernPath makes it: unchanged on Unix, `/C:/a/b` for `C:\a\b` on Windows.
/// Always written into `out`, so the result outlives `p`'s buffer.
fn kernPath(out: []u8, p: []const u8) []const u8 {
    if (@import("builtin").os.tag != .windows) {
        @memcpy(out[0..p.len], p);
        return out[0..p.len];
    }
    out[0] = '/';
    for (p, out[1 .. p.len + 1]) |c, *o| o.* = if (c == '\\') '/' else c;
    if (p.len >= 2 and p[1] == ':') out[1] = std.ascii.toUpper(out[1]);
    return out[0 .. p.len + 1];
}

test "brk stops below an attached segment [segattach]" {
    try expectSeg(@embedFile("seg_brkstop"), null, "exited segments overlap", "");
}

test "a detached shared segment stays mapped in a sibling [segattach]" {
    try expectSeg(@embedFile("seg_sibling"), null, "killed sys: trap: fault read addr=" ++ seg_low ++ " pc=", "ok");
}

test "/proc/n/segment lists every segment [segattach]" {
    try expectSeg(@embedFile("seg_procseg"), null, "exited ",
        \\Stack     7feff0000 7ffff0000    1
        \\Text   R     10000    11000    1
        \\Data         20000    20000    1
        \\Shared    7fefef000 7feff0000    1
        \\
    );
}

test "segments: segattach just above the break, which then can't grow into it" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            const base = s.brkTop();
            try s.brk(io, base + 3 * engine.page_size);
            setByte(s, base + 2 * engine.page_size, 9);
            const above = base + 3 * engine.page_size;
            const va = try s.segattach(io, .memory, 0, above, engine.page_size);
            try std.testing.expectEqual(above, va);
            try std.testing.expectEqual(@as(?u8, 9), byteAt(s, base + 2 * engine.page_size));
            try std.testing.expectEqual(@as(?u8, 0), byteAt(s, above));
            try std.testing.expectError(error.Overlap, s.brk(io, above + 1));
            try s.segdetach(io, va);
            try s.brk(io, above + 1);
        }
    }.f);
}

test "segments: segbrk stops at the next segment and the stack, and frees what it shrinks" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            const lo = try s.segattach(io, .memory, 0, 1 << 32, engine.page_size);
            const hi = try s.segattach(io, .shared, 0, (1 << 32) + 4 * engine.page_size, engine.page_size);
            try std.testing.expectEqual(lo, try s.segbrk(io, lo, 0));
            try std.testing.expectEqual(@as(u64, 0), try s.segbrk(io, lo, hi));
            try std.testing.expectError(error.Overlap, s.segbrk(io, lo, hi + 1));
            try std.testing.expectError(error.Overlap, s.segbrk(io, hi, s.lay.ustktop + 1));
            try std.testing.expectError(error.Overlap, s.segbrk(io, hi, s.floor() + 1));
            try std.testing.expectError(error.NoVmem, s.segbrk(io, lo, lo - 1));
            try std.testing.expectError(error.BadArg, s.segbrk(io, aout.layout(.arm64).utzero, aout.layout(.arm64).utzero + engine.page_size));
            setByte(s, lo + engine.page_size, 3);
            try std.testing.expectEqual(@as(u64, 0), try s.segbrk(io, lo, lo + 1));
            try std.testing.expectEqual(@as(?u8, null), byteAt(s, lo + engine.page_size));
            try std.testing.expectEqual(@as(u64, 0), try s.segbrk(io, lo, lo + 2 * engine.page_size));
            try std.testing.expectEqual(@as(?u8, 0), byteAt(s, lo + engine.page_size));
            // Bigger than SEGMAXSIZE, wherever it'd go.
            try std.testing.expectError(error.NoVmem, s.segattach(io, .memory, 0, 0, 9 << 30));
        }
    }.f);
}

test "segments: fork shares shared segments and copies memory ones, and exec keeps those without SG_CEXEC" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            const sh = try s.segattach(io, .shared, 0, 0, engine.page_size);
            const mem = try s.segattach(io, .memory, 0, 0, engine.page_size);
            const cx = try s.segattach(io, .memory, segment.SG_CEXEC, 0, engine.page_size);
            // A gap in the slots is filled by the next.
            try s.segdetach(io, mem);
            const mem2 = try s.segattach(io, .memory, 0, 0, engine.page_size);
            try std.testing.expectEqual(mem, mem2);

            for ([_]bool{ false, true }) |share| {
                const cas = try b.newAddressSpace();
                defer cas.destroy();
                var c = try s.fork(cas, share);
                defer c.release(cas);
                setByte(&c, sh, 1);
                setByte(&c, mem, 1);
                try std.testing.expectEqual(@as(?u8, 1), byteAt(s, sh));
                try std.testing.expectEqual(@as(?u8, if (share) 1 else 0), byteAt(s, mem));
                setByte(s, sh, 0);
                setByte(s, mem, 0);
            }

            // exec: a new image, with the old segments carried into it.
            const gpa = std.testing.allocator;
            const bytes = try image(gpa, .arm64, &hello.arm64_text);
            defer gpa.free(bytes);
            const nas = try b.newAddressSpace();
            defer nas.destroy();
            const kept = try h9.loader.inherited(s, nas, try h9.loader.imageSpans(bytes));
            var n = try h9.loader.load(gpa, b, nas, bytes, &.{"hello"}, 1, kept);
            defer n.space.release(nas);
            setByte(s, sh, 5);
            try std.testing.expectEqual(@as(?u8, 5), byteAt(&n.space, sh));
            try std.testing.expect(byteAt(&n.space, mem) != null);
            try std.testing.expectEqual(@as(?u8, null), byteAt(&n.space, cx));
        }
    }.f);
}

test "segments: /proc/n/segment's text" {
    try eachEngine(struct {
        fn f(b: engine.Engine) !void {
            const io = std.testing.io;
            const as = try b.newAddressSpace();
            defer as.destroy();
            var img = try loadHello(b, as);
            defer img.space.release(as);
            const s = &img.space;
            _ = try s.segattach(io, .memory, segment.SG_RONLY, 0, engine.page_size);
            var buf: [512]u8 = undefined;
            try std.testing.expectEqualStrings(
                \\Stack     7feff0000 7ffff0000    1
                \\Text   R     10000    11000    1
                \\Data         20000    20000    1
                \\Bss    R  7fefef000 7feff0000    1
                \\
            , buf[0..s.segmentText(&buf)]);
        }
    }.f);
}


// rendezvous and semaphores (design/epoch-0/semaphores.md), from the programs
// in tests/fixtures/sema.

test "rendezvous swaps values between an rfork child and its parent [semaphores]" {
    try expectRun(@embedFile("sema_rendezvous"), null, 10 * std.time.ns_per_s, "exited ", "cp");
}

test "semacquire waits for an RFMEM child's semrelease, and the non-blocking and timed forms [semaphores]" {
    try expectRun(@embedFile("sema_semacquire"), null, 10 * std.time.ns_per_s, "exited ", "");
}

test "a semaphore keeps a shared counter exact under contention [semaphores]" {
    try expectRun(@embedFile("sema_count"), null, 60 * std.time.ns_per_s, "exited ", "");
}

test "semaphores in text, negative values and negative counts are bad args [semaphores]" {
    try expectRun(@embedFile("sema_badarg"), null, 10 * std.time.ns_per_s, "exited bad arg in system call", "");
}

test "an odd semaphore address posts sys: odd address [semaphores]" {
    try expectRun(@embedFile("sema_odd"), null, 10 * std.time.ns_per_s, "killed sys: odd address pc=", "");
}

test "an unmapped semaphore address is a bad address [semaphores]" {
    try expectRun(@embedFile("sema_unmapped"), null, 10 * std.time.ns_per_s, "killed sys: bad address in syscall pc=", "");
}

// A guest buffer is checked against the process's address space before
// the kernel reads or writes through it (design/kernel-port.md), from
// the programs in tests/fixtures/badptr.

test "a bad guest pointer is a fault, not a host crash [kernel-port]" {
    for ([_][]const u8{ @embedFile("badptr_read"), @embedFile("badptr_write"), @embedFile("badptr_stat") }) |text|
        try expectRun(text, null, 10 * std.time.ns_per_s, "killed sys: bad address in syscall pc=", "");
}

test "a note interrupts rendezvous and semacquire, and the handler runs [semaphores]" {
    try expectRun(@embedFile("sema_interrupt"), null, 300 * std.time.ns_per_ms, "killed h9: timeout", "hhrinterrupted");
}

/// Runs net fixture `text` (tests/fixtures/net) with `argv` and `pol` on
/// every engine that can, and checks its exit status. The machine has
/// no root tree; the fixtures name `#I` directly.
fn expectNet(text: []const u8, argv: []const []const u8, pol: h9.Policy, want_status: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = try image(gpa, .arm64, text);
    defer gpa.free(bytes);
    var p = pol;
    p.timeout_ns = 10 * std.time.ns_per_s;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = .arm64,
            .policy = p,
            .stdio = .{ .out = &out.writer, .err = &out.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .bytes = bytes }, argv);
        errdefer std.debug.print("engine {t}\n", .{kind});
        var sb: [300]u8 = undefined;
        try std.testing.expectEqualStrings(want_status, switch (status) {
            .exited => |t| try std.fmt.bufPrint(&sb, "exited {s}", .{t}),
            .killed => |t| try std.fmt.bufPrint(&sb, "killed {s}", .{t}),
        });
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

const net_ctl = @embedFile("net_ctl");
const net_cs = @embedFile("net_cs");
const denied = "exited permission denied";
/// What the host says for a connect to a closed loopback port: the
/// policy let it through.
const refused = "exited Connection refused";

// devip binds only for a nonzero port, so the announces name one.
test "the default profile refuses announce, and enable allows it [net-policy]" {
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "announce 127.0.0.1!39517" }, .{}, denied);
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "announce 127.0.0.1!39517" }, .{ .net = .enable }, "exited ");
}

test "a UDP announce is refused under outbound [net-policy]" {
    try expectNet(net_ctl, &.{ "t", "#I/udp/clone", "announce 127.0.0.1!39517" }, .{}, denied);
}

test "outbound allows connect, except to link-local [net-policy]" {
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 127.0.0.1!1" }, .{}, refused);
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 169.254.169.254!80" }, .{}, denied);
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 169.254.169.254!80" }, .{ .net = .enable }, denied);
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect ::ffff:169.254.169.254!80" }, .{}, denied);
    try expectNet(net_ctl, &.{ "t", "#I/udp/clone", "connect fe80::1!53" }, .{}, denied);
}

test "--net-allow allows a matching CIDR and port, and refuses the rest [net-policy]" {
    const pol: h9.Policy = .{ .net_allow = &.{"tcp!127.0.0.0/8!1-2"} };
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 127.0.0.1!1" }, pol, refused);
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 127.0.0.1!3" }, pol, denied);
    try expectNet(net_ctl, &.{ "t", "#I/udp/clone", "connect 127.0.0.1!1" }, pol, denied);
    // A refused connect binds nothing first.
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 127.0.0.1!3 4000" }, pol, denied);
}

test "a name outside --net-allow isn't resolved [net-policy]" {
    try expectNet(net_ctl, &.{ "t", "#I/cs", "tcp!localhost!1" }, .{ .net_allow = &.{"tcp!127.0.0.1!1"} }, "exited no translation for host found");
    try expectNet(net_ctl, &.{ "t", "#I/cs", "tcp!127.0.0.1!1" }, .{ .net_allow = &.{"tcp!127.0.0.1!1"} }, "exited ");
}

test "a name pattern allows a connect through cs, and only through cs [net-policy]" {
    const pol: h9.Policy = .{ .net_allow = &.{"tcp!localhost!1"} };
    try expectNet(net_cs, &.{ "t", "tcp!localhost!1" }, pol, refused);
    try expectNet(net_ctl, &.{ "t", "#I/tcp/clone", "connect 127.0.0.1!1" }, pol, denied);
    try expectNet(net_cs, &.{ "t", "tcp!localhost!2" }, pol, "exited no translation for host found");
}

// The machine's resolver (design/linux-dns.md), with a stub server as the
// machine's nameserver.

const net_dns = @embedFile("net_dns");
const dnsstub = @import("dnsstub.zig");

/// expectNet, with `nameservers`.
fn expectNetNs(text: []const u8, argv: []const []const u8, pol: h9.Policy, nameservers: []const []const u8, want_status: []const u8) !void {
    const gpa = std.testing.allocator;
    const bytes = try image(gpa, .arm64, text);
    defer gpa.free(bytes);
    var p = pol;
    p.timeout_ns = 20 * std.time.ns_per_s;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = .arm64,
            .policy = p,
            .nameservers = nameservers,
            .stdio = .{ .out = &out.writer, .err = &out.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .bytes = bytes }, argv);
        errdefer std.debug.print("engine {t}\n", .{kind});
        var sb: [300]u8 = undefined;
        try std.testing.expectEqualStrings(want_status, switch (status) {
            .exited => |t| try std.fmt.bufPrint(&sb, "exited {s}", .{t}),
            .killed => |t| try std.fmt.bufPrint(&sb, "killed {s}", .{t}),
        });
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "the backends' lookups go through the resolver to a stub given as 127.0.0.1!PORT [linux-dns]" {
    if (!h9.resolver.supported or !dnsstub.supported) return error.SkipZigTest;
    var stub: dnsstub.Stub = .{ .records = &.{.{ .name = "svc.test", .a = .{ 127, 0, 0, 1 } }} };
    try stub.start();
    defer stub.stop();
    const ns: []const []const u8 = &.{stub.nameserver()};
    const pol: h9.Policy = .{ .net_allow = &.{"tcp!svc.test!1"} };
    // An address no server is at: the query goes to the resolver, which
    // forwards it, and the answer allows the connect.
    try expectNetNs(net_dns, &.{ "t", "connect 192.0.2.53!53", "svc.test", "connect 127.0.0.1!1" }, pol, ns, refused);
    const seen = stub.queries();
    try std.testing.expect(seen > 0);
    // A name no pattern covers is refused, and never reaches the stub.
    try expectNetNs(net_dns, &.{ "t", "connect 192.0.2.53!53", "other.test", "connect 127.0.0.1!1" }, pol, ns, "exited rcode 5");
    try std.testing.expectEqual(seen, stub.queries());
    // Without a lookup, the address is refused.
    try expectNetNs(net_ctl, &.{ "t", "#I/tcp/clone", "connect 127.0.0.1!1" }, pol, ns, denied);
}

// Overlays (design/epoch-0/ephemeral-writes.md).

/// A host root tree with the mount points the namespace builder needs.
const OverlayRoot = struct {
    tmp: std.testing.TmpDir,
    buf: [std.fs.max_path_bytes + 1]u8 = undefined,
    path: []const u8 = "",
    cwd_buf: [std.fs.max_path_bytes]u8 = undefined,
    cwd: []const u8 = "",

    fn init(r: *OverlayRoot) !void {
        const io = std.testing.io;
        r.tmp = std.testing.tmpDir(.{});
        for ([_][]const u8{ "dev", "tmp", "srv", "bin", "mnt/term/cwd", "cwd" }) |d| try r.tmp.dir.createDirPath(io, d);
        // Options.root and .cwd take host paths in #U form (kernPath).
        var host: [std.fs.max_path_bytes]u8 = undefined;
        r.path = kernPath(&r.buf, host[0..try r.tmp.dir.realPath(io, &host)]);
        r.cwd = try std.fmt.bufPrint(&r.cwd_buf, "{s}/cwd", .{r.path});
    }
    fn deinit(r: *OverlayRoot) void {
        r.tmp.cleanup();
    }
    fn exists(r: *OverlayRoot, name: []const u8) bool {
        r.tmp.dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }
};

/// Runs fixture `text` on engine `kind` with the root and cwd of `r`;
/// null if the engine can't run here. The status goes in `sb`.
fn runOverlay(kind: engine.Choice, r: *OverlayRoot, text: []const u8, pol: h9.Policy, sb: []u8) !?[]const u8 {
    return runOverlayTools(kind, r, text, pol, true, sb, null);
}

/// `runOverlay`, with `guest_tools` (design/epoch-0/guest-tools.md) as given,
/// and the run's root changes (design/epoch-0/overlay.md) in `changes`.
fn runOverlayTools(kind: engine.Choice, r: *OverlayRoot, text: []const u8, pol: h9.Policy, guest_tools: bool, sb: []u8, changes: ?*h9.RootChanges) !?[]const u8 {
    const gpa = std.testing.allocator;
    const bytes = try image(gpa, .arm64, text);
    defer gpa.free(bytes);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    var p = pol;
    p.timeout_ns = 20 * std.time.ns_per_s;
    const root_mount = [1]h9.Machine.Mount{.{ .kind = .dir, .src = r.path }};
    var m = h9.Machine.init(gpa, std.testing.io, .{
        .engine = kind,
        .arch = .arm64,
        .mounts = &root_mount,
        .cwd = r.cwd,
        .policy = p,
        .guest_tools = guest_tools,
        .stdio = .{ .out = &out.writer, .err = &err.writer },
    }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer m.deinit();
    const status = try m.run(.{ .bytes = bytes }, &.{"t"});
    if (changes) |c| c.* = m.root_changes;
    return switch (status) {
        .exited => |t| try std.fmt.bufPrint(sb, "exited {s}", .{t}),
        .killed => |t| try std.fmt.bufPrint(sb, "killed {s}", .{t}),
    };
}

test "two machines in one host process each get their own /tmp [ephemeral-writes]" {
    // HVF allows one VM per host process, so its second machine is the
    // emulator. KVM allows several.
    var ran: usize = 0;
    for ([_][2]engine.Choice{ .{ .hvf, .hcpu }, .{ .kvm, .kvm }, .{ .whp, .hcpu }, .{ .sud, .sud }, .{ .hcpu, .hcpu } }) |kinds| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        // A writes /tmp/f and holds it for 3 s; B looks for it meanwhile.
        const A = struct {
            r: *OverlayRoot,
            kind: engine.Choice,
            sb: [300]u8 = undefined,
            got: anyerror!?[]const u8 = null,
            fn run(a: *@This()) void {
                a.got = runOverlay(a.kind, a.r, @embedFile("ov_tmp_own"), .{}, &a.sb);
            }
        };
        var a: A = .{ .r = &r, .kind = kinds[0] };
        const th = try std.Thread.spawn(.{}, A.run, .{&a});
        std.Io.sleep(std.testing.io, .fromMilliseconds(1000), .awake) catch {};
        var sb: [300]u8 = undefined;
        const b = runOverlay(kinds[1], &r, @embedFile("ov_tmp_absent"), .{}, &sb);
        th.join();
        errdefer std.debug.print("engines {t} and {t}\n", .{ kinds[0], kinds[1] });
        const got_a = try a.got orelse continue;
        const got_b = try b orelse continue;
        try std.testing.expectEqualStrings("exited ", got_a);
        try std.testing.expect(std.mem.startsWith(u8, got_b, "exited "));
        try std.testing.expect(std.mem.indexOf(u8, got_b, "does not exist") != null);
        try std.testing.expect(!r.exists("tmp/f"));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "two machines in one host process each see only their own root changes [overlay]" {
    // HVF allows one VM per host process, so its second machine is the
    // emulator. KVM allows several.
    var ran: usize = 0;
    for ([_][2]engine.Choice{ .{ .hvf, .hcpu }, .{ .kvm, .kvm }, .{ .whp, .hcpu }, .{ .sud, .sud }, .{ .hcpu, .hcpu } }) |kinds| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        // A writes /f and holds it for 3 s; B looks for it meanwhile.
        const A = struct {
            r: *OverlayRoot,
            kind: engine.Choice,
            sb: [300]u8 = undefined,
            changes: h9.RootChanges = .{},
            got: anyerror!?[]const u8 = null,
            fn run(a: *@This()) void {
                a.got = runOverlayTools(a.kind, a.r, @embedFile("ov_root_own"), .{}, true, &a.sb, &a.changes);
            }
        };
        var a: A = .{ .r = &r, .kind = kinds[0] };
        const th = try std.Thread.spawn(.{}, A.run, .{&a});
        std.Io.sleep(std.testing.io, .fromMilliseconds(1000), .awake) catch {};
        var sb: [300]u8 = undefined;
        var b_changes: h9.RootChanges = .{};
        const b = runOverlayTools(kinds[1], &r, @embedFile("ov_root_absent"), .{}, true, &sb, &b_changes);
        th.join();
        errdefer std.debug.print("engines {t} and {t}\n", .{ kinds[0], kinds[1] });
        const got_a = try a.got orelse continue;
        const got_b = try b orelse continue;
        try std.testing.expectEqualStrings("exited ", got_a);
        try std.testing.expect(std.mem.startsWith(u8, got_b, "exited "));
        try std.testing.expect(std.mem.indexOf(u8, got_b, "does not exist") != null);
        try std.testing.expect(!r.exists("f"));
        // Each machine's summary has only its own changes.
        try std.testing.expect(a.changes.changed);
        try std.testing.expectEqual(@as(usize, 1), a.changes.dirs().len);
        try std.testing.expectEqualStrings("f", a.changes.dirs()[0].slice());
        try std.testing.expect(!b_changes.changed);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a copy-up while another process has the lower file open leaves that reader on the old contents [ephemeral-writes]" {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        try r.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cwd/f", .data = "old" });
        var sb: [300]u8 = undefined;
        const got = try runOverlay(kind, &r, @embedFile("ov_copyup_reader"), .{ .write = .ephemeral }, &sb) orelse continue;
        errdefer std.debug.print("engine {t}\n", .{kind});
        try std.testing.expectEqualStrings("exited ", got);
        var hb: [8]u8 = undefined;
        try std.testing.expectEqualStrings("old", try r.tmp.dir.readFile(std.testing.io, "cwd/f", &hb));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

// Linux named pipes (design/epoch-0/linux-fifo.md).

/// A run of `sh -c script` from the Alpine root in `H9_TEST_LINUX_ROOT`
/// (scripts/fetch.sh), in host directory `dir`, writable. With `dst` "/"
/// and `shell` "/bin/rc", a run of rc from a 9front root.
const LinuxSh = struct {
    dst: []const u8 = "#L",
    shell: []const u8 = "/bin/sh",
    out: std.Io.Writer.Allocating = .init(std.testing.allocator),
    err: std.Io.Writer.Allocating = .init(std.testing.allocator),
    sb: [300]u8 = undefined,
    got: anyerror!?[]const u8 = null,
    ptys: ?*h9.Machine.Ptys = null,
    finished: std.atomic.Value(bool) = .init(false),

    fn run(l: *LinuxSh, kind: engine.Choice, root: []const u8, dir: []const u8, script: []const u8) void {
        l.got = l.runIt(kind, root, dir, script);
        l.finished.store(true, .release);
    }

    fn runIt(l: *LinuxSh, kind: engine.Choice, root: []const u8, dir: []const u8, script: []const u8) !?[]const u8 {
        const arch: engine.Arch = switch (builtin.cpu.arch) {
            .aarch64 => .arm64,
            .x86_64 => .amd64,
            else => return null,
        };
        const mounts = [_]h9.Machine.Mount{.{ .kind = .dir, .src = root, .dst = l.dst }};
        var m = h9.Machine.init(std.testing.allocator, std.testing.io, .{
            .engine = kind,
            .arch = arch,
            .mounts = &mounts,
            .cwd = dir,
            .policy = .{ .writable = &.{dir}, .timeout_ns = 20 * std.time.ns_per_s },
            .stdio = .{ .out = &l.out.writer, .err = &l.err.writer },
            .ptys = l.ptys,
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
            else => return e,
        };
        defer m.deinit();
        const status = try m.run(.{ .guest = l.shell }, &.{ std.fs.path.basename(l.shell), "-c", script });
        return switch (status) {
            .exited => |t| try std.fmt.bufPrint(&l.sb, "exited {s}", .{t}),
            .killed => |t| try std.fmt.bufPrint(&l.sb, "killed {s}", .{t}),
        };
    }

    fn deinit(l: *LinuxSh) void {
        l.out.deinit();
        l.err.deinit();
    }
};

test "two machines on one host FIFO share it [linux-fifo]" {
    var map = try std.testing.environ.createMap(std.testing.allocator);
    defer map.deinit();
    const lr = map.get("H9_TEST_LINUX_ROOT") orelse return error.SkipZigTest;
    const arch_name = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "amd64",
        else => return error.SkipZigTest,
    };
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = try std.fmt.bufPrint(&rb, "{s}/alpine-{s}", .{ lr, arch_name });
    var ob: [std.fs.max_path_bytes + 16]u8 = undefined;
    std.Io.Dir.cwd().access(std.testing.io, try std.fmt.bufPrint(&ob, "{s}/etc/os-release", .{root}), .{}) catch return error.SkipZigTest;
    var ran: usize = 0;
    // HVF allows one VM per host process, so its second machine is the
    // emulator. KVM allows several.
    for ([_][2]engine.Choice{ .{ .hvf, .hcpu }, .{ .kvm, .kvm }, .{ .sud, .sud } }) |kinds| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var host: [std.fs.max_path_bytes]u8 = undefined;
        var kb: [std.fs.max_path_bytes + 1]u8 = undefined;
        const dir = kernPath(&kb, host[0..try tmp.dir.realPath(std.testing.io, &host)]);
        // A makes the FIFO in its cwd, the host directory, and writes to
        // it, waiting for a reader; B, a separate machine with the same
        // cwd, finds it and reads what A wrote.
        const script_a = "mkfifo f && echo shared > f";
        const script_b = "while [ ! -p f ]; do sleep 0.05; done; cat f";
        var a: LinuxSh = .{};
        defer a.deinit();
        const th = try std.Thread.spawn(.{}, LinuxSh.run, .{ &a, kinds[0], root, dir, script_a });
        var b: LinuxSh = .{};
        defer b.deinit();
        b.run(kinds[1], root, dir, script_b);
        th.join();
        errdefer std.debug.print("engines {t} and {t}\nA: {s}\nB: {s}\n", .{ kinds[0], kinds[1], a.err.written(), b.err.written() });
        const got_a = try a.got orelse continue;
        const got_b = try b.got orelse continue;
        try std.testing.expectEqualStrings("exited ", got_a);
        try std.testing.expectEqualStrings("exited ", got_b);
        try std.testing.expectEqualStrings("shared\n", b.out.written());
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a guest can't attach another machine's union [mounts]" {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = nineRoot(&rb) orelse return error.SkipZigTest;
    var ran: usize = 0;
    for ([_][2]engine.Choice{ .{ .hvf, .hcpu }, .{ .kvm, .kvm }, .{ .sud, .sud } }) |kinds| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.createDirPath(std.testing.io, "a");
        try tmp.dir.createDirPath(std.testing.io, "b");
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a/marker", .data = "theirs\n" });
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "b/mine", .data = "mine\n" });
        var host: [std.fs.max_path_bytes]u8 = undefined;
        var kb: [std.fs.max_path_bytes + 1]u8 = undefined;
        const dir = kernPath(&kb, host[0..try tmp.dir.realPath(std.testing.io, &host)]);
        // A holds a union with marker in it until B is done. B makes its
        // own after A's, so with a higher number, and tries every number
        // up to it: it finds its own union's file, and never A's.
        const script_a = "bind -r /mnt/term/cwd/a /n && touch /mnt/term/cwd/ready && while(! test -e /mnt/term/cwd/done) sleep 0.1; echo -n";
        const script_b = "while(! test -e /mnt/term/cwd/ready) sleep 0.1; { n=`{read}; echo add /mnt/term/cwd/b >[1=0]; cat '#O'$n/mine; for(i in `{seq 0 $n}) cat '#O'$i/marker >[2]/dev/null } <>'#O/clone'; touch /mnt/term/cwd/done";
        var a: LinuxSh = .{ .dst = "/", .shell = "/bin/rc" };
        defer a.deinit();
        const th = try std.Thread.spawn(.{}, LinuxSh.run, .{ &a, kinds[0], root, dir, script_a });
        var b: LinuxSh = .{ .dst = "/", .shell = "/bin/rc" };
        defer b.deinit();
        b.run(kinds[1], root, dir, script_b);
        // A waits for done, so B's failing to start mustn't leave it.
        tmp.dir.writeFile(std.testing.io, .{ .sub_path = "done", .data = "" }) catch {};
        th.join();
        errdefer std.debug.print("engines {t} and {t}\nA: {s}\nB: {s}\n", .{ kinds[0], kinds[1], a.err.written(), b.err.written() });
        const got_a = try a.got orelse continue;
        const got_b = try b.got orelse continue;
        try std.testing.expectEqualStrings("exited ", got_a);
        try std.testing.expectEqualStrings("exited ", got_b);
        try std.testing.expectEqualStrings("mine\n", b.out.written());
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

// Host-held ptys (src/hostpty.zig).

/// What a host pty's reader hands the host, kept for the test to look at.
const PtySink = struct {
    mu: std.Io.Mutex = .init,
    out: std.ArrayList(u8) = .empty,
    hangups: u32 = 0,
    released: bool = false,

    fn data(ctx: *anyopaque, bytes: []const u8) void {
        const k: *PtySink = @ptrCast(@alignCast(ctx));
        k.mu.lockUncancelable(std.testing.io);
        defer k.mu.unlock(std.testing.io);
        k.out.appendSlice(std.testing.allocator, bytes) catch {};
    }
    fn hangup(ctx: *anyopaque) void {
        const k: *PtySink = @ptrCast(@alignCast(ctx));
        k.mu.lockUncancelable(std.testing.io);
        defer k.mu.unlock(std.testing.io);
        k.hangups += 1;
    }
    fn release(ctx: *anyopaque) void {
        const k: *PtySink = @ptrCast(@alignCast(ctx));
        k.mu.lockUncancelable(std.testing.io);
        defer k.mu.unlock(std.testing.io);
        k.released = true;
    }
    fn output(k: *PtySink) h9.hostpty.Output {
        return .{ .ctx = k, .data = data, .hangup = hangup, .release = release };
    }
    /// Waits up to 10 s for `want` in what was read, or for a hangup.
    fn waitFor(k: *PtySink, want: ?[]const u8) bool {
        for (0..1000) |_| {
            k.mu.lockUncancelable(std.testing.io);
            const ok = if (want) |w| std.mem.indexOf(u8, k.out.items, w) != null else k.hangups > 0;
            k.mu.unlock(std.testing.io);
            if (ok) return true;
            std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
        }
        return false;
    }
};

test "the host holds a pty's master while rc runs on its slave [linux-pty]" {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = nineRoot(&rb) orelse return error.SkipZigTest;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .sud }) |kind| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var host: [std.fs.max_path_bytes]u8 = undefined;
        var kb: [std.fs.max_path_bytes + 1]u8 = undefined;
        const dir = kernPath(&kb, host[0..try tmp.dir.realPath(std.testing.io, &host)]);
        var ps: h9.Machine.Ptys = .init(std.testing.allocator, std.testing.io);
        defer ps.deinit();
        var sink: PtySink = .{};
        defer sink.out.deinit(std.testing.allocator);
        try std.testing.expectError(error.NotRunning, ps.open(sink.output(), .{ .rows = 24, .cols = 80 }));
        // rc waits for the host's pair, says hi on it, and echoes a line
        // the host types; closing it is a hangup. The pair's line discipline is the default one:
        // ONLCR on output, and the typed line echoed.
        // It outlives its close of the slave, so the machine is still
        // running when the reader sees the hangup.
        const script = "while(! test -e '#τ/0') sleep 0.05; { echo hi; l=`{read}; echo got $l } <>'#τ/0' >[1=0]; sleep 1";
        var sh: LinuxSh = .{ .dst = "/", .shell = "/bin/rc" };
        defer sh.deinit();
        sh.ptys = &ps;
        const th = try std.Thread.spawn(.{}, LinuxSh.run, .{ &sh, kind, root, dir, script });
        var pty: ?*h9.Machine.Pty = null;
        // Until the run starts; an engine that can't run ends it first.
        while (!sh.finished.load(.acquire)) {
            pty = ps.open(sink.output(), .{ .rows = 24, .cols = 80 }) catch |e| switch (e) {
                error.NotRunning => {
                    std.Io.sleep(std.testing.io, .fromMilliseconds(10), .awake) catch {};
                    continue;
                },
                else => return e,
            };
            break;
        }
        const ok = pty != null and sink.waitFor("hi\r\n");
        // The pair is freed once closed and its processes are done.
        const n: ?u32 = if (pty) |p| p.n else null;
        if (pty) |p| {
            if (ok) {
                try p.write("ok\n");
                _ = sink.waitFor("got ok\r\n");
                _ = sink.waitFor(null);
            }
            p.close();
        }
        th.join();
        errdefer std.debug.print("engine {t}: {s}\nread: {s}\n", .{ kind, sh.err.written(), sink.out.items });
        const got = try sh.got orelse continue;
        try std.testing.expectEqualStrings("exited ", got);
        try std.testing.expectEqual(@as(?u32, 0), n);
        try std.testing.expectEqualStrings("hi\r\nok\r\ngot ok\r\n", sink.out.items);
        try std.testing.expectEqual(@as(u32, 1), sink.hangups);
        try std.testing.expect(sink.released);
        try std.testing.expectError(error.NotRunning, ps.open(sink.output(), .{ .rows = 24, .cols = 80 }));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

/// The 9front root tree from H9_TEST_ROOT (zig build test sets it), with
/// rc for the host's architecture, or null to skip.
fn nineRoot(buf: []u8) ?[]const u8 {
    var map = std.testing.environ.createMap(std.testing.allocator) catch return null;
    defer map.deinit();
    const v = map.get("H9_TEST_ROOT") orelse return null;
    const path = std.Io.Dir.cwd().realPathFile(std.testing.io, v, buf) catch return null;
    const p = buf[0..path];
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "amd64",
        else => return null,
    };
    var lb: [std.fs.max_path_bytes + 32]u8 = undefined;
    const rc = std.fmt.bufPrint(&lb, "{s}/{s}/bin/rc", .{ p, arch }) catch return null;
    std.Io.Dir.cwd().access(std.testing.io, rc, .{}) catch return null;
    return p;
}

/// rc -c `script` from the 9front root at `root`, on engine `kind`, with
/// the machine's host `hst` (null for the one the policy describes): its
/// output and status, or null if the engine can't run here.
fn rcWithHost(kind: engine.Choice, root: []const u8, hst: ?h9.Host, script: []const u8, buf: []u8) !?[]const u8 {
    const arch: engine.Arch = switch (builtin.cpu.arch) {
        .aarch64 => .arm64,
        .x86_64 => .amd64,
        else => return null,
    };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer err.deinit();
    const mounts = [_]h9.Machine.Mount{.{ .kind = .dir, .src = root }};
    var m = h9.Machine.init(std.testing.allocator, std.testing.io, .{
        .engine = kind,
        .arch = arch,
        .mounts = &mounts,
        .host = hst,
        .policy = .{ .timeout_ns = 20 * std.time.ns_per_s },
        .stdio = .{ .out = &out.writer, .err = &err.writer },
    }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return null,
        else => return e,
    };
    defer m.deinit();
    const status = m.run(.{ .guest = "/bin/rc" }, &.{ "rc", "-c", script }) catch |e|
        return try std.fmt.bufPrint(buf, "{s}error {t}", .{ out.written(), e });
    return switch (status) {
        .exited => |t| try std.fmt.bufPrint(buf, "{s}exited {s}", .{ out.written(), t }),
        .killed => |t| try std.fmt.bufPrint(buf, "{s}killed {s}", .{ out.written(), t }),
    };
}

test "a kernel with an empty Host can reach nothing outside [host-handles]" {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const host_root = nineRoot(&rb) orelse return error.SkipZigTest;
    // In the form a mount takes (/C:/... on Windows).
    var kb: [std.fs.max_path_bytes + 1]u8 = undefined;
    const root = kernPath(&kb, host_root);
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var sb: [512]u8 = undefined;
        // The host the policy describes holds the root tree...
        const got = try rcWithHost(kind, root, null, "echo hi", &sb) orelse continue;
        errdefer std.debug.print("engine {t}\n", .{kind});
        try std.testing.expectEqualStrings("hi\nexited ", got);
        // ...and with no handles, the same mount reaches nothing: there's
        // no rc to run.
        const none = (try rcWithHost(kind, root, .{}, "echo hi", &sb)).?;
        try std.testing.expect(std.mem.indexOf(u8, none, "hi\n") == null);
        try std.testing.expect(!std.mem.eql(u8, none, "exited "));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "an embedder's in-memory dirs handle serves a root [host-handles]" {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = nineRoot(&rb) orelse return error.SkipZigTest;
    const arch = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "amd64",
        else => return error.SkipZigTest,
    };
    // rc and what it runs, read into memory, and a file only the tree has.
    const gpa = std.testing.allocator;
    var files: [6]h9.host.memtree.File = undefined;
    const names = [_][]const u8{ "bin/rc", "bin/echo", "bin/cat", "bin/ls" };
    var bufs: [5][]u8 = undefined;
    var nb: usize = 0;
    defer for (bufs[0..nb]) |b| gpa.free(b);
    var pb: [4][32]u8 = undefined;
    for (names, 0..) |n, i| {
        var hb: [std.fs.max_path_bytes + 32]u8 = undefined;
        bufs[nb] = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&hb, "{s}/{s}/{s}", .{ root, arch, n }), gpa, .limited(1 << 26));
        nb += 1;
        files[i] = .{ .path = try std.fmt.bufPrint(&pb[i], "{s}/{s}", .{ arch, n }), .data = bufs[nb - 1], .exec = true };
    }
    var hb: [std.fs.max_path_bytes + 32]u8 = undefined;
    bufs[nb] = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, try std.fmt.bufPrint(&hb, "{s}/rc/lib/rcmain", .{root}), gpa, .limited(1 << 20));
    nb += 1;
    files[4] = .{ .path = "rc/lib/rcmain", .data = bufs[nb - 1] };
    files[5] = .{ .path = "lib/mem.txt", .data = "from memory\n" };
    var mt: h9.host.MemTree = undefined;
    try mt.init(gpa, &files);
    defer mt.deinit();
    // The tree's path names it in the plan and the mount; nothing is there
    // on the host.
    var mb: [std.fs.max_path_bytes + 8]u8 = undefined;
    var kb: [std.fs.max_path_bytes + 9]u8 = undefined;
    const mem = kernPath(&kb, try std.fmt.bufPrint(&mb, "{s}-mem", .{root}));
    const Allow = struct {
        fn check(_: *anyopaque, _: []const u8, _: h9.policy.Op) h9.policy.Verdict {
            return .allow;
        }
        const vt: h9.host.Dirs.VTable = .{ .check = check };
    };
    const list = [_]h9.host.Dir{.{ .name = "root", .path = mem, .writable = false, .tree = mt.tree() }};
    const hst: h9.Host = .{ .dirs = .{ .list = &list, .ctx = &mt, .vtable = &Allow.vt } };
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var sb: [512]u8 = undefined;
        const got = try rcWithHost(kind, mem, hst, "echo hi; cat /lib/mem.txt; ls /lib", &sb) orelse continue;
        errdefer std.debug.print("engine {t}\n", .{kind});
        try std.testing.expectEqualStrings("hi\nfrom memory\n/lib/mem.txt\nexited ", got);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "posting, opening and removing in /srv, and clone boards [devsrv]" {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        var sb: [300]u8 = undefined;
        const got = try runOverlay(kind, &r, @embedFile("srv_board"), .{}, &sb) orelse continue;
        errdefer std.debug.print("engine {t}\n", .{kind});
        try std.testing.expectEqualStrings("exited ", got);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "two machines in one process have separate /srv [devsrv]" {
    // HVF allows one VM per host process, so its second machine is the
    // emulator. KVM allows several.
    var ran: usize = 0;
    for ([_][2]engine.Choice{ .{ .hvf, .hcpu }, .{ .kvm, .kvm }, .{ .whp, .hcpu }, .{ .sud, .sud }, .{ .hcpu, .hcpu } }) |kinds| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        // A posts /srv/m and holds it for 3 s; B looks for it meanwhile.
        const A = struct {
            r: *OverlayRoot,
            kind: engine.Choice,
            sb: [300]u8 = undefined,
            got: anyerror!?[]const u8 = null,
            fn run(a: *@This()) void {
                a.got = runOverlay(a.kind, a.r, @embedFile("srv_hold"), .{}, &a.sb);
            }
        };
        var a: A = .{ .r = &r, .kind = kinds[0] };
        const th = try std.Thread.spawn(.{}, A.run, .{&a});
        std.Io.sleep(std.testing.io, .fromMilliseconds(1000), .awake) catch {};
        var sb: [300]u8 = undefined;
        const b = runOverlay(kinds[1], &r, @embedFile("srv_absent"), .{}, &sb);
        th.join();
        errdefer std.debug.print("engines {t} and {t}\n", .{ kinds[0], kinds[1] });
        const got_a = try a.got orelse continue;
        const got_b = try b orelse continue;
        try std.testing.expectEqualStrings("exited ", got_a);
        try std.testing.expect(std.mem.startsWith(u8, got_b, "exited "));
        try std.testing.expect(std.mem.indexOf(u8, got_b, "does not exist") != null);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a machine's posted channels are closed when it ends [devsrv]" {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        var sb: [300]u8 = undefined;
        const got = try runOverlay(kind, &r, @embedFile("srv_orclose"), .{}, &sb) orelse continue;
        errdefer std.debug.print("engine {t}\n", .{kind});
        try std.testing.expectEqualStrings("exited ", got);
        // The posted chan was opened ORCLOSE: closing it removed the file.
        try std.testing.expect(!r.exists("cwd/f"));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

// #H (design/epoch-0/guest-tools.md), with the test-only script that Debug
// builds serve from tests/fixtures/guest.

test "#H/bin is on /bin, reads back, and refuses every change [guest-tools]" {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        var sb: [300]u8 = undefined;
        const got = try runOverlay(kind, &r, @embedFile("htools_tree"), .{}, &sb) orelse continue;
        errdefer std.debug.print("engine {t}\n", .{kind});
        try std.testing.expectEqualStrings("exited ", got);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "guest_tools = false leaves #H/bin off /bin and masks #H [guest-tools]" {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .kvm, .whp, .sud, .hcpu }) |kind| {
        var r: OverlayRoot = .{ .tmp = undefined };
        try r.init();
        defer r.deinit();
        var sb: [300]u8 = undefined;
        const got = try runOverlayTools(kind, &r, @embedFile("htools_masked"), .{}, false, &sb, null) orelse continue;
        errdefer std.debug.print("engine {t}: {s}\n", .{ kind, got });
        try std.testing.expect(std.mem.startsWith(u8, got, "exited "));
        try std.testing.expect(got.len > "exited ".len);
        try std.testing.expect(!std.mem.eql(u8, got, "exited a"));
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "KVM reuses destroyed vCPUs past its limit, with none of the last user's state [kvm]" {
    const gpa = std.testing.allocator;
    const arch = engine.host_arch orelse return error.SkipZigTest;
    var b = engine.create(gpa, std.testing.io, .kvm, .{ .arch = arch }) catch |e| switch (e) {
        error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    defer b.destroy();
    const max = try b.maxVcpus();
    // KVM counts every vCPU a VM ever created against its limit.
    var i: u32 = 0;
    while (i < max + 4) : (i += 1) {
        var v = try b.createVcpu();
        defer v.destroy();
        var x: engine.Extra = undefined;
        try v.getExtra(&x);
        const init: engine.Extra = .initExec(arch);
        var u: engine.Ureg = undefined;
        v.getUreg(&u);
        switch (x) {
            .arm64 => |*a| {
                try std.testing.expectEqualDeep(init.arm64, a.*);
                try std.testing.expectEqualDeep(arm64Zero(), u.arm64);
                a.v[3] = 0x1234;
                a.fpcr = 1 << 24;
                a.tls = 0xdead0000;
                u.arm64.r[5] = 77;
            },
            .amd64 => |*a| {
                try std.testing.expectEqual(init.amd64.fx.fcw, a.fx.fcw);
                try std.testing.expectEqual(init.amd64.fx.mxcsr, a.fx.mxcsr);
                try std.testing.expectEqualDeep(init.amd64.fx.xmm, a.fx.xmm);
                try std.testing.expectEqual(@as(u64, 0), a.tls);
                try std.testing.expectEqual(@as(u64, 0), u.amd64.bx);
                a.fx.xmm[3] = 0x1234;
                a.fx.fcw = 0x027f;
                a.tls = 0xdead0000;
                u.amd64.bx = 77;
            },
            .i386 => unreachable,
        }
        try v.setExtra(&x);
        v.setUreg(&u);
    }
}

fn arm64Zero() engine.arm64.Ureg {
    return .{};
}

// Graphics (design/epoch-0/gfx.md), on the headless backend: a screen in
// memory that the test acts on as a window system would.

const gfx = h9.gfx;

/// A run with a window, on a thread of its own, while the test acts on
/// the window. Pinned: the machine writes to `out` and `err`.
const GfxRun = struct {
    out: std.Io.Writer.Allocating = .init(std.testing.allocator),
    err: std.Io.Writer.Allocating = .init(std.testing.allocator),
    m: h9.Machine = undefined,
    bytes: ?[]u8 = null,
    prog: h9.Program = undefined,
    argv: []const []const u8 = &.{"t"},
    sb: [300]u8 = undefined,
    status: anyerror![]const u8 = error.NotRun,
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    started: bool = false,
    mounts: [3]h9.Machine.Mount = undefined,
    script_buf: [512]u8 = undefined,
    script_argv: [3][]const u8 = undefined,

    const Opts = struct {
        /// An arm64 fixture's text, or else a guest program from `root`.
        text: ?[]const u8 = null,
        guest: ?[]const u8 = null,
        argv: []const []const u8 = &.{"t"},
        root: ?[]const u8 = null,
        /// A Linux root, for a Linux guest (design/epoch-0/linux-personality.md).
        linux_root: ?[]const u8 = null,
        /// Another layer on the Linux root, unioned after it.
        linux_layer: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        arch: engine.Arch = .arm64,
        clipboard: bool = true,
        timeout_s: u64 = 20,
        /// The host's GPU (design/gpu-device.md), for scanout clients.
        gpu: bool = false,
        writable: []const []const u8 = &.{},
    };

    /// Starts the run; false if engine `kind` can't run here.
    fn start(g: *GfxRun, kind: engine.Choice, o: Opts) !bool {
        const gpa = std.testing.allocator;
        if (o.text) |t| {
            g.bytes = try image(gpa, .arm64, t);
            g.prog = .{ .bytes = g.bytes.? };
        } else g.prog = .{ .guest = o.guest.? };
        g.argv = o.argv;
        var n: usize = 0;
        if (o.root) |r| {
            g.mounts[n] = .{ .kind = .dir, .src = r };
            n += 1;
        }
        if (o.linux_root) |r| {
            g.mounts[n] = .{ .kind = .dir, .src = r, .dst = "#L" };
            n += 1;
        }
        if (o.linux_layer) |r| {
            g.mounts[n] = .{ .kind = .dir, .src = r, .dst = "#L" };
            n += 1;
        }
        g.m = h9.Machine.init(gpa, std.testing.io, .{
            .engine = kind,
            .arch = o.arch,
            .mounts = g.mounts[0..n],
            .cwd = o.cwd,
            .policy = .{ .timeout_ns = o.timeout_s * std.time.ns_per_s, .writable = o.writable },
            .gfx = .{ .screen = .headless, .clipboard = o.clipboard },
            .gpu = if (o.gpu) .{} else null,
            .stdio = .{ .out = &g.out.writer, .err = &g.err.writer },
        }) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => return false,
            else => return e,
        };
        g.started = true;
        g.thread = try std.Thread.spawn(.{}, run, .{g});
        return true;
    }

    fn run(g: *GfxRun) void {
        g.status = if (g.m.run(g.prog, g.argv)) |st| switch (st) {
            .exited => |t| std.fmt.bufPrint(&g.sb, "exited {s}", .{t}),
            .killed => |t| std.fmt.bufPrint(&g.sb, "killed {s}", .{t}),
        } else |e| e;
        g.done.store(true, .release);
    }

    fn running(g: *GfxRun) bool {
        return !g.done.load(.acquire);
    }

    /// Waits for the run to end, and returns its status.
    fn wait(g: *GfxRun) ![]const u8 {
        if (g.thread) |t| t.join();
        g.thread = null;
        return g.status;
    }

    fn deinit(g: *GfxRun) void {
        if (g.thread) |t| t.join();
        if (g.started) g.m.deinit();
        if (g.bytes) |b| std.testing.allocator.free(b);
        g.out.deinit();
        g.err.deinit();
    }
};

fn sleepMs(ms: u64) void {
    std.Io.sleep(std.testing.io, .fromMilliseconds(@intCast(ms)), .awake) catch {};
}

/// Runs gfx fixture `text` on each engine that can, calling `act`
/// every 20 ms while it runs, and checks it exits cleanly; `check` then
/// looks at its output.
fn expectGfx(text: []const u8, clipboard: bool, act: ?*const fn () void, check: *const fn (out: []const u8) anyerror!void) !void {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .sud, .hcpu }) |kind| {
        var g: GfxRun = .{};
        defer g.deinit();
        if (!try g.start(kind, .{ .text = text, .clipboard = clipboard })) continue;
        if (act) |f| while (g.running()) {
            f();
            sleepMs(20);
        };
        const st = try g.wait();
        errdefer std.debug.print("engine {t}: {s}\nstderr: {s}\n", .{ kind, st, g.err.written() });
        try std.testing.expectEqualStrings("exited ", st);
        try check(g.out.written());
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

fn noCheck(_: []const u8) anyerror!void {}

test "--gfx binds /dev/draw, /dev/mouse, /dev/cursor and /dev/kbd [gfx]" {
    try expectGfx(@embedFile("gfx_binds"), true, null, noCheck);
}

test "reading /dev/draw/new reports the screen's size [gfx]" {
    try expectGfx(@embedFile("gfx_drawnew"), true, null, struct {
        fn check(out: []const u8) !void {
            // Twelve fields of 12 bytes: client, image id, chan, repl,
            // the rectangle and the clip rectangle.
            try std.testing.expectEqual(144, out.len);
            var f: [12][]const u8 = undefined;
            for (&f, 0..) |*x, i| x.* = std.mem.trim(u8, out[i * 12 ..][0..12], " ");
            const sz = gfx.headless.size().?;
            try std.testing.expectEqualStrings("0", f[1]);
            try std.testing.expectEqualStrings("x8r8g8b8", f[2]);
            for ([_]usize{ 4, 5 }) |i| try std.testing.expectEqualStrings("0", f[i]);
            try std.testing.expectEqual(sz.dx, try std.fmt.parseInt(u32, f[6], 10));
            try std.testing.expectEqual(sz.dy, try std.fmt.parseInt(u32, f[7], 10));
        }
    }.check);
}

/// The screen's pixel at x, y, as 0xRRGGBB.
fn pixelAt(px: []const u8, dx: u32, x: u32, y: u32) u32 {
    return std.mem.readInt(u32, px[(y * dx + x) * 4 ..][0..4], .little) & 0xFFFFFF;
}

test "a draw client's image reaches the screen [gfx]" {
    try expectGfx(@embedFile("gfx_draw"), true, null, struct {
        fn check(_: []const u8) !void {
            const sz = gfx.headless.size().?;
            const px = try std.testing.allocator.alloc(u8, sz.dx * sz.dy * 4);
            defer std.testing.allocator.free(px);
            try std.testing.expect(gfx.headless.pixels(px));
            // Red inside (10,10)-(60,60), the background around it.
            try std.testing.expectEqual(0xFF0000, pixelAt(px, sz.dx, 10, 10));
            try std.testing.expectEqual(0xFF0000, pixelAt(px, sz.dx, 59, 59));
            try std.testing.expect(pixelAt(px, sz.dx, 5, 5) != 0xFF0000);
            try std.testing.expect(pixelAt(px, sz.dx, 60, 60) != 0xFF0000);
        }
    }.check);
}

test "with -Dgpu=dawn, devdraw's screen reaches the headless screen through the presenter [gpu-screen]" {
    // zig build present runs this with H9_PRESENT=ref, on the reference
    // device; a -Dgpu=dawn build runs it on Dawn's.
    // The screen opens once per process, at the first [gfx] case above,
    // and the presenter with it.
    if (!gfx.has_headless or !gfx.present.active()) return error.SkipZigTest;
    const Ctx = struct {
        var before: u64 = 0;
    };
    Ctx.before = gfx.present.refUploaded();
    try expectGfx(@embedFile("gfx_draw"), true, null, struct {
        fn check(_: []const u8) !void {
            const sz = gfx.headless.size().?;
            const px = try std.testing.allocator.alloc(u8, sz.dx * sz.dy * 4);
            defer std.testing.allocator.free(px);
            try std.testing.expect(gfx.headless.pixels(px));
            try std.testing.expectEqual(0xFF0000, pixelAt(px, sz.dx, 10, 10));
            try std.testing.expectEqual(0xFF0000, pixelAt(px, sz.dx, 59, 59));
            try std.testing.expect(pixelAt(px, sz.dx, 60, 60) != 0xFF0000);
            try std.testing.expect(gfx.present.seq() > 0);
            // Only the damaged rows were uploaded: the 50x50 square, not
            // the screen (the screen's first frame is whole, so this
            // counts only once it has opened).
            if (std.mem.eql(u8, gfx.present.device(), "ref") and Ctx.before > 0) {
                const up = gfx.present.refUploaded() - Ctx.before;
                try std.testing.expect(up >= 50 * 50 * 4);
                try std.testing.expect(up < sz.dx * sz.dy * 4 / 4);
            }
        }
    }.check);
}

test "scanout's claim shows its frames on the headless screen until it's released [gpu-screen]" {
    // After the case above, so devdraw's screen has the red square.
    if (!gfx.has_headless or !gfx.present.active()) return error.SkipZigTest;
    const sz = gfx.headless.size() orelse return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const Owner = struct {
        w: std.atomic.Value(u32) = .init(0),
        h: std.atomic.Value(u32) = .init(0),
        fn resized(o: *anyopaque, w: c_int, h: c_int, scale: c_int) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(o));
            _ = scale;
            self.w.store(@intCast(w), .release);
            self.h.store(@intCast(h), .release);
        }
    };
    var a: Owner = .{};
    var b: Owner = .{};
    var err: [128]u8 = undefined;
    try std.testing.expectEqualStrings("", try gfx.present.claim(&a, Owner.resized, &err));
    try std.testing.expectEqual(sz.dx, a.w.load(.acquire));
    try std.testing.expectEqual(sz.dy, a.h.load(.acquire));
    try std.testing.expectEqualStrings("screen in use", try gfx.present.claim(&b, Owner.resized, &err));

    // A green frame, as a scanout client's ring texture read back.
    const green = try gpa.alloc(u8, sz.dx * sz.dy * 4);
    defer gpa.free(green);
    var i: usize = 0;
    while (i < green.len) : (i += 4) @memcpy(green[i..][0..4], &[_]u8{ 0, 0xFF, 0, 0xFF });
    gfx.present.frame(&a, green, sz.dx, sz.dy);
    const px = try gpa.alloc(u8, sz.dx * sz.dy * 4);
    defer gpa.free(px);
    try std.testing.expect(gfx.headless.pixels(px));
    try std.testing.expectEqual(0x00FF00, pixelAt(px, sz.dx, 10, 10));
    try std.testing.expectEqual(0x00FF00, pixelAt(px, sz.dx, sz.dx - 1, sz.dy - 1));

    // Released, devdraw's screen is back.
    gfx.present.release(&a);
    try std.testing.expect(gfx.headless.pixels(px));
    try std.testing.expectEqual(0xFF0000, pixelAt(px, sz.dx, 10, 10));
    try std.testing.expect(pixelAt(px, sz.dx, sz.dx - 1, sz.dy - 1) != 0x00FF00);
    try std.testing.expectEqualStrings("", try gfx.present.claim(&b, Owner.resized, &err));
    gfx.present.release(&b);
}

// h9wl (design/wayland-compositor.md): a Linux guest's Wayland compositor
// on scanout. zig build present runs these on a -Dgpu=dawn build, with
// h9wl from zig build h9wl in H9_TEST_H9WL and its Linux root from
// scripts/fetch.sh gui, for the host's architecture: amd64 on x86_64 hosts
// and arm64 on arm64 ones, where the hypervisor runs it.

/// h9wl's and its Linux root's architecture: the host's.
const h9wl_arm64 = builtin.cpu.arch == .aarch64;

/// h9wl's directory and its Linux root, or null to skip.
fn h9wlPaths(buf: *[2][std.fs.max_path_bytes]u8) !?[2][]const u8 {
    if (!std.mem.eql(u8, h9.build_info.gpu, "dawn")) return null;
    if (builtin.cpu.arch != .x86_64 and !h9wl_arm64) return null;
    if (!gfx.has_headless or !gfx.present.active()) return null;
    var map = try std.testing.environ.createMap(std.testing.allocator);
    defer map.deinit();
    const dir = map.get("H9_TEST_H9WL") orelse return null;
    const lr = map.get("H9_TEST_LINUX_ROOT") orelse return null;
    const a = if (h9wl_arm64) "arm64" else "amd64";
    const d = try std.fmt.bufPrint(&buf[0], "{s}/{s}-musl", .{ dir, a });
    const r = try std.fmt.bufPrint(&buf[1], "{s}/gui-{s}", .{ lr, a });
    var cb: [std.fs.max_path_bytes + 16]u8 = undefined;
    std.Io.Dir.cwd().access(std.testing.io, try std.fmt.bufPrint(&cb, "{s}/h9wl", .{d}), .{}) catch return null;
    std.Io.Dir.cwd().access(std.testing.io, try std.fmt.bufPrint(&cb, "{s}/usr/bin/Xwayland", .{r}), .{}) catch return null;
    return .{ d, r };
}

/// Starts h9wl in a Linux machine on the headless screen with `prog`,
/// with h9wl's `flags`.
fn startH9wl(g: *GfxRun, paths: [2][]const u8, prog: []const u8) !bool {
    return startH9wlWith(g, paths, "./h9wl", prog);
}

/// `cmd` is h9wl's command line, which may start with environment
/// assignments.
fn startH9wlWith(g: *GfxRun, paths: [2][]const u8, cmd: []const u8, prog: []const u8) !bool {
    return startH9wlLayer(g, paths, null, cmd, prog);
}

/// With `layer` on the Linux root too.
fn startH9wlLayer(g: *GfxRun, paths: [2][]const u8, layer: ?[]const u8, cmd: []const u8, prog: []const u8) !bool {
    var sb: [512]u8 = undefined;
    const script = try std.fmt.bufPrint(&sb, "export XDG_RUNTIME_DIR=/tmp/xdg; mkdir -p $XDG_RUNTIME_DIR; chmod 700 $XDG_RUNTIME_DIR; cd /mnt/term/cwd && exec env {s} -- {s}", .{ cmd, prog });
    g.script_buf = sb;
    g.script_argv = .{ "sh", "-c", g.script_buf[0..script.len] };
    // arm64 on the host's hypervisor (HVF or KVM); amd64 with sud on
    // Linux, and elsewhere (an Intel Mac) the emulator.
    const kind: engine.Choice = if (h9wl_arm64) .auto else if (builtin.os.tag == .linux) .sud else .hcpu;
    const arch: engine.Arch = if (h9wl_arm64) .arm64 else .amd64;
    return g.start(kind, .{ .guest = "/bin/sh", .argv = &g.script_argv, .linux_root = paths[1], .linux_layer = layer, .cwd = paths[0], .arch = arch, .gpu = true, .timeout_s = 60 });
}

/// Waits up to `ms` for the screen's pixel at x, y to be `want`.
fn waitPixel(x: u32, y: u32, want: u32, ms: u64) !bool {
    const sz = gfx.headless.size() orelse return false;
    const px = try std.testing.allocator.alloc(u8, sz.dx * sz.dy * 4);
    defer std.testing.allocator.free(px);
    var t: u64 = 0;
    while (t < ms) : (t += 50) {
        if (gfx.headless.pixels(px) and pixelAt(px, sz.dx, x, y) == want) return true;
        sleepMs(50);
    }
    return false;
}

/// Waits up to `ms` for the screen's pixel at x, y to be within `tol` of
/// `want` in each channel, and prints the last one it saw if it isn't.
fn waitPixelNear(x: u32, y: u32, want: u32, tol: u8, ms: u64) !bool {
    const sz = gfx.headless.size() orelse return false;
    const px = try std.testing.allocator.alloc(u8, sz.dx * sz.dy * 4);
    defer std.testing.allocator.free(px);
    var t: u64 = 0;
    var last: u32 = 0;
    while (t < ms) : (t += 50) {
        if (gfx.headless.pixels(px)) {
            last = pixelAt(px, sz.dx, x, y);
            var near = true;
            for (0..3) |i| {
                const a: i32 = @intCast(last >> @intCast(i * 8) & 0xff);
                const b: i32 = @intCast(want >> @intCast(i * 8) & 0xff);
                if (@abs(a - b) > tol) near = false;
            }
            if (near) return true;
        }
        sleepMs(50);
    }
    std.debug.print("pixel {d},{d}: {x:0>6}, not {x:0>6}\n", .{ x, y, last, want });
    return false;
}

/// Waits up to `ms` for `needle` in the run's output.
fn waitOut(g: *GfxRun, needle: []const u8, ms: u64) bool {
    var t: u64 = 0;
    while (t < ms) : (t += 50) {
        if (std.mem.indexOf(u8, g.out.written(), needle) != null) return true;
        if (!g.running()) return std.mem.indexOf(u8, g.out.written(), needle) != null;
        sleepMs(50);
    }
    return false;
}

test "a wl_shm client's window shows in the headless screen through h9wl [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    if (!try startH9wl(&g, paths, "./wlfill -t 20 -c 20c040")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "wlfill: shown", 30000));
    // h9wl places its first window at 32, 32; wlfill's is 200x150.
    try std.testing.expect(try waitPixel(100, 100, 0x20c040, 5000));
    try std.testing.expect(!try waitPixel(250, 250, 0x20c040, 100));
}

test "an X11 program's window shows through Xwayland [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    // Xwayland is rootful and fills the screen, so the X11 window is where
    // X puts it; xterm's background fills it.
    if (!try startH9wlWith(&g, paths, "./h9wl --xwayland", "sh -c 'xterm -geometry 40x10+100+100 -bg \"#2040c0\" & sleep 15; kill $!'")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(try waitPixel(150, 130, 0x2040c0, 30000));
    // Xwayland's root, around it, is black.
    try std.testing.expect(try waitPixel(10, 10, 0x000000, 1000));
}

test "Xwayland's root follows the screen when it resizes [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    // The second xterm is past the 1024x768 root's corner, so it shows only
    // once the root grows with the screen; a root that kept its size and
    // was scaled to the screen would never show it.
    if (!try startH9wlWith(&g, paths, "./h9wl --xwayland", "sh -c 'xterm -geometry 40x10+100+100 -bg \"#2040c0\" & a=$!; xterm -geometry 20x4+1200+800 -bg \"#c04020\" & b=$!; sleep 30; kill $a $b'")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    defer restoreScreen();
    try std.testing.expect(try waitPixel(150, 130, 0x2040c0, 30000));
    try std.testing.expect(resizeScreen(1600, 1000));
    try std.testing.expect(try waitPixel(1230, 820, 0xc04020, 10000));
    // The first stays where X put it, unscaled, on the black root.
    try std.testing.expect(try waitPixel(150, 130, 0x2040c0, 1000));
    try std.testing.expect(try waitPixel(1550, 50, 0x000000, 1000));
}

/// Resizes the headless screen and waits up to 5 s for it to take the size.
fn resizeScreen(dx: u32, dy: u32) bool {
    gfx.headless.resize(dx, dy);
    var t: u64 = 0;
    while (t < 5000) : (t += 50) {
        const sz = gfx.headless.size() orelse return false;
        if (sz.dx == dx and sz.dy == dy) return true;
        sleepMs(50);
    }
    return false;
}

/// Puts the headless screen back at its 1024x768, for the cases after a
/// resize.
fn restoreScreen() void {
    _ = resizeScreen(1024, 768);
}

test "a WebGPU client's frames reach h9wl through h9_gpu_buffer_v1, with no upload [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    // wlgpu shows two exported textures in turn; H9WL_DEBUG logs every
    // wl_shm upload, and there must be none.
    if (!try startH9wlWith(&g, paths, "H9WL_DEBUG=1 ./h9wl", "./wlgpu -t 8 -c 2060e0")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "wlgpu: shown", 30000));
    try std.testing.expect(try waitPixel(100, 100, 0x2060e0, 5000));
    // h9wl gave the first texture back, and wlgpu could take it again.
    try std.testing.expect(waitOut(&g, "wlgpu: released", 5000));
    try std.testing.expect(std.mem.indexOf(u8, g.err.written(), "h9wl: upload") == null);
}

/// zig build vulkan-driver's output, zig-out/vulkan-driver, where it has
/// wlvk for the host's architecture and musl, or null.
fn vulkanDriverPath(buf: *[std.fs.max_path_bytes]u8) !?[]const u8 {
    var map = try std.testing.environ.createMap(std.testing.allocator);
    defer map.deinit();
    const dir = try std.fmt.bufPrint(buf, "{s}", .{map.get("H9_TEST_VULKAN_DRIVER") orelse return null});
    var cb: [std.fs.max_path_bytes + 32]u8 = undefined;
    std.Io.Dir.cwd().access(std.testing.io, try std.fmt.bufPrint(&cb, "{s}/{s}-musl/wlvk", .{ dir, if (h9wl_arm64) "arm64" else "amd64" }), .{}) catch return null;
    return dir;
}

fn vulkanSwapchain(srgb: bool) !void {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var db: [std.fs.max_path_bytes]u8 = undefined;
    const driver = try vulkanDriverPath(&db) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    // zig-out/vulkan-driver is a layer on the Linux root, so wlvk is
    // /amd64-musl/wlvk (or arm64's), with the driver and its libraries
    // beside it. Its swapchain images are shared textures, so H9WL_DEBUG
    // logs no wl_shm upload; it presents for 4 seconds, taking each image
    // back from h9wl many times.
    var pb2: [64]u8 = undefined;
    const prog = try std.fmt.bufPrint(&pb2, "/{s}-musl/wlvk -t 4 -c 2060e0{s}", .{ if (h9wl_arm64) "arm64" else "amd64", if (srgb) " -srgb" else "" });
    if (!try startH9wlLayer(&g, paths, driver, "H9WL_DEBUG=1 ./h9wl", prog)) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "wlvk: shown", 30000));
    // sRGB's encoding of the decoded color may round a step either way.
    try std.testing.expect(try waitPixelNear(100, 100, 0x2060e0, if (srgb) 1 else 0, 5000));
    try std.testing.expect(waitOut(&g, " frames", 15000));
    try std.testing.expect(std.mem.indexOf(u8, g.err.written(), "h9wl: upload") == null);
}

test "a Vulkan program's swapchain reaches h9wl through h9_gpu_buffer_v1, with no upload [vulkan-driver]" {
    try vulkanSwapchain(false);
}

test "an sRGB swapchain draws through the shared texture's sRGB view [vulkan-driver]" {
    try vulkanSwapchain(true);
}

test "a key and a click injected by the headless hooks reach a Wayland client [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    if (!try startH9wl(&g, paths, "./wlfill -t 20 -c 20c040")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "wlfill: shown", 30000));
    try std.testing.expect(waitOut(&g, "focus", 5000));
    gfx.headless.mouse(100, 100, 0);
    try std.testing.expect(waitOut(&g, "enter ", 5000));
    gfx.headless.mouse(100, 100, 1);
    gfx.headless.mouse(100, 100, 0);
    // evdev's BTN_LEFT, pressed and released.
    try std.testing.expect(waitOut(&g, "button 272 1", 5000));
    try std.testing.expect(waitOut(&g, "button 272 0", 5000));
    gfx.headless.key('a');
    // evdev's KEY_A.
    try std.testing.expect(waitOut(&g, "key 30 1", 5000));
    try std.testing.expect(waitOut(&g, "key 30 0", 5000));
}

test "a client that draws its own frame gets no title bar from h9wl [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    if (!try startH9wl(&g, paths, "./wlfill -t 20 -c 20c040 -csd")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "deco client", 30000));
    try std.testing.expect(waitOut(&g, "wlfill: shown", 30000));
    // The window starts at 32, 32, where a title bar would be.
    try std.testing.expect(try waitPixel(100, 40, 0x20c040, 5000));
}

test "an interactive resize from a client's frame resizes its window [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    if (!try startH9wl(&g, paths, "./wlfill -t 20 -c 20c040 -csd -resize")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "wlfill: shown", 30000));
    // wlfill's 200x150 window is at 32, 32; a press in it starts a resize
    // from its bottom-right corner, which the drag moves by 100, 50.
    gfx.headless.mouse(220, 170, 0);
    try std.testing.expect(waitOut(&g, "enter ", 5000));
    gfx.headless.mouse(220, 170, 1);
    try std.testing.expect(waitOut(&g, "button 272 1", 5000));
    sleepMs(200);
    gfx.headless.mouse(270, 195, 1);
    gfx.headless.mouse(320, 220, 1);
    gfx.headless.mouse(320, 220, 0);
    try std.testing.expect(waitOut(&g, "size 300x200", 5000));
    // Inside the new corner, away from the cursor at 320, 220.
    try std.testing.expect(try waitPixel(300, 210, 0x20c040, 5000));
}

test "damage in a window's coordinates covers a buffer scaled by a viewport [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    // wlfill's 200x150 window, at 32, 32 with its own frame, shows a
    // 400x300 buffer through a viewport, as Chromium's windows do on a
    // scale-2 output, then refills it and damages the window's 200x150.
    // That damage is the whole buffer, not its top-left quarter.
    if (!try startH9wl(&g, paths, "./wlfill -t 20 -c 20c040 -csd -vp 2060e0")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "refilled", 30000));
    try std.testing.expect(try waitPixel(212, 172, 0x2060e0, 5000));
    try std.testing.expect(try waitPixel(60, 60, 0x2060e0, 1000));
}

test "/dev/screen in the machine shows h9wl's frames on the headless screen [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    var g: GfxRun = .{};
    defer g.deinit();
    // The pixel at 100, 100 of the 1024-wide XRGB32 screen, after
    // image(6)'s 60-byte header: blue, green, red.
    if (!try startH9wlWith(&g, paths, "./h9wl", "sh -c './wlfill -t 20 -c 20c040 & sleep 3; dd if=/9/dev/screen bs=1 skip=410060 count=3 2>/dev/null | od -An -tx1; kill $!'")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, " 40 c0 20", 30000));
}

test "the clipboard passes between a Wayland client and /dev/snarf [wayland-compositor]" {
    var pb: [2][std.fs.max_path_bytes]u8 = undefined;
    const paths = try h9wlPaths(&pb) orelse return error.SkipZigTest;
    // The host's clipboard is the window's snarf: from it to a client...
    gfx.headless.setClipboard("from plan 9");
    {
        var g: GfxRun = .{};
        defer g.deinit();
        if (!try startH9wl(&g, paths, "./wlfill -t 8")) return error.SkipZigTest;
        errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
        try std.testing.expect(waitOut(&g, "paste from plan 9", 30000));
    }
    // ...and from a client to it.
    var g: GfxRun = .{};
    defer g.deinit();
    if (!try startH9wl(&g, paths, "./wlfill -t 8 -copy 'from wayland'")) return error.SkipZigTest;
    errdefer std.debug.print("out: {s}\nerr: {s}\n", .{ g.out.written(), g.err.written() });
    try std.testing.expect(waitOut(&g, "copied", 30000));
    var cb: [64]u8 = undefined;
    var t: u64 = 0;
    while (t < 5000 and !std.mem.eql(u8, gfx.headless.clipboard(&cb), "from wayland")) : (t += 50) sleepMs(50);
    try std.testing.expectEqualStrings("from wayland", gfx.headless.clipboard(&cb));
}

test "a key injected into the window reaches /dev/kbd [gfx]" {
    try expectGfx(@embedFile("gfx_kbd"), true, struct {
        fn act() void {
            gfx.headless.key('a');
        }
    }.act, struct {
        fn check(out: []const u8) !void {
            // kbdfs's format: 'k' and the keys held for a press, 'c' and
            // the character typed, 'K' and the keys still held for a
            // release, each ending in a NUL.
            errdefer std.debug.print("kbd: {any}\n", .{out});
            try std.testing.expectEqualStrings("ka\x00", out);
        }
    }.check);
}

test "a mouse event injected into the window reaches /dev/mouse [gfx]" {
    try expectGfx(@embedFile("gfx_mouse"), true, struct {
        fn act() void {
            gfx.headless.mouse(100, 200, 1);
        }
    }.act, struct {
        fn check(out: []const u8) !void {
            errdefer std.debug.print("mouse: {s}\n", .{out});
            try std.testing.expectEqual(49, out.len);
            try std.testing.expectEqual('m', out[0]);
            var it = std.mem.tokenizeScalar(u8, out[1..], ' ');
            try std.testing.expectEqualStrings("100", it.next().?);
            try std.testing.expectEqualStrings("200", it.next().?);
            try std.testing.expectEqualStrings("1", it.next().?);
        }
    }.check);
}

test "/dev/snarf reads and writes the host clipboard [gfx]" {
    gfx.headless.setClipboard("host");
    try expectGfx(@embedFile("gfx_snarf"), true, null, struct {
        fn check(out: []const u8) !void {
            var buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("guest", gfx.headless.clipboard(&buf));
            try std.testing.expectEqualStrings("host|guest", out);
            gfx.headless.setClipboard("host");
        }
    }.check);
}

test "with --gfx=noclip, /dev/snarf keeps its text but leaves the host clipboard alone [gfx]" {
    gfx.headless.setClipboard("host");
    try expectGfx(@embedFile("gfx_snarf"), false, null, struct {
        fn check(out: []const u8) !void {
            var buf: [64]u8 = undefined;
            try std.testing.expectEqualStrings("host", gfx.headless.clipboard(&buf));
            // The private buffer starts empty, and holds what's written;
            // a second engine's run sees the first's.
            try std.testing.expect(std.mem.eql(u8, "|guest", out) or std.mem.eql(u8, "guest|guest", out));
        }
    }.check);
}

test "closing the window posts hangup and ends the run [gfx]" {
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .sud, .hcpu }) |kind| {
        var g: GfxRun = .{};
        defer g.deinit();
        if (!try g.start(kind, .{ .text = @embedFile("gfx_sleep"), .timeout_s = 50 })) continue;
        sleepMs(500);
        try std.testing.expect(g.running());
        gfx.headless.close();
        const st = try g.wait();
        errdefer std.debug.print("engine {t}: {s}\n", .{ kind, st });
        try std.testing.expectEqualStrings("killed hangup", st);
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "a second machine in the process gets GfxInUse [gfx]" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const opts: h9.Machine.Options = .{ .engine = .hcpu, .arch = .arm64, .gfx = .{ .screen = .headless }, .stdio = .{ .out = &out.writer, .err = &out.writer } };
    var a = h9.Machine.init(gpa, std.testing.io, opts) catch |e| switch (e) {
        error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    try std.testing.expectError(error.GfxInUse, h9.Machine.init(gpa, std.testing.io, opts));
    // A machine without a window is fine alongside it.
    var plain = try h9.Machine.init(gpa, std.testing.io, .{ .engine = .hcpu, .arch = .arm64, .stdio = opts.stdio });
    plain.deinit();
    a.deinit();
    var b = try h9.Machine.init(gpa, std.testing.io, opts);
    b.deinit();
}

test "a second machine in the process gets GfxInUse for the headless screen [headless-screen]" {
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const opts: h9.Machine.Options = .{ .engine = .hcpu, .arch = .arm64, .gfx = .{ .screen = .headless }, .stdio = .{ .out = &out.writer, .err = &out.writer } };
    var a = h9.Machine.init(gpa, std.testing.io, opts) catch |e| switch (e) {
        error.EngineNotBuilt, error.WrongArch => return error.SkipZigTest,
        else => return e,
    };
    // Deferred, so a failed check below still gives the screen up for
    // the [gfx] cases that follow.
    defer a.deinit();
    try std.testing.expectError(error.GfxInUse, h9.Machine.init(gpa, std.testing.io, opts));
    // A window is the same screen, so it's in use too, or not built, or
    // there is no display for it (on macOS, a test never hands its main
    // thread to gfx.main).
    var wopts = opts;
    wopts.gfx = .{};
    if (h9.Machine.init(gpa, std.testing.io, wopts)) |m| {
        var mm = m;
        mm.deinit();
        return error.WindowBesideHeadless;
    } else |e| try std.testing.expect(e == error.GfxInUse or e == error.GfxNotBuilt or e == error.GfxUnavailable);
}

test "with Options.gfx.screen = .headless, the hooks reach the machine's screen in a windowed build [headless-screen]" {
    // In every build with the headless screen, windowed or not (zig build
    // test -Dgfx=x11 runs this one with a window backend linked in): the
    // fixture draws, and the hooks see its pixels and send it a key.
    if (!gfx.has_headless) return error.SkipZigTest;
    try expectGfx(@embedFile("gfx_draw"), true, null, struct {
        fn check(_: []const u8) !void {
            const sz = gfx.headless.size() orelse return error.NoScreen;
            const px = try std.testing.allocator.alloc(u8, sz.dx * sz.dy * 4);
            defer std.testing.allocator.free(px);
            try std.testing.expect(gfx.headless.pixels(px));
            try std.testing.expectEqual(0xFF0000, pixelAt(px, sz.dx, 10, 10));
        }
    }.check);
    try expectGfx(@embedFile("gfx_kbd"), true, struct {
        fn act() void {
            gfx.headless.key('a');
        }
    }.act, struct {
        fn check(out: []const u8) !void {
            try std.testing.expectEqualStrings("ka\x00", out);
        }
    }.check);
}

/// The root tree for the cases that run rio and acme, from
/// H9_TEST_ROOT (zig build test sets it), or null to skip them.
fn gfxRoot(buf: []u8) ?[]const u8 {
    var map = std.testing.environ.createMap(std.testing.allocator) catch return null;
    defer map.deinit();
    const v = map.get("H9_TEST_ROOT") orelse return null;
    var hb: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.Io.Dir.cwd().realPathFile(std.testing.io, v, &hb) catch return null;
    const p = hb[0..path];
    var lb: [std.fs.max_path_bytes + 32]u8 = undefined;
    const rio = std.fmt.bufPrint(&lb, "{s}/arm64/bin/rio", .{p}) catch return null;
    std.Io.Dir.cwd().access(std.testing.io, rio, .{}) catch return null;
    // The machine's root is a #U path: /C:/a/b on Windows.
    if (p.len + 1 > buf.len) return null;
    return kernPath(buf, p);
}

test "rio starts, and a window's rc runs a command typed into it [gfx]" {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = gfxRoot(&rb) orelse return error.SkipZigTest;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .sud, .hcpu }) |kind| {
        gfx.headless.setClipboard("");
        var g: GfxRun = .{};
        defer g.deinit();
        if (!try g.start(kind, .{ .guest = "/bin/rio", .argv = &.{ "rio", "-i", "window rc" }, .root = root, .timeout_s = 120 })) continue;
        // Keys typed before rio reads /dev/kbd are dropped, so the line
        // is typed again until the clipboard has what it writes.
        var buf: [64]u8 = undefined;
        var waited: u32 = 0;
        while (g.running() and waited < 90_000) : (waited += 100) {
            if (waited % 3000 == 0) for ("echo hi > /dev/snarf\n") |ch| gfx.headless.key(ch);
            if (std.mem.eql(u8, gfx.headless.clipboard(&buf), "hi\n")) break;
            sleepMs(100);
        }
        errdefer std.debug.print("engine {t}: stderr: {s}\n", .{ kind, g.err.written() });
        try std.testing.expectEqualStrings("hi\n", gfx.headless.clipboard(&buf));
        gfx.headless.close();
        _ = try g.wait();
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

test "acme starts inside rio [gfx]" {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const root = gfxRoot(&rb) orelse return error.SkipZigTest;
    var ran: usize = 0;
    for ([_]engine.Choice{ .hvf, .sud, .hcpu }) |kind| {
        var g: GfxRun = .{};
        defer g.deinit();
        if (!try g.start(kind, .{ .guest = "/bin/rio", .argv = &.{ "rio", "-i", "window -r 0 0 640 480 acme" }, .root = root, .timeout_s = 120 })) continue;
        // acme's body is pale yellow, a color nothing else here draws.
        const sz_wait = 90_000;
        var waited: u32 = 0;
        var yellow: usize = 0;
        while (g.running() and waited < sz_wait) : (waited += 500) {
            sleepMs(500);
            const sz = gfx.headless.size() orelse continue;
            const px = try std.testing.allocator.alloc(u8, sz.dx * sz.dy * 4);
            defer std.testing.allocator.free(px);
            if (!gfx.headless.pixels(px)) continue;
            yellow = 0;
            var i: usize = 0;
            while (i < px.len) : (i += 4) {
                if (std.mem.readInt(u32, px[i..][0..4], .little) & 0xFFFFFF == 0xFFFFEA) yellow += 1;
            }
            if (yellow > 10_000) break;
        }
        errdefer std.debug.print("engine {t}: {d} acme-yellow pixels; stderr: {s}\n", .{ kind, yellow, g.err.written() });
        try std.testing.expect(yellow > 10_000);
        gfx.headless.close();
        _ = try g.wait();
        ran += 1;
    }
    if (ran == 0) return error.SkipZigTest;
}

/// `s` repeated `n` times, at compile time.
inline fn rep(comptime s: []const u8, comptime n: usize) *const [s.len * n]u8 {
    comptime {
        var out: [s.len * n]u8 = undefined;
        for (0..n) |i| @memcpy(out[i * s.len ..][0..s.len], s);
        const final = out;
        return &final;
    }
}

// An `.fd` mount (design/epoch-0/fd-mounts.md): a 9P server on a host descriptor
// the test holds, as an embedder's in-process server would, mounted from
// Machine.Options without a socket on disk. The fixtures run on the
// emulator, which runs everywhere, and on HVF where it's here.

const fdserver = @import("fdserver.zig");
const Mem9p = fdserver.Mem9p;
const DotlServer = h9.dotl_test_server;

const FdRun = struct {
    status: []const u8,
    out: []const u8,
    err: []const u8,
};

/// Runs fixture `text` with `argv` in a machine with `mounts` (and `ns`)
/// on the first engine of `fd_backends` that runs here, or returns null.
fn runFd(arena: std.mem.Allocator, mounts: []const h9.Machine.Mount, ns: []const []const u8, text: []const u8, argv: []const []const u8) !?FdRun {
    for (fd_backends) |kind| {
        var m = h9.Machine.init(arena, std.testing.io, fdOptions(kind, mounts, ns)) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        defer m.deinit();
        return try runFdOn(arena, &m, text, argv);
    }
    return null;
}

const fd_backends = [_]engine.Choice{ .hvf, .hcpu };

/// The writers a machine is made with, before `runFdOn` gives it its own.
var fd_sink: std.Io.Writer.Discarding = .init(&.{});

fn fdOptions(kind: engine.Choice, mounts: []const h9.Machine.Mount, ns: []const []const u8) h9.Machine.Options {
    return .{
        .engine = kind,
        .arch = .arm64,
        .mounts = mounts,
        .ns = ns,
        .guest_tools = false,
        .policy = .{ .timeout_ns = 20 * std.time.ns_per_s },
        .stdio = .{ .out = &fd_sink.writer, .err = &fd_sink.writer },
    };
}

/// One run of `text` in `m`, with its output caught.
fn runFdOn(arena: std.mem.Allocator, m: *h9.Machine, text: []const u8, argv: []const []const u8) !FdRun {
    const bytes = try image(arena, .arm64, text);
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    m.opts.stdio.out = &out.writer;
    m.opts.stdio.err = &err.writer;
    const status = try m.run(.{ .bytes = bytes }, argv);
    return .{
        .status = switch (status) {
            .exited => |t| try std.fmt.allocPrint(arena, "exited {s}", .{t}),
            .killed => |t| try std.fmt.allocPrint(arena, "killed {s}", .{t}),
        },
        .out = out.written(),
        .err = err.written(),
    };
}

/// A server of type `S` on one end of a socketpair, and the other end
/// for the machine; or on two pipes with `pair`.
fn FdServer(comptime S: type) type {
    return struct {
        pump: fdserver.Pump(S),
        /// The machine's: read from, and written to unless `w` is set.
        r: fdserver.fd_t,
        w: ?fdserver.fd_t = null,

        const Self = @This();

        fn start(f: *Self, server: *S, pair: bool) !void {
            if (pair) {
                const to_h9 = try fdserver.pipe();
                const to_srv = try fdserver.pipe();
                f.* = .{ .pump = .{ .server = server, .rd = to_srv[0], .wr = to_h9[1] }, .r = to_h9[0], .w = to_srv[1] };
            } else {
                const sv = try fdserver.socketPair();
                f.* = .{ .pump = .{ .server = server, .rd = sv[1], .wr = sv[1] }, .r = sv[0] };
            }
            try f.pump.start();
        }

        fn mount(f: *const Self, dst: []const u8) h9.Machine.Mount {
            return .{ .kind = .fd, .fd = f.r, .fd_write = f.w, .dst = dst };
        }

        /// Closes the machine's ends, which ends the server's thread once
        /// h9 has closed its copies too.
        fn stop(f: *Self) !void {
            fdserver.closeFd(f.r);
            if (f.w) |w| fdserver.closeFd(w);
            f.pump.join();
            fdserver.closeFd(f.pump.rd);
            if (f.pump.wr != f.pump.rd) fdserver.closeFd(f.pump.wr);
            if (f.pump.err) |e| {
                std.debug.print("the server's thread: {t}\n", .{e});
                return e;
            }
        }
    };
}

fn posixOnly() !void {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
}

test "an .fd mount serves / from a socketpair the embedder holds [fd-mounts]" {
    try posixOnly();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s = try Mem9p.init(std.testing.allocator);
    defer s.deinit();
    try s.add("hello", "hi from the embedder\n");
    var f: FdServer(Mem9p) = undefined;
    try f.start(s, false);
    const got = runFd(arena.allocator(), &.{f.mount("/")}, &.{}, @embedFile("fdmount_cat"), &.{ "cat", "/hello" });
    try f.stop();
    const r = try got orelse return error.SkipZigTest;
    errdefer std.debug.print("err: {s}\n", .{r.err});
    try std.testing.expectEqualStrings("exited ", r.status);
    try std.testing.expectEqualStrings("hi from the embedder\n", r.out);
}

test "an .fd mount at /n/x and at /srv/x, with spec and user [fd-mounts]" {
    try posixOnly();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        const s = try Mem9p.init(std.testing.allocator);
        defer s.deinit();
        try s.add("f", "at /n/x\n");
        var f: FdServer(Mem9p) = undefined;
        try f.start(s, false);
        var mt = f.mount("/n/x");
        mt.spec = "sub";
        mt.user = "embedder";
        const got = runFd(a, &.{ .{ .kind = .tmp, .dst = "/" }, mt }, &.{}, @embedFile("fdmount_cat"), &.{ "cat", "/n/x/f" });
        try f.stop();
        const r = try got orelse return error.SkipZigTest;
        errdefer std.debug.print("err: {s}\n", .{r.err});
        try std.testing.expectEqualStrings("exited ", r.status);
        try std.testing.expectEqualStrings("at /n/x\n", r.out);
        try std.testing.expectEqualStrings("sub", s.aname[0..s.aname_len]);
        try std.testing.expectEqualStrings("embedder", s.uname[0..s.uname_len]);
    }
    {
        // Posted, not mounted: the namespace file mounts it.
        const s = try Mem9p.init(std.testing.allocator);
        defer s.deinit();
        try s.add("f", "from /srv/x\n");
        var f: FdServer(Mem9p) = undefined;
        try f.start(s, false);
        const got = runFd(a, &.{ .{ .kind = .tmp, .dst = "/" }, f.mount("/srv/x") }, &.{"mount -c /srv/x /n/y"}, @embedFile("fdmount_cat"), &.{ "cat", "/n/y/f" });
        try f.stop();
        const r = try got orelse return error.SkipZigTest;
        errdefer std.debug.print("err: {s}\n", .{r.err});
        try std.testing.expectEqualStrings("exited ", r.status);
        try std.testing.expectEqualStrings("from /srv/x\n", r.out);
    }
}

/// The pipe-pair case, on any host: two pipes, one each way.
fn expectPipePair() !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s = try Mem9p.init(std.testing.allocator);
    defer s.deinit();
    try s.add("hello", "over two pipes\n");
    var f: FdServer(Mem9p) = undefined;
    try f.start(s, true);
    const got = runFd(arena.allocator(), &.{f.mount("/")}, &.{}, @embedFile("fdmount_cat"), &.{ "cat", "/hello" });
    try f.stop();
    const r = try got orelse return error.SkipZigTest;
    errdefer std.debug.print("err: {s}\n", .{r.err});
    try std.testing.expectEqualStrings("exited ", r.status);
    try std.testing.expectEqualStrings("over two pipes\n", r.out);
}

test "an .fd mount with fd_write serves 9P over a pipe pair [fd-mounts]" {
    try expectPipePair();
}

test "an .fd mount with up on / keeps the guest's writes in the embedder's server [fd-mounts, upper-layers]" {
    try posixOnly();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s = try Mem9p.init(std.testing.allocator);
    defer s.deinit();
    var f: FdServer(Mem9p) = undefined;
    try f.start(s, false);
    var mt = f.mount("/");
    mt.access = .up;
    const got = runFd(arena.allocator(), &.{ .{ .kind = .tmp, .dst = "/" }, mt }, &.{}, @embedFile("fdmount_create"), &.{ "create", "/f" });
    try f.stop();
    const r = try got orelse return error.SkipZigTest;
    errdefer std.debug.print("err: {s}\n", .{r.err});
    try std.testing.expectEqualStrings("exited ", r.status);
    try std.testing.expectEqualStrings("up\n", s.read("f") orelse return error.NotInServer);
}

test "the embedder's descriptor stays open, and a second run uses it [fd-mounts]" {
    try posixOnly();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try Mem9p.init(std.testing.allocator);
    defer s.deinit();
    try s.add("hello", "again\n");
    var f: FdServer(Mem9p) = undefined;
    try f.start(s, false);
    const mounts = [_]h9.Machine.Mount{f.mount("/")};
    var ran = false;
    for (fd_backends) |kind| {
        var m = h9.Machine.init(a, std.testing.io, fdOptions(kind, &mounts, &.{})) catch |e| switch (e) {
            error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => continue,
            else => return e,
        };
        var first: u32 = 0;
        for (0..2) |i| {
            const r = try runFdOn(a, &m, @embedFile("fdmount_cat"), &.{ "cat", "/hello" });
            errdefer std.debug.print("err: {s}\n", .{r.err});
            try std.testing.expectEqualStrings("exited ", r.status);
            try std.testing.expectEqualStrings("again\n", r.out);
            try std.testing.expect(fdserver.isOpen(f.r));
            // Each run starts its session over with a Tversion of its own
            // on the same stream. How many depends on the dialect's
            // negotiation, so only that the second run sent more counts.
            if (i == 0) first = @atomicLoad(u32, &f.pump.server.versions, .acquire);
        }
        try std.testing.expect(first > 0);
        try std.testing.expect(@atomicLoad(u32, &f.pump.server.versions, .acquire) > first);
        m.deinit();
        try std.testing.expect(fdserver.isOpen(f.r));
        ran = true;
        break;
    }
    try f.stop();
    if (!ran) return error.SkipZigTest;
}

test "an .fd mount without fd, or fd_write on another kind, is PolicyConflict [fd-mounts]" {
    var why: []const u8 = "";
    try std.testing.expectError(error.PolicyConflict, h9.Machine.initExplained(std.testing.allocator, std.testing.io, .{
        .mounts = &.{.{ .kind = .fd, .dst = "/n/x" }},
        .stdio = .{ .out = &fd_sink.writer, .err = &fd_sink.writer },
    }, &why));
    try std.testing.expectEqualStrings("fd: an .fd mount needs one", why);
    why = "";
    try std.testing.expectError(error.PolicyConflict, h9.Machine.initExplained(std.testing.allocator, std.testing.io, .{
        .mounts = &.{.{ .kind = .url, .src = "tcp://127.0.0.1:1", .fd_write = fdserver.std_out, .dst = "/n/x" }},
        .stdio = .{ .out = &fd_sink.writer, .err = &fd_sink.writer },
    }, &why));
    try std.testing.expectEqualStrings("fd_write: only an .fd mount takes it", why);
}

test "a 9P2000.L server works through an .fd mount [fd-mounts]" {
    try posixOnly();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const s = try DotlServer.init(std.testing.allocator);
    defer s.deinit();
    _ = try s.add("hello", .file, "hi in 9P2000.L\n");
    var f: FdServer(DotlServer) = undefined;
    try f.start(s, false);
    const got = runFd(arena.allocator(), &.{f.mount("/")}, &.{}, @embedFile("fdmount_cat"), &.{ "cat", "/hello" });
    try f.stop();
    const r = try got orelse return error.SkipZigTest;
    errdefer std.debug.print("err: {s}\n", .{r.err});
    try std.testing.expectEqualStrings("exited ", r.status);
    try std.testing.expectEqualStrings("hi in 9P2000.L\n", r.out);
}

test "an .fd mount on Windows serves 9P over two anonymous pipes [fd-mounts]" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    try expectPipePair();
}

test "an .fd mount on Windows refuses a SOCKET [fd-mounts]" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const sock = try fdserver.winSocket();
    defer fdserver.winCloseSocket(sock);
    var why: []const u8 = "";
    try std.testing.expectError(error.PolicyConflict, h9.Machine.initExplained(std.testing.allocator, std.testing.io, .{
        .mounts = &.{.{ .kind = .fd, .fd = sock, .dst = "/n/x" }},
        .stdio = .{ .out = &fd_sink.writer, .err = &fd_sink.writer },
    }, &why));
    try std.testing.expectEqualStrings("an .fd mount on Windows takes pipe handles, not a socket", why);
}

test "--print writes an .fd mount as a comment, and the rest replays [fd-mounts]" {
    try posixOnly();
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sv = try fdserver.socketPair();
    defer fdserver.closeFd(sv[0]);
    defer fdserver.closeFd(sv[1]);
    const base = [_]h9.Machine.Mount{.{ .kind = .tmp, .dst = "/" }};
    const with_fd = base ++ [_]h9.Machine.Mount{.{ .kind = .fd, .fd = sv[0], .dst = "/n/ui" }};
    var plan_m = try h9.Machine.init(a, std.testing.io, fdOptions(.hcpu, &with_fd, &.{}));
    var pw: std.Io.Writer.Allocating = .init(a);
    try plan_m.plan.print(&pw.writer);
    plan_m.deinit();
    const p = pw.written();
    errdefer std.debug.print("plan:\n{s}\n", .{p});
    try std.testing.expect(std.mem.indexOf(u8, p, "  # mount: an embedder's connection on /n/ui\n") != null);
    // The namespace section replays, comment and all (a line newns didn't
    // know would fail the run), in a machine without the descriptor; the
    // fixture writes to the /tmp it binds.
    const start = (std.mem.indexOf(u8, p, "namespace:\n") orelse return error.NoNamespace) + "namespace:\n".len;
    const end = std.mem.indexOfPos(u8, p, start, "\naccess:") orelse std.mem.indexOfPos(u8, p, start, "\ncaveats:") orelse p.len - 1;
    const ns = p[start .. end + 1];
    try std.testing.expect(std.mem.indexOf(u8, ns, "/n/ui") != null);
    const r = try runFd(a, &base, &.{ns}, @embedFile("fdmount_create"), &.{ "create", "/tmp/f" }) orelse return error.SkipZigTest;
    errdefer std.debug.print("err: {s}\n", .{r.err});
    try std.testing.expectEqualStrings("exited ", r.status);
}

test "Machine.init from a plan equals Machine.init from Options [plan-format]" {
    // design/plan-format.md: Options.toPlan's text, given as `plan`, is
    // the same machine. The compiled plans print the same, and a program
    // runs the same in both.
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "out");
    try tmp.dir.createDirPath(io, "data/secret");
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    var kb: [std.fs.max_path_bytes + 1]u8 = undefined;
    const dir = try a.dupe(u8, kernPath(&kb, buf[0..try tmp.dir.realPath(io, &buf)]));
    const out = try std.fmt.allocPrint(a, "{s}/out", .{dir});
    const data = try std.fmt.allocPrint(a, "{s}/data", .{dir});
    const secret = try std.fmt.allocPrint(a, "{s}/data/secret", .{dir});
    const bytes = try image(gpa, .amd64, &hello.amd64_text);
    defer gpa.free(bytes);
    const Case = struct {
        mounts: []const h9.Machine.Mount = &.{},
        policy: h9.Policy = .{},
        env: []const h9.EnvVar = &.{},
        cwd: ?[]const u8 = null,
    };
    const cases = [_]Case{
        .{},
        .{ .mounts = &.{ .{ .kind = .tmp, .dst = "/" }, .{ .kind = .dir, .src = dir, .dst = "/n/d", .access = .ro } }, .cwd = dir },
        .{ .policy = .{ .write = .scope, .writable = &.{out}, .readable = &.{data}, .read_deny = &.{secret} }, .cwd = dir },
        .{ .policy = .{ .net = .enable, .net_allow = &.{"tcp!*.example.com!443"}, .memory = 256 << 20, .pids = 32, .timeout_ns = 90 * std.time.ns_per_s } },
        .{ .policy = .{ .net = .disable, .write = .none }, .env = &.{.{ .name = "A", .value = "two words" }} },
    };
    var ran = false;
    for ([_]engine.Choice{ .hcpu, .sud, .kvm, .hvf, .whp }) |kind| for (cases) |c| {
        var got: [2]struct { plan: []const u8, out: []const u8 } = undefined;
        var text: []const u8 = "";
        for (&got, 0..) |*g, i| {
            var o: std.Io.Writer.Allocating = .init(a);
            var e: std.Io.Writer.Allocating = .init(a);
            const opts: h9.Machine.Options = .{
                .engine = kind,
                .arch = .amd64,
                .mounts = c.mounts,
                .policy = c.policy,
                .env = c.env,
                .cwd = c.cwd,
                .stdio = .{ .out = &o.writer, .err = &e.writer },
            };
            if (i == 0) text = try opts.toPlan(a);
            var why: []const u8 = "";
            var m = h9.Machine.initExplained(gpa, io, if (i == 0) opts else .{ .plan = text, .stdio = opts.stdio }, &why) catch |err| switch (err) {
                error.HypervisorUnavailable, error.EngineNotBuilt, error.WrongArch => break,
                else => {
                    std.debug.print("{s}\n{s}\n", .{ text, why });
                    return err;
                },
            };
            defer m.deinit();
            var pw: std.Io.Writer.Allocating = .init(a);
            try m.plan.print(&pw.writer);
            _ = try m.run(.{ .bytes = bytes }, &.{"hello"});
            g.* = .{ .plan = pw.written(), .out = o.written() };
        } else {
            errdefer std.debug.print("engine {t}, plan:\n{s}\n", .{ kind, text });
            try std.testing.expectEqualStrings(got[0].plan, got[1].plan);
            try std.testing.expectEqualStrings(got[0].out, got[1].out);
            try std.testing.expectEqualStrings(hello.msg, got[1].out);
            ran = true;
        }
    };
    if (!ran) return error.SkipZigTest;
}
