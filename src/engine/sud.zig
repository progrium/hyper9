//! Native engine (Linux x86_64 and arm64): guest code runs on the host
//! CPU in a stub process, with no hypervisor and no emulator, for guests
//! of the host's own architecture. See design/epoch-0/native-backend.md.
//! On x86_64 a guest syscall traps through Syscall User Dispatch, with
//! seccomp behind it; on arm64, which has no Syscall User Dispatch, through
//! the stub's seccomp filter alone (sud_stub.zig).
//!
//! Guest memory is one shared memory file (memfd), mapped once in h9 and
//! handed out in pages by gphys.Ram, so `translate` and `copy` read guest
//! memory in place, as on the hypervisor engines. Each address space is
//! a stub process (sud_stub.zig) started from an embedded image on its
//! first run, which maps ranges of that file at the guest's addresses.
//! Map and unmap requests queue on the address space and the stub
//! carries them out before it next runs guest code.
//!
//! A vCPU is a view of a thread in its address space's stub: `run` takes
//! a stub thread (the one it ran on last, if it's free, so FP state
//! beyond what `Extra` carries, AVX's upper halves, stays with it), writes
//! the registers to that thread's control page, lets it return into guest
//! code, and waits for the next exit (a syscall, a CPU exception or a
//! kick), which the stub's signal handler reports there. A Linux
//! program's threads are vCPUs in one space, so they run in parallel on
//! the stub's threads. The stub's control thread starts the others and
//! carries out the queued requests for `shootdown`.
//!
//! Kicks send the stub thread SIGURG; it reports it as `interrupted` only
//! while `Ctl.kick` is set, so a signal that arrives after the run it was
//! meant for has ended just resumes the guest.
//!
//! A stub can die from outside h9 (the OOM killer, a `kill -9`). The
//! engine's watcher thread polls a pidfd for each one, so a death is
//! noticed at once, not only by a vCPU waiting on the stub: it marks the
//! stub lost, wakes those waits, and tells the space's `LostHook`, which
//! kills its processes, those blocked in system calls too.

const std = @import("std");
const linux = std.os.linux;
const engine = @import("../engine.zig");
const gphys = @import("gphys.zig");
const amd64 = @import("../arch/amd64.zig");
const arm64 = @import("../arch/arm64.zig");
const abi = @import("sud_abi.zig");
const builtin = @import("builtin");

const is_arm = builtin.cpu.arch == .aarch64;
/// The guests this engine runs: the host's own architecture.
const guest_arch: engine.Arch = if (is_arm) .arm64 else .amd64;
const Ureg = if (is_arm) arm64.Ureg else amd64.Ureg;
const Extra = if (is_arm) engine.Arm64Extra else engine.X86Extra;

const stub_image = @embedFile("sud_stub");

/// pc/io.h VectorSYSCALL, which 9front puts in Ureg.type for syscalls.
const vector_syscall = 64;
const vector_bp = 3;
const vector_pf = 14;

const SIGURG = 23;
const SIGBUS = 7;
const SIGSEGV = 11;

/// Rounds h9 spins at most waiting for an exit before sleeping on the
/// futex. A guest syscall's round trip is a few microseconds when neither
/// side sleeps, and tens when a sleeping CPU has to be woken (see the
/// proposal's spike results). Spinning is also subject to `abi.Sched`.
const spin_rounds = 4000;

/// The spin budget every stub shares with h9 (`abi.Sched`): one page,
/// made on the first engine and kept for the life of h9.
var sched_lock: std.atomic.Mutex = .unlocked;
var sched_fd: i32 = -1;
var sched: ?*abi.Sched = null;

fn schedInit() engine.Error!void {
    while (!sched_lock.tryLock()) std.atomic.spinLoopHint();
    defer sched_lock.unlock();
    if (sched != null) return;
    const rc = linux.memfd_create("h9-sched", linux.MFD.CLOEXEC);
    if (failed(rc)) return error.HypervisorFailed;
    const fd: i32 = @intCast(rc);
    if (failed(linux.ftruncate(fd, abi.sched_size))) {
        closeFd(fd);
        return error.HypervisorFailed;
    }
    const map = std.posix.mmap(null, abi.sched_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0) catch {
        closeFd(fd);
        return error.HypervisorFailed;
    };
    const sh: *abi.Sched = @ptrCast(@alignCast(map.ptr));
    sh.* = .{ .ncpus = @intCast(hostCpus()) };
    sched_fd = fd;
    sched = sh;
}

/// The CPUs h9 may run on: its affinity, capped by a cgroup v2 CPU quota
/// (a container's --cpus), which affinity doesn't show.
fn hostCpus() u32 {
    var n: u32 = @intCast(@min(std.Thread.getCpuCount() catch 1, 1 << 16));
    var buf: [64]u8 = undefined;
    const fd_rc = linux.open("/sys/fs/cgroup/cpu.max", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (!failed(fd_rc)) {
        const fd: i32 = @intCast(fd_rc);
        defer closeFd(fd);
        const len = linux.read(fd, &buf, buf.len);
        if (!failed(len)) {
            // "max 100000", or "QUOTA PERIOD" in microseconds.
            var it = std.mem.tokenizeAny(u8, buf[0..len], " \n");
            const quota = std.fmt.parseInt(u64, it.next() orelse "", 10) catch 0;
            const period = std.fmt.parseInt(u64, it.next() orelse "", 10) catch 0;
            if (quota > 0 and period > 0) n = @min(n, @as(u32, @intCast(@max(1, @min((quota + period - 1) / period, 1 << 16)))));
        }
    }
    return @max(n, 1);
}

/// Counts an h9 thread about to spin for a stub in `busy`, if that still
/// leaves a CPU free for the h9 threads serving syscalls, which `busy`
/// doesn't count (measured: keeping one free is about 10% faster with
/// four guest threads on four CPUs, and the same with one). The caller
/// calls `unspin` after.
fn trySpin(sh: *abi.Sched) bool {
    const was = @atomicRmw(i32, &sh.busy, .Add, 1, .seq_cst);
    if (was + 1 < @atomicLoad(i32, &sh.ncpus, .monotonic)) return true;
    _ = @atomicRmw(i32, &sh.busy, .Sub, 1, .seq_cst);
    return false;
}

fn unspin(sh: *abi.Sched) void {
    _ = @atomicRmw(i32, &sh.busy, .Sub, 1, .seq_cst);
}

/// Takes one out of `busy` unless it's zero already.
fn unspinClamped(sh: *abi.Sched) void {
    var cur = @atomicLoad(i32, &sh.busy, .seq_cst);
    while (cur > 0) cur = @cmpxchgWeak(i32, &sh.busy, cur, cur - 1, .seq_cst, .seq_cst) orelse return;
}

/// Whether a spinning h9 thread, counted in `busy`, may go on: as
/// `trySpin`.
fn maySpin(sh: *abi.Sched) bool {
    return @atomicLoad(i32, &sh.busy, .monotonic) < @atomicLoad(i32, &sh.ncpus, .monotonic);
}

/// `abi.Sched.busy`, once an engine has made the page.
pub fn spinBusy() ?i32 {
    const sh = sched orelse return null;
    return @atomicLoad(i32, &sh.busy, .seq_cst);
}

fn failed(rc: usize) bool {
    return linux.errno(rc) != .SUCCESS;
}

fn closeFd(fd: i32) void {
    _ = linux.close(fd);
}

const PR_GET_SECCOMP = 21;
const PR_SET_SYSCALL_USER_DISPATCH = 59;
const PR_SYS_DISPATCH_OFF = 0;

/// Whether the stub runs and traps here: checked once per h9, by `probe`.
var probe_state: std.atomic.Value(u8) = .init(0); // 0 unknown, 1 ok, 2 not
var probe_reason: []const u8 = "";

/// Why the sud engine can't be used here, or null if it can (as far
/// as is known before `probe` has run).
pub fn whyUnavailable() ?[]const u8 {
    if (!is_arm and failed(linux.prctl(PR_SET_SYSCALL_USER_DISPATCH, PR_SYS_DISPATCH_OFF, 0, 0, 0)))
        return "the kernel has no Syscall User Dispatch (Linux 5.11 or later)";
    if (failed(linux.prctl(PR_GET_SECCOMP, 0, 0, 0, 0)))
        return "the kernel has no seccomp";
    if (is_arm) if (armHostReason()) |why| return why;
    if (probe_state.load(.acquire) == 2) return probe_reason;
    return null;
}

/// Values the probe puts in AX at a guest syscall. 9front ignores AX
/// there, so a guest can leave anything in it, and the host kernel
/// mustn't act on any of them: the spike found a kernel that runs 335
/// and 336 before seccomp sees them. Ordinary numbers too, and ones past
/// the table, for the x32 ABI, and with high bits set. None does harm if
/// it isn't trapped, with no file descriptors open but the stub's own.
const probe_ax = [_]u64{ 0, 39, 335, 336, 0x4000_0027, 0x7fff_ffff, 0x1_0000_0027, std.math.maxInt(u64), 60 };
/// The probe's syscall number (in BP), which no 9front call uses.
const probe_bp = 0x7f7f;
/// The probe: AX from the table, BP the marker, SYSCALL, next.
///   leaq table(%rip), %rsi; 1: movq (%rsi), %rax; movl $0x7f7f, %ebp;
///   syscall; addq $8, %rsi; jmp 1b; nop; table:
const probe_code = [_]u8{
    0x48, 0x8d, 0x35, 0x11, 0x00, 0x00, 0x00,
    0x48, 0x8b, 0x06,
    0xbd, 0x7f, 0x7f, 0x00, 0x00,
    0x0f, 0x05,
    0x48, 0x83, 0xc6, 0x08,
    0xeb, 0xf0,
    0x90,
};

/// arm64's probe: the host's syscall number goes in X8, which 9front
/// leaves as it was, so the probe puts each of `probe_x8` there, and a
/// marker in X9. None may reach the host kernel: the numbers of getpid,
/// exit and exit_group, -1 (which Linux treats specially), and numbers
/// past the table.
const probe_x8 = [_]u64{ 0, 172, 0x7fff_ffff, 0x1_0000_00ac, std.math.maxInt(u64), 93, 94 };
///   adr x1, table; 1: ldr x8, [x1], #8; mov x9, #0x7f7f; svc #0; b 1b; table:
const probe_code_a64 = [_]u32{ 0x100000a1, 0xf8408428, 0xd28fefe9, 0xd4000001, 0x17fffffd };
/// Where the SVC's return goes, from the probe's start.
const probe_ret_a64 = 16;

/// Why an arm64 host can't run the stub, or null: its pages must be 4
/// KiB, as the guest's mappings are, and its user address space must
/// reach the Linux layer's 48-bit top, where the guest's stack goes.
fn armHostReason() ?[]const u8 {
    if (std.heap.pageSize() != engine.page_size) return "the host's pages aren't 4 KiB";
    // A hint at the top page: the kernel takes it only if it's below its
    // TASK_SIZE.
    const va = abi.user_top - engine.page_size;
    const rc = linux.mmap(@ptrFromInt(va), engine.page_size, .{}, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (failed(rc)) return "the host's user address space is smaller than 48 bits";
    _ = linux.munmap(@ptrFromInt(rc), engine.page_size);
    if (rc != va) return "the host's user address space is smaller than 48 bits";
    return null;
}

pub const Engine = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    ram: gphys.Ram,
    ram_fd: i32,
    stub_fd: i32,
    watch: Watch = .{},
    /// Guards which stub thread each vCPU owns, across spaces and vCPUs
    /// that come and go: `State.owned_in`, and `AddressSpace.Thread.owner`
    /// as it's set or cleared. Taken before a space's `lock`.
    own_lock: std.atomic.Mutex = .unlocked,

    pub fn create(gpa: std.mem.Allocator, io: std.Io, opts: engine.Options) engine.CreateError!*Engine {
        if (opts.arch != guest_arch) return error.WrongArch;
        if (whyUnavailable() != null) return error.HypervisorUnavailable;

        const size = opts.memory orelse engine.default_memory;
        if (size > engine.max_memory) return error.OutOfGuestMemory;
        const len = std.mem.alignForward(usize, @intCast(size), engine.page_size);
        if (len < 16 * engine.page_size) return error.OutOfGuestMemory;

        const ram_rc = linux.memfd_create("h9-ram", linux.MFD.CLOEXEC);
        if (failed(ram_rc)) return error.HypervisorFailed;
        const ram_fd: i32 = @intCast(ram_rc);
        errdefer closeFd(ram_fd);
        if (failed(linux.ftruncate(ram_fd, @intCast(len)))) return error.OutOfGuestMemory;
        const mem = std.posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ram_fd, 0) catch
            return error.OutOfGuestMemory;
        errdefer std.posix.munmap(mem);

        try schedInit();
        const stub_fd = try stubFile();
        errdefer closeFd(stub_fd);

        const b = try gpa.create(Engine);
        b.* = .{
            .gpa = gpa,
            .io = io,
            .ram = .{ .gpa = gpa, .io = io, .base = 0, .mem = mem, .release = .{ .memfd = ram_fd } },
            .ram_fd = ram_fd,
            .stub_fd = stub_fd,
        };
        errdefer gpa.destroy(b);
        try b.probe();
        return b;
    }

    /// Runs a probe in a stub, once per h9, so a host where the stub
    /// can't start (a container whose seccomp profile refuses its filter,
    /// say) or where a guest syscall reaches the host kernel is found
    /// here, and auto moves on.
    fn probe(b: *Engine) engine.CreateError!void {
        switch (probe_state.load(.acquire)) {
            1 => return,
            2 => return error.HypervisorUnavailable,
            else => {},
        }
        if (b.runProbe()) |why| {
            probe_reason = why;
            probe_state.store(2, .release);
            return error.HypervisorUnavailable;
        }
        probe_state.store(1, .release);
    }

    /// Runs `probe_code` (`probe_code_a64` on arm64); returns what went
    /// wrong, or null.
    fn runProbe(b: *Engine) ?[]const u8 {
        const as = b.newAddressSpace() catch return "out of memory";
        defer as.destroy();
        const page = b.allocPages(1) catch return "out of memory";
        defer b.freePages(page);
        const text = 0x200000;
        if (is_arm) {
            const code = std.mem.sliceAsBytes(&probe_code_a64);
            @memcpy(page[0..code.len], code);
            for (probe_x8, 0..) |x, i| std.mem.writeInt(u64, page[code.len + 8 * i ..][0..8], x, .little);
        } else {
            @memcpy(page[0..probe_code.len], &probe_code);
            for (probe_ax, 0..) |ax, i| std.mem.writeInt(u64, page[probe_code.len + 8 * i ..][0..8], ax, .little);
        }
        as.map(text, page, .{ .read = true, .exec = true }) catch return "out of memory";
        var v = b.createVcpu() catch return "out of memory";
        defer v.destroy();
        v.setAddressSpace(as) catch unreachable;
        if (is_arm) {
            v.s.ureg = .{ .pc = text };
            for (probe_x8) |x| {
                const exit = v.run() catch |e| return switch (e) {
                    error.HypervisorUnavailable => "the stub can't start (is seccomp or prctl refused here?)",
                    else => "a guest syscall killed the stub instead of trapping",
                };
                const u = &v.s.ureg;
                if (exit != .syscall or u.r[9] != probe_bp or u.r[8] != x or u.pc != text + probe_ret_a64)
                    return "a guest syscall didn't trap to h9";
            }
            return null;
        }
        v.s.ureg = .{ .pc = text, .flags = 0x202 };
        for (probe_ax) |ax| {
            const exit = v.run() catch |e| return switch (e) {
                error.HypervisorUnavailable => "the stub can't start (is seccomp or prctl refused here?)",
                else => "a guest syscall killed the stub instead of trapping",
            };
            if (exit != .syscall or v.s.ureg.bp != probe_bp or v.s.ureg.ax != ax)
                return "a guest syscall didn't trap to h9";
        }
        return null;
    }

    pub fn destroy(b: *Engine) void {
        b.watch.stop(b.gpa);
        closeFd(b.stub_fd);
        b.ram.deinit();
        closeFd(b.ram_fd);
        b.gpa.destroy(b);
    }

    /// No hardware limit: every process gets its own stub, as each gets
    /// its own engine on the emulator.
    pub fn maxVcpus(_: *Engine) engine.Error!u32 {
        return 1 << 16;
    }

    pub fn allocPages(b: *Engine, n: usize) engine.Error![]align(engine.page_size) u8 {
        return b.ram.allocPages(n);
    }

    pub fn freePages(b: *Engine, mem: []align(engine.page_size) u8) void {
        b.ram.freePages(mem);
    }

    pub fn newAddressSpace(b: *Engine) engine.CreateError!*AddressSpace {
        const as = try b.gpa.create(AddressSpace);
        as.* = .{ .engine = b };
        return as;
    }

    pub fn createVcpu(b: *Engine) engine.CreateError!Vcpu {
        const s = try b.gpa.create(State);
        s.* = .{ .engine = b };
        return .{ .s = s };
    }
};

/// The stub's image, in a memory file it's executed from.
fn stubFile() engine.Error!i32 {
    const MFD_EXEC = 0x0010;
    var rc = linux.memfd_create("h9-stub", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING | MFD_EXEC);
    // Kernels before 6.3 don't know MFD_EXEC.
    if (linux.errno(rc) == .INVAL) rc = linux.memfd_create("h9-stub", linux.MFD.CLOEXEC | linux.MFD.ALLOW_SEALING);
    if (failed(rc)) return error.HypervisorFailed;
    const fd: i32 = @intCast(rc);
    errdefer closeFd(fd);
    var off: usize = 0;
    while (off < stub_image.len) {
        const n = linux.write(fd, stub_image[off..].ptr, stub_image.len - off);
        if (failed(n) or n == 0) return error.HypervisorFailed;
        off += n;
    }
    // F_ADD_SEALS: SEAL_SEAL | SEAL_SHRINK | SEAL_GROW | SEAL_WRITE.
    _ = linux.fcntl(fd, 1033, 0x1 | 0x2 | 0x4 | 0x8);
    return fd;
}

const SpawnArgs = struct {
    stub: i32,
    ram: i32,
    ctl: i32,
    sched: i32,
};

/// The child half of starting a stub, on a borrowed stack in h9's memory
/// (CLONE_VM | CLONE_VFORK): sets up file descriptors 3, 4, and 5 and execs
/// the stub. Only raw syscalls here.
fn spawnChild(arg: usize) callconv(.c) u8 {
    const a: *const SpawnArgs = @ptrFromInt(arg);
    // Its own session, away from h9's terminal, so the terminal's signals
    // (Ctrl-C's SIGINT, SIGTSTP, SIGHUP) go to h9 and not to the stubs.
    _ = linux.syscall0(.setsid);
    const F_DUPFD = 0;
    const F_SETFD = 2;
    // Above every fd involved first, so the dup2s below can't clobber one.
    const r: i32 = @intCast(@as(isize, @bitCast(linux.fcntl(a.ram, F_DUPFD, 16))));
    const c: i32 = @intCast(@as(isize, @bitCast(linux.fcntl(a.ctl, F_DUPFD, 16))));
    const d: i32 = @intCast(@as(isize, @bitCast(linux.fcntl(a.sched, F_DUPFD, 16))));
    const s: i32 = @intCast(@as(isize, @bitCast(linux.fcntl(a.stub, F_DUPFD, 16))));
    _ = linux.dup2(r, abi.ram_fd);
    _ = linux.dup2(c, abi.ctl_fd);
    _ = linux.dup2(d, abi.sched_fd);
    const exe = abi.sched_fd + 1;
    _ = linux.dup2(s, exe);
    _ = linux.fcntl(exe, F_SETFD, 1); // FD_CLOEXEC: gone once the stub runs
    // Nothing else, not even h9's standard input and output.
    _ = linux.close_range(0, 2, .{ .UNSHARE = false, .CLOEXEC = false });
    _ = linux.close_range(exe + 1, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false });
    const argv = [_:null]?[*:0]const u8{"h9-stub"};
    const envp = [_:null]?[*:0]const u8{};
    _ = linux.execveat(exe, "", &argv, &envp, .{ .SYMLINK_NOFOLLOW = false, .EMPTY_PATH = true });
    _ = linux.syscall1(.exit_group, 127);
    return 127;
}

/// The engine's watch on its stubs: a pidfd for each in an epoll set,
/// which a thread of its own waits on, started with the first stub.
/// Without it (a kernel with no pidfd_open, say), a death is still found
/// by `Stub.wait`, but only while a vCPU runs on the stub.
const Watch = struct {
    /// Guards `spaces` and the hooks it calls, so a space isn't freed
    /// while its death is handled.
    lock: std.atomic.Mutex = .unlocked,
    epfd: i32 = -1,
    /// Written to stop the thread; in the set with data 0.
    wake: i32 = -1,
    thread: ?std.Thread = null,
    /// The spaces whose stubs are watched.
    spaces: std.ArrayList(*AddressSpace) = .empty,

    /// Starts the thread, if it isn't running. Called with `lock` held.
    fn begin(w: *Watch) bool {
        if (w.thread != null) return true;
        if (w.epfd < 0) {
            const rc = linux.epoll_create1(linux.EPOLL.CLOEXEC);
            if (failed(rc)) return false;
            w.epfd = @intCast(rc);
        }
        if (w.wake < 0) {
            const rc = linux.eventfd(0, linux.EFD.CLOEXEC);
            if (failed(rc)) return false;
            w.wake = @intCast(rc);
            var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN, .data = .{ .ptr = 0 } };
            if (failed(linux.epoll_ctl(w.epfd, linux.EPOLL.CTL_ADD, w.wake, &ev))) {
                closeFd(w.wake);
                w.wake = -1;
                return false;
            }
        }
        w.thread = std.Thread.spawn(.{}, watchMain, .{w}) catch return false;
        return true;
    }

    /// Watches the stub of `as`, which has just started.
    fn add(w: *Watch, gpa: std.mem.Allocator, as: *AddressSpace) void {
        const s = &as.stub.?;
        lockSlow(&w.lock);
        defer w.lock.unlock();
        if (!w.begin()) return;
        w.spaces.ensureUnusedCapacity(gpa, 1) catch return;
        const rc = linux.pidfd_open(s.pid, 0);
        if (failed(rc)) return;
        const fd: i32 = @intCast(rc);
        // One shot: a death is handled once, and the fd stays readable.
        var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN | linux.EPOLL.ONESHOT, .data = .{ .ptr = @intFromPtr(as) } };
        if (failed(linux.epoll_ctl(w.epfd, linux.EPOLL.CTL_ADD, fd, &ev))) {
            closeFd(fd);
            return;
        }
        s.pidfd = fd;
        w.spaces.appendAssumeCapacity(as);
    }

    /// Stops watching `as`, before its stub is stopped; waits for a
    /// death being handled for it.
    fn remove(w: *Watch, as: *AddressSpace) void {
        const s = &(as.stub orelse return);
        if (s.pidfd < 0) return;
        lockSlow(&w.lock);
        defer w.lock.unlock();
        for (w.spaces.items, 0..) |x, i| if (x == as) {
            _ = w.spaces.swapRemove(i);
            break;
        };
        // Closing it takes it out of the epoll set.
        closeFd(s.pidfd);
        s.pidfd = -1;
    }

    fn stop(w: *Watch, gpa: std.mem.Allocator) void {
        if (w.thread) |t| {
            const one: u64 = 1;
            _ = linux.write(w.wake, std.mem.asBytes(&one), 8);
            t.join();
        }
        if (w.wake >= 0) closeFd(w.wake);
        if (w.epfd >= 0) closeFd(w.epfd);
        w.spaces.deinit(gpa);
        w.* = .{};
    }

    fn watchMain(w: *Watch) void {
        var evs: [16]linux.epoll_event = undefined;
        while (true) {
            const rc = linux.epoll_wait(w.epfd, &evs, evs.len, -1);
            if (linux.errno(rc) == .INTR) continue;
            if (failed(rc)) return;
            for (evs[0..rc]) |ev| {
                if (ev.data.ptr == 0) return;
                w.died(@ptrFromInt(ev.data.ptr));
            }
        }
    }

    /// A watched stub's pidfd is readable: its process has ended.
    fn died(w: *Watch, as: *AddressSpace) void {
        lockSlow(&w.lock);
        defer w.lock.unlock();
        // Its space was destroyed after the event came, and maybe another
        // made at the same address since, with a stub of its own.
        const known = for (w.spaces.items) |x| {
            if (x == as) break true;
        } else false;
        if (!known) return;
        const s = &as.stub.?;
        if (!s.dead()) {
            var ev: linux.epoll_event = .{ .events = linux.EPOLL.IN | linux.EPOLL.ONESHOT, .data = .{ .ptr = @intFromPtr(as) } };
            _ = linux.epoll_ctl(w.epfd, linux.EPOLL.CTL_MOD, s.pidfd, &ev);
            return;
        }
        s.markLost();
        if (as.lost_hook) |h| h.call(h.ctx, .{ .sud = as });
    }
};

/// One running stub, as h9 sees it.
const Stub = struct {
    pid: i32,
    ctls: *[abi.max_threads]abi.Ctl,
    /// Its pidfd, while the engine's `Watch` has it.
    pidfd: i32 = -1,
    /// Set once the stub has died from outside h9 (`Watch.died`, or a
    /// wait that found it dead): runs on it fail from then on.
    gone: std.atomic.Value(bool) = .init(false),

    /// Starts a stub and waits until its control thread is ready.
    fn start(b: *Engine) engine.Error!Stub {
        const ctl_rc = linux.memfd_create("h9-ctl", linux.MFD.CLOEXEC);
        if (failed(ctl_rc)) return error.HypervisorFailed;
        const ctl_fd: i32 = @intCast(ctl_rc);
        defer closeFd(ctl_fd);
        if (failed(linux.ftruncate(ctl_fd, abi.ctls_size))) return error.HypervisorFailed;
        const map = std.posix.mmap(null, abi.ctls_size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, ctl_fd, 0) catch
            return error.HypervisorFailed;
        const ctls: *[abi.max_threads]abi.Ctl = @ptrCast(map.ptr);
        @atomicStore(u32, &ctls[0].state, @intFromEnum(abi.State.guest), .release);

        var args: SpawnArgs = .{ .stub = b.stub_fd, .ram = b.ram_fd, .ctl = ctl_fd, .sched = sched_fd };
        var stack: [16 * 1024]u8 align(16) = undefined;
        const SIGCHLD = 17;
        // Every signal blocked until the exec, which resets the handlers:
        // the child shares h9's memory, so one of h9's handlers running
        // there (Ctrl-C's, before setsid takes it out of the terminal's
        // process group) would count the signal twice. The stub sets its
        // own mask.
        const all: linux.sigset_t = linux.sigfillset();
        var old: linux.sigset_t = undefined;
        _ = linux.sigprocmask(linux.SIG.SETMASK, &all, &old);
        const rc = linux.clone(spawnChild, @intFromPtr(&stack) + stack.len, linux.CLONE.VM | linux.CLONE.VFORK | SIGCHLD, @intFromPtr(&args), null, 0, null);
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old, null);
        if (failed(rc)) {
            std.posix.munmap(map);
            return error.HypervisorFailed;
        }
        // From here `stop` frees the control pages.
        var s: Stub = .{ .pid = @intCast(rc), .ctls = ctls };
        s.wait(0) catch {
            s.stop(1);
            // It never got as far as its control loop: the kernel refused
            // it something (dispatch, the filter, the exec).
            return error.HypervisorUnavailable;
        };
        if (ctls[0].why != .ready) {
            s.stop(1);
            return error.HypervisorFailed;
        }
        return s;
    }

    /// Kills the stub and frees its control pages. `nthreads` is how many
    /// of them its threads have used (`AddressSpace.nthreads`).
    fn stop(s: *Stub, nthreads: u32) void {
        _ = linux.kill(s.pid, .KILL);
        var info: [128]u8 = undefined;
        const __WALL = 0x4000_0000;
        while (true) {
            const rc = linux.syscall5(.waitid, @intFromEnum(linux.P.PID), @intCast(s.pid), @intFromPtr(&info), linux.W.EXITED | __WALL, 0);
            if (linux.errno(rc) != .INTR) break;
        }
        // Its threads that were awake count in `busy` no longer. A thread
        // killed between its flag and the count (setAwake in
        // sud_stub.zig) is taken out though the count never had it, so
        // `busy` would drop one below the truth for good. It can't go
        // below zero, so that much of the error is clamped away: with no
        // other thread spinning, as when the last stub stops, the count
        // comes out exact.
        //
        // Only the pages of threads that were started: the control file
        // is shmem, and a read of a page never touched allocates and
        // zeroes it, so a look at all 256 would cost hundreds of
        // microseconds on every stub, more than starting one does.
        if (sched) |sh| for (s.ctls[0..nthreads]) |*c| {
            if (@atomicLoad(u32, &c.awake, .seq_cst) != 0) unspinClamped(sh);
        };
        std.posix.munmap(@as([*]align(std.heap.page_size_min) u8, @ptrCast(@alignCast(s.ctls)))[0..abi.ctls_size]);
    }

    /// Whether the stub process has ended (killed by its filter, say).
    fn dead(s: *Stub) bool {
        var info: [128]u8 = @splat(0);
        const __WALL = 0x4000_0000;
        const rc = linux.syscall5(.waitid, @intFromEnum(linux.P.PID), @intCast(s.pid), @intFromPtr(&info), linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT | __WALL, 0);
        if (failed(rc)) return true;
        // si_pid, set only when the child has exited.
        return std.mem.readInt(i32, info[16..20], .little) != 0;
    }

    /// Marks the stub dead, and wakes every h9 thread waiting on one of its
    /// threads, which then fails.
    fn markLost(s: *Stub) void {
        s.gone.store(true, .release);
        for (s.ctls) |*c| _ = linux.futex_3arg(&c.state, .{ .cmd = .WAKE, .private = false }, std.math.maxInt(i32));
    }

    /// Hands thread `k` `state` (run or ops).
    fn go(s: *Stub, k: usize, state: abi.State) void {
        const ctl = &s.ctls[k];
        @atomicStore(u32, &ctl.state, @intFromEnum(state), .seq_cst);
        if (@atomicLoad(u32, &ctl.stub_waiting, .seq_cst) != 0)
            _ = linux.futex_3arg(&ctl.state, .{ .cmd = .WAKE, .private = false }, 1);
    }

    /// Waits for thread `k` to stop and report. Fails if the stub died.
    fn wait(s: *Stub, k: usize) engine.Error!void {
        const ctl = &s.ctls[k];
        const exited = @intFromEnum(abi.State.exited);
        if (s.gone.load(.acquire)) return error.HypervisorFailed;
        if (@atomicLoad(u32, &ctl.state, .seq_cst) == exited) return;
        // Spin only while the stub's thread, this one, and the others
        // awake for guests leave a CPU free (`abi.Sched`).
        if (sched) |sh| if (trySpin(sh)) {
            defer unspin(sh);
            var i: usize = 0;
            while (i < spin_rounds and maySpin(sh)) : (i += 1) {
                if (@atomicLoad(u32, &ctl.state, .seq_cst) == exited) return;
                std.atomic.spinLoopHint();
            }
        };
        const ts: linux.timespec = .{ .sec = 0, .nsec = 100 * std.time.ns_per_ms };
        while (true) {
            @atomicStore(u32, &ctl.host_waiting, 1, .seq_cst);
            const cur = @atomicLoad(u32, &ctl.state, .seq_cst);
            if (cur == exited) break;
            const rc = linux.futex_4arg(&ctl.state, .{ .cmd = .WAIT, .private = false }, cur, &ts);
            if (s.gone.load(.acquire) or (linux.errno(rc) == .TIMEDOUT and s.dead())) {
                s.gone.store(true, .release);
                @atomicStore(u32, &ctl.host_waiting, 0, .seq_cst);
                return error.HypervisorFailed;
            }
        }
        @atomicStore(u32, &ctl.host_waiting, 0, .seq_cst);
    }
};

/// A lock held across round trips to the stub (microseconds) or its
/// start (an exec): spins briefly, then yields.
fn lockSlow(l: *std.atomic.Mutex) void {
    var i: usize = 0;
    while (!l.tryLock()) : (i += 1) {
        if (i < 1000) std.atomic.spinLoopHint() else _ = linux.sched_yield();
    }
}

pub const AddressSpace = struct {
    engine: *Engine,
    /// Guards `regions`, `ops` and `threads` against other threads.
    lock: std.atomic.Mutex = .unlocked,
    regions: std.ArrayList(Region) = .empty,
    /// Requests the stub hasn't carried out yet.
    ops: std.ArrayList(abi.Op) = .empty,
    /// Counts the requests ever queued, so `run` can tell whether the
    /// mappings changed while the guest ran.
    gen: u64 = 0,
    /// Requests taken off `ops` that a stub thread is carrying out now.
    /// They aren't in `ops`, but aren't done either.
    inflight: usize = 0,
    /// The thread carrying out requests handed to it with a run
    /// (`takeRide`), 0 for none, and how many: in `inflight` until its
    /// control page's `nops` is back to 0, which the stub sets once
    /// they're done and before guest code runs.
    ride_k: usize = 0,
    ride_n: usize = 0,
    /// Held while starting the stub, and while a stub thread carries out
    /// requests, so they're carried out in order.
    ctl_lock: std.atomic.Mutex = .unlocked,
    /// Started on the first run; set once, under `ctl_lock`.
    stub: ?Stub = null,
    /// The stub's threads, by control page: 0 is the control thread, and
    /// [1, nthreads) have been started.
    threads: [abi.max_threads]Thread = @splat(.{}),
    nthreads: u32 = 1,
    /// Told if the stub dies from outside h9; set once, under the
    /// engine's `Watch.lock`.
    lost_hook: ?engine.LostHook = null,
    hooked: std.atomic.Value(bool) = .init(false),

    const Region = struct { va: u64, mem: []align(engine.page_size) u8, perms: engine.Perms = .{} };

    /// A stub thread: who ran it last, so a vCPU goes back to the same
    /// one and keeps the FP state `Extra` doesn't carry (AVX's upper
    /// halves), and whether it's running now.
    const Thread = struct {
        owner: ?*State = null,
        busy: bool = false,
        /// Started and ready; false while starting, and for good if
        /// starting it failed.
        ready: bool = false,
    };

    fn lockSpin(as: *AddressSpace) void {
        while (!as.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn prot(p: engine.Perms) u32 {
        var r: u32 = 0;
        if (p.read) r |= 1;
        if (p.write) r |= 2;
        if (p.exec) r |= 4;
        return r;
    }

    pub fn map(as: *AddressSpace, va: u64, mem: []align(engine.page_size) u8, perms: engine.Perms) engine.CreateError!void {
        if (va % engine.page_size != 0 or mem.len % engine.page_size != 0 or mem.len == 0) return error.BadAddress;
        if (va == 0 or va >= abi.user_top or mem.len > abi.user_top - va) return error.BadAddress;
        // The stub's own range.
        if (va < abi.stub_end and abi.stub_base < va + mem.len) return error.BadAddress;
        const ram = &as.engine.ram;
        const off = @intFromPtr(mem.ptr) -% @intFromPtr(ram.mem.ptr);
        if (off >= ram.mem.len or mem.len > ram.mem.len - off) return error.BadAddress;
        as.lockSpin();
        defer as.lock.unlock();
        for (as.regions.items) |r| {
            if (va < r.va + r.mem.len and r.va < va + mem.len) return error.BadAddress;
        }
        const gpa = as.engine.gpa;
        try as.regions.ensureUnusedCapacity(gpa, 1);
        const op: abi.Op = .{ .va = va, .len = mem.len, .off = off, .prot = prot(perms), .kind = .map };
        if (as.queuedUnmap(va, mem.len)) |i| {
            as.ops.items[i] = op;
        } else try as.ops.append(gpa, op);
        as.regions.appendAssumeCapacity(.{ .va = va, .mem = mem, .perms = perms });
        as.gen +%= 1;
    }

    /// A queued unmap of exactly [va, va+len) that a map of the same
    /// range can take the place of, since the stub maps with MAP_FIXED,
    /// which replaces what was there: a remap (mm.zig's `remap`, after a
    /// copy-on-write fault or an mprotect) unmaps its runs and maps them
    /// again, and this halves the stub's system calls for it. Only if no
    /// request queued after it touches the range, so the order of what
    /// the stub does there stays the same. Called with `lock` held.
    fn queuedUnmap(as: *AddressSpace, va: u64, len: u64) ?usize {
        var i = as.ops.items.len;
        while (i > 0) {
            i -= 1;
            const o = as.ops.items[i];
            if (va >= o.va + o.len or o.va >= va + len) continue;
            return if (o.kind == .unmap and o.va == va and o.len == len) i else null;
        }
        return null;
    }

    pub fn unmap(as: *AddressSpace, va: u64) void {
        as.lockSpin();
        defer as.lock.unlock();
        for (as.regions.items, 0..) |r, i| if (r.va == va) {
            // On allocation failure the stub keeps the pages mapped until
            // it's gone, which only matters if they're reused; better
            // than leaving them reachable, so the region stays too.
            as.ops.append(as.engine.gpa, .{ .va = va, .len = r.mem.len, .off = 0, .prot = 0, .kind = .unmap }) catch return;
            _ = as.regions.swapRemove(i);
            as.gen +%= 1;
            return;
        };
    }

    pub fn translate(as: *AddressSpace, va: u64, len: u64) ?[]u8 {
        as.lockSpin();
        defer as.lock.unlock();
        return as.find(va, len);
    }

    fn find(as: *AddressSpace, va: u64, len: u64) ?[]u8 {
        for (as.regions.items) |r| {
            if (va >= r.va and va - r.va <= r.mem.len and len <= r.mem.len - (va - r.va)) {
                return r.mem[va - r.va ..][0..len];
            }
        }
        return null;
    }

    pub fn copy(as: *AddressSpace, va: u64, buf: []u8, write: bool) bool {
        as.lockSpin();
        defer as.lock.unlock();
        const mem = as.find(va, buf.len) orelse return false;
        if (write) @memcpy(mem, buf) else @memcpy(buf, mem);
        return true;
    }

    /// x86 keeps instruction fetches coherent with stores, and the stub
    /// maps the same pages h9 wrote, so there's nothing to drop. On arm64
    /// the host's caches are made coherent for what h9 wrote (`syncCode`).
    pub fn codeChanged(as: *AddressSpace, va: u64, len: u64) void {
        if (!is_arm) return;
        as.lockSpin();
        defer as.lock.unlock();
        if (as.find(va, len)) |mem| syncCode(mem);
    }

    /// h9 wrote guest memory that may be run as code (a file read into
    /// it, a page filled from the page cache): on arm64, made coherent
    /// for instruction fetches (`syncCode`).
    pub fn hostWrote(_: *AddressSpace, mem: []const u8) void {
        if (is_arm) syncCode(mem);
    }

    /// Has the control thread carry out the queued requests now. Its
    /// munmap is the host kernel's, which shoots down the other stub
    /// threads' TLBs before it returns, so nothing more is needed for
    /// guest threads running meanwhile.
    pub fn shootdown(as: *AddressSpace) void {
        lockSlow(&as.ctl_lock);
        defer as.ctl_lock.unlock();
        // No stub, no mappings: the first run carries them all out.
        if (as.stub) |*s| as.flushOps(s, 0) catch {};
    }

    pub fn setLostHook(as: *AddressSpace, h: engine.LostHook) void {
        if (as.hooked.load(.acquire)) return;
        const w = &as.engine.watch;
        lockSlow(&w.lock);
        defer w.lock.unlock();
        if (as.lost_hook == null) as.lost_hook = h;
        as.hooked.store(true, .release);
    }

    /// Whether the stub has died from outside h9.
    pub fn lost(as: *AddressSpace) bool {
        const s = &(as.stub orelse return false);
        return s.gone.load(.acquire);
    }

    pub fn destroy(as: *AddressSpace) void {
        // The vCPUs that own threads here forget it, so none reaches back
        // into the space once it's freed. Owners are live: a vCPU gives
        // up its thread before it's destroyed (`State.disown`).
        {
            lockSlow(&as.engine.own_lock);
            defer as.engine.own_lock.unlock();
            for (as.threads[1..as.nthreads]) |t| if (t.owner) |o| {
                if (o.owned_in == as) o.owned_in = null;
            };
        }
        as.engine.watch.remove(as);
        if (as.stub) |*s| s.stop(as.nthreads);
        const gpa = as.engine.gpa;
        as.regions.deinit(gpa);
        as.ops.deinit(gpa);
        gpa.destroy(as);
    }

    fn startStub(as: *AddressSpace) engine.Error!*Stub {
        lockSlow(&as.ctl_lock);
        defer as.ctl_lock.unlock();
        if (as.stub == null) {
            as.stub = try Stub.start(as.engine);
            as.engine.watch.add(as.engine.gpa, as);
        }
        return &as.stub.?;
    }

    /// Has thread `k` carry out the queued requests, in as many rounds as
    /// its control page needs. Called with `ctl_lock` held and the thread
    /// stopped.
    fn flushOps(as: *AddressSpace, s: *Stub, k: usize) engine.Error!void {
        try as.waitRide(s);
        while (try as.flushOne(s, k)) {}
    }

    /// One round of `flushOps`: whether there was anything to do.
    fn flushOne(as: *AddressSpace, s: *Stub, k: usize) engine.Error!bool {
        const ctl = &s.ctls[k];
        as.lockSpin();
        const n = @min(as.ops.items.len, abi.max_ops);
        @memcpy(ctl.ops[0..n], as.ops.items[0..n]);
        ctl.nops = @intCast(n);
        as.ops.replaceRangeAssumeCapacity(0, n, &.{});
        as.inflight += n;
        as.lock.unlock();
        if (n == 0) return false;
        defer {
            as.lockSpin();
            as.inflight -= n;
            as.lock.unlock();
        }
        s.go(k, .ops);
        try s.wait(k);
        return true;
    }

    /// Hands thread `k` the queued requests with its next run, to carry
    /// out before guest code, which saves a round trip to the stub for
    /// them. Called with `ctl_lock` held and the thread stopped; requests
    /// past what one control page holds go first, the usual way.
    fn takeRide(as: *AddressSpace, s: *Stub, k: usize) engine.Error!void {
        try as.waitRide(s);
        const ctl = &s.ctls[k];
        while (true) {
            as.lockSpin();
            const n = as.ops.items.len;
            if (n <= abi.max_ops) {
                @memcpy(ctl.ops[0..n], as.ops.items[0..n]);
                @atomicStore(u32, &ctl.nops, @intCast(n), .release);
                as.ops.clearRetainingCapacity();
                if (n > 0) {
                    as.inflight += n;
                    as.ride_k = k;
                    as.ride_n = n;
                }
                as.lock.unlock();
                return;
            }
            as.lock.unlock();
            _ = try as.flushOne(s, k);
        }
    }

    /// The ride's requests are done (or the stub is gone): they leave
    /// `inflight`. Called with `lock` held.
    fn endRide(as: *AddressSpace) void {
        as.inflight -= as.ride_n;
        as.ride_k = 0;
        as.ride_n = 0;
    }

    /// Thread `k`'s run has ended, so a ride it had is done.
    fn rideDone(as: *AddressSpace, k: usize) void {
        as.lockSpin();
        defer as.lock.unlock();
        if (as.ride_k == k) as.endRide();
    }

    /// Waits for a ride's requests to be carried out, so requests after
    /// them go after them. The stub does them as soon as it takes the
    /// run, so it's a short wait. Called with `ctl_lock` held.
    fn waitRide(as: *AddressSpace, s: *Stub) engine.Error!void {
        var i: usize = 0;
        while (true) : (i += 1) {
            as.lockSpin();
            const k = as.ride_k;
            if (k == 0 or @atomicLoad(u32, &s.ctls[k].nops, .acquire) == 0) {
                if (k != 0) as.endRide();
                as.lock.unlock();
                return;
            }
            as.lock.unlock();
            if (s.gone.load(.acquire)) return error.HypervisorFailed;
            if (i < 1000) std.atomic.spinLoopHint() else {
                if (i % 1024 == 0 and s.dead()) {
                    s.gone.store(true, .release);
                    return error.HypervisorFailed;
                }
                _ = linux.sched_yield();
            }
        }
    }

    /// Whether requests are queued, or being carried out on another
    /// thread, so that guest code mustn't run until they're done.
    fn opsPending(as: *AddressSpace) bool {
        as.lockSpin();
        defer as.lock.unlock();
        return as.ops.items.len != 0 or as.inflight != 0;
    }

    fn genNow(as: *AddressSpace) u64 {
        as.lockSpin();
        defer as.lock.unlock();
        return as.gen;
    }

    /// The stub thread for vCPU `v` to run on: the one it ran last if
    /// that's free, else an unowned one, a new one, or any free one, in
    /// that order.
    ///
    /// A vCPU owns at most one thread, in one space, and gives it up when
    /// it leaves the space or is destroyed (`State.disown`), so the next
    /// vCPU takes it. A vfork child runs in its parent's space on a vCPU
    /// of its own, and without that each one left its thread owned by a
    /// vCPU that was gone, and the next started another, up to the limit.
    fn takeThread(as: *AddressSpace, s: *Stub, v: *State) engine.Error!usize {
        {
            as.lockSpin();
            defer as.lock.unlock();
            const last = v.thread;
            if (last > 0 and last < as.nthreads) {
                const t = &as.threads[last];
                if (t.owner == v and t.ready and !t.busy) {
                    t.busy = true;
                    return last;
                }
            }
        }
        const ol = &as.engine.own_lock;
        lockSlow(ol);
        // It owns one elsewhere only if it moved here without
        // `setAddressSpace`, which never happens; but if so, it goes.
        if (v.owned_in) |o| if (o != as) v.disownLocked();
        as.lockSpin();
        const k = pick: {
            for (as.threads[1..as.nthreads], 1..) |t, i| {
                if (t.owner == null and t.ready and !t.busy) break :pick i;
            }
            if (as.nthreads < abi.max_threads) {
                const i = as.nthreads;
                as.nthreads += 1;
                as.threads[i] = .{ .busy = true };
                as.own(v, i);
                as.lock.unlock();
                ol.unlock();
                try as.startThread(s, i);
                as.lockSpin();
                as.threads[i].ready = true;
                as.lock.unlock();
                return i;
            }
            for (as.threads[1..as.nthreads], 1..) |t, i| {
                if (t.ready and !t.busy) break :pick i;
            }
            as.lock.unlock();
            ol.unlock();
            return error.HypervisorFailed;
        };
        as.threads[k].busy = true;
        as.own(v, k);
        as.lock.unlock();
        ol.unlock();
        return k;
    }

    /// Makes `v` thread `k`'s owner, and its last thread here no longer
    /// its. Called with the engine's `own_lock` and `lock` held.
    fn own(as: *AddressSpace, v: *State, k: usize) void {
        const last = v.thread;
        if (v.owned_in == as and last > 0 and last < as.nthreads and as.threads[last].owner == v)
            as.threads[last].owner = null;
        as.threads[k].owner = v;
        v.owned_in = as;
        v.thread = k;
    }

    fn putThread(as: *AddressSpace, k: usize) void {
        as.lockSpin();
        defer as.lock.unlock();
        as.threads[k].busy = false;
    }

    /// Has the control thread start thread `k`, and waits until it's
    /// ready. On failure the slot stays busy, and unused.
    fn startThread(as: *AddressSpace, s: *Stub, k: usize) engine.Error!void {
        const ctl0 = &s.ctls[0];
        @atomicStore(u32, &s.ctls[k].state, @intFromEnum(abi.State.guest), .release);
        {
            lockSlow(&as.ctl_lock);
            defer as.ctl_lock.unlock();
            ctl0.ops[0] = .{ .va = k, .len = 0, .off = 0, .prot = 0, .kind = .thread };
            ctl0.nops = 1;
            s.go(0, .ops);
            try s.wait(0);
            if (failed(ctl0.err)) return error.HypervisorFailed;
        }
        try s.wait(k);
        if (s.ctls[k].why != .ready) return error.HypervisorFailed;
    }
};

const State = struct {
    engine: *Engine,
    as: ?*AddressSpace = null,
    ureg: Ureg = .{},
    extra: Extra = if (is_arm) .{} else .init,
    /// The stub thread it last ran on, in whichever space; 0 for none.
    thread: usize = 0,
    /// The space where it owns `thread`, while it's live; under the
    /// engine's `own_lock`.
    owned_in: ?*AddressSpace = null,
    /// Guards `kicked` and `running` between `run` and `kick`.
    lock: std.atomic.Mutex = .unlocked,
    kicked: bool = false,
    /// The stub thread running guest code for this vCPU, for `kick`.
    running: ?Running = null,

    const Running = struct { pid: i32, tid: i32, ctl: *abi.Ctl };

    fn lockSpin(s: *State) void {
        while (!s.lock.tryLock()) std.atomic.spinLoopHint();
    }

    /// Gives up the thread it owns, if any, so another vCPU can take it.
    fn disown(s: *State) void {
        const own = &s.engine.own_lock;
        lockSlow(own);
        defer own.unlock();
        s.disownLocked();
    }

    /// `disown`, with the engine's `own_lock` held.
    fn disownLocked(s: *State) void {
        const as = s.owned_in orelse return;
        s.owned_in = null;
        as.lockSpin();
        defer as.lock.unlock();
        const k = s.thread;
        if (k > 0 and k < as.nthreads and as.threads[k].owner == s) as.threads[k].owner = null;
    }
};

pub const Vcpu = struct {
    s: *State,

    pub fn destroy(v: *Vcpu) void {
        v.s.disown();
        v.s.engine.gpa.destroy(v.s);
    }

    /// The space it leaves may be gone already (an exec destroys the old
    /// one before the next run sets the new), so only `owned_in`, which
    /// the space clears as it goes, is followed back to it.
    pub fn setAddressSpace(v: *Vcpu, as: *AddressSpace) engine.Error!void {
        if (v.s.as != as) v.s.disown();
        v.s.as = as;
    }

    pub fn getUreg(v: *Vcpu, u: *engine.Ureg) void {
        u.* = if (is_arm) .{ .arm64 = v.s.ureg } else .{ .amd64 = v.s.ureg };
    }

    pub fn setUreg(v: *Vcpu, u: *const engine.Ureg) void {
        v.s.ureg = if (is_arm) u.arm64 else u.amd64;
    }

    pub fn getExtra(v: *Vcpu, x: *engine.Extra) engine.Error!void {
        x.* = if (is_arm) .{ .arm64 = v.s.extra } else .{ .amd64 = v.s.extra };
    }

    pub fn setExtra(v: *Vcpu, x: *const engine.Extra) engine.Error!void {
        v.s.extra = if (is_arm) x.arm64 else x.amd64;
    }

    /// Safe from any thread. A kick before `run` makes the next run return
    /// `.interrupted` at once.
    pub fn kick(v: *Vcpu) void {
        const s = v.s;
        s.lockSpin();
        defer s.lock.unlock();
        s.kicked = true;
        if (s.running) |r| {
            @atomicStore(u32, &r.ctl.kick, 1, .seq_cst);
            _ = linux.tgkill(r.pid, r.tid, @enumFromInt(SIGURG));
        }
    }

    pub fn run(v: *Vcpu) engine.Error!engine.Exit {
        const s = v.s;
        const as = s.as orelse return error.BadAddress;
        const stub = try as.startStub();
        const k = try as.takeThread(stub, s);
        defer as.putThread(k);
        const ctl = &stub.ctls[k];
        while (true) {
            // The requests queued by now are carried out before the guest
            // runs (below).
            const gen = as.genNow();
            const exit = try v.runOnce(as, stub, k, ctl);
            // arm64: an access through a misaligned SP, which h9 carries
            // out itself (`emulateSp`), and runs on.
            if (is_arm and exit == .fault and exit.fault.syndrome >> 26 == ec_sp_align) {
                if (emulateSp(as, &s.ureg, &s.extra)) |e| return e;
                continue;
            }
            if (exit != .fault or as.genNow() == gen) return exit;
            // A fault while another thread changed the mappings may be on
            // a page the stub hadn't mapped yet: an RFMEM process (a
            // libthread proc) touching heap that another one's brk just
            // grew, while this one stayed in user mode, so its stub never
            // stopped to carry out the request. `runOnce` has read back
            // the registers as at the fault, so run it again, with the
            // requests carried out; a real fault faults again with no new
            // requests in between.
        }
    }

    fn runOnce(v: *Vcpu, as: *AddressSpace, stub: *Stub, k: usize, ctl: *abi.Ctl) engine.Error!engine.Exit {
        const s = v.s;
        writeRegs(ctl, &s.ureg, &s.extra);
        {
            s.lockSpin();
            defer s.lock.unlock();
            if (s.kicked) {
                s.kicked = false;
                return .interrupted;
            }
            @atomicStore(u32, &ctl.kick, 0, .seq_cst);
            s.running = .{ .pid = stub.pid, .tid = @intCast(ctl.tid), .ctl = ctl };
        }
        // The queued requests go with the run, and the stub carries them
        // out before guest code. Another vCPU's flush or ride may have
        // taken this one's requests (a page its last fault mapped) off the
        // queue without carrying them out yet; waiting on `ctl_lock`, and
        // for a ride (`takeRide`), waits for those, so the guest doesn't
        // run against the stub's old mappings and fault again on a page h9
        // has already mapped, which is SIGSEGV.
        if (as.opsPending()) {
            lockSlow(&as.ctl_lock);
            defer as.ctl_lock.unlock();
            as.takeRide(stub, k) catch |e| {
                s.lockSpin();
                s.running = null;
                s.lock.unlock();
                return e;
            };
        }
        stub.go(k, .run);
        const result = stub.wait(k);
        as.rideDone(k);
        {
            s.lockSpin();
            defer s.lock.unlock();
            s.running = null;
            if (result) |_| {
                if (ctl.why == .interrupted) s.kicked = false;
            } else |_| {}
        }
        try result;
        readRegs(ctl, &s.ureg, &s.extra);
        return decode(ctl, &s.ureg);
    }
};

comptime {
    std.debug.assert(abi.xs_max == engine.xs_max);
}

fn writeRegs(ctl: *abi.Ctl, u: *const Ureg, x: *const Extra) void {
    if (is_arm) return writeRegsA64(ctl, u, x);
    const r = &ctl.regs;
    inline for (.{ "ax", "bx", "cx", "dx", "si", "di", "bp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "pc", "sp", "flags" }) |f| {
        @field(r, f) = @field(u, f);
    }
    @memcpy(&ctl.fx, std.mem.asBytes(&x.fx)[0..abi.fx_len]);
    const n = x.xlen;
    ctl.xlen = n;
    ctl.xfeatures = x.xfeatures;
    if (n > 0) {
        // Components in their initial state needn't be copied (see the
        // stub's loadRegs).
        const bv = std.mem.readInt(u64, x.xs[0..8], .little);
        const m: usize = if (bv & ~@as(u64, 3) != 0) n else 64;
        @memcpy(ctl.xs[0..m], x.xs[0..m]);
    }
    ctl.fs_base = x.tls;
    ctl.gs_base = x.gs;
}

fn readRegs(ctl: *const abi.Ctl, u: *Ureg, x: *Extra) void {
    if (is_arm) return readRegsA64(ctl, u, x);
    const r = &ctl.regs;
    inline for (.{ "ax", "bx", "cx", "dx", "si", "di", "bp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "pc", "sp", "flags" }) |f| {
        @field(u, f) = @field(r, f);
    }
    const fx = &x.fx;
    @memcpy(std.mem.asBytes(fx)[0..abi.fx_len], &ctl.fx);
    // A component in its initial state may not be written out.
    const bv = ctl.xstate_bv;
    if (bv & 1 == 0) {
        const mxcsr = fx.mxcsr;
        const xmm = fx.xmm;
        fx.* = engine.X86Extra.init.fx;
        fx.mxcsr = mxcsr;
        fx.xmm = xmm;
    }
    if (bv & 2 == 0) fx.xmm = @splat(0);
    fx.mxcsr_mask = 0xffff;
    fx._r2 = @splat(0);
    const n = @min(ctl.xlen, abi.xs_max);
    x.xlen = n;
    x.xfeatures = ctl.xfeatures;
    if (n > 0) {
        const xbv = std.mem.readInt(u64, ctl.xs[0..8], .little);
        const m: usize = if (xbv & ~@as(u64, 3) != 0) n else 64;
        @memcpy(x.xs[0..m], ctl.xs[0..m]);
    }
    x.tls = ctl.fs_base;
    x.gs = ctl.gs_base;
}

fn decode(ctl: *const abi.Ctl, u: *Ureg) engine.Exit {
    if (is_arm) return decodeA64(ctl, u);
    switch (ctl.why) {
        .syscall => {
            u.type = vector_syscall;
            return .syscall;
        },
        .interrupted => return .interrupted,
        .trap => {},
        else => return .{ .other = @intFromEnum(ctl.why) },
    }
    u.type = ctl.trapno;
    u.@"error" = ctl.err;
    if (ctl.signo == SIGSEGV and ctl.trapno == vector_pf) {
        const e = ctl.err;
        return .{ .fault = .{
            .addr = ctl.addr,
            .access = if (e & 0x10 != 0) .exec else if (e & 2 != 0) .write else .read,
            .syndrome = e,
        } };
    }
    if (ctl.signo == SIGBUS) return .{ .fault = .{ .addr = ctl.addr, .access = .read, .syndrome = ctl.trapno } };
    if (ctl.trapno == vector_bp) return .breakpoint;
    return .{ .fault = .{ .addr = u.pc, .access = .exec, .syndrome = ctl.trapno } };
}

fn writeRegsA64(ctl: *abi.Ctl, u: *const arm64.Ureg, x: *const engine.Arm64Extra) void {
    ctl.regs = .{ .r = u.r, .sp = u.sp, .pc = u.pc, .pstate = u.psr };
    ctl.v = x.v;
    ctl.fpsr = @truncate(x.fpsr);
    ctl.fpcr = @truncate(x.fpcr);
    ctl.tls = x.tls;
}

fn readRegsA64(ctl: *const abi.Ctl, u: *arm64.Ureg, x: *engine.Arm64Extra) void {
    const r = &ctl.regs;
    u.r = r.r;
    u.sp = r.sp;
    u.pc = r.pc;
    u.psr = r.pstate;
    x.v = ctl.v;
    x.fpsr = ctl.fpsr;
    x.fpcr = ctl.fpcr;
    x.tls = ctl.tls;
}

/// An arm64 exit as the hypervisor engines report it (kvm.zig), with the
/// ESR in Ureg.type: the stub's, from the host's signal frame or made
/// from the signal (sud_stub.zig's `a64.esr`).
fn decodeA64(ctl: *const abi.Ctl, u: *arm64.Ureg) engine.Exit {
    switch (ctl.why) {
        .syscall => {
            u.type = arm64.EC_SVC64 << 26 | 1 << 25;
            return .syscall;
        },
        .interrupted => return .interrupted,
        .trap => {},
        else => return .{ .other = @intFromEnum(ctl.why) },
    }
    const esr = ctl.trapno;
    u.type = esr;
    return switch (esr >> 26) {
        arm64.EC_BRK64, arm64.EC_BKPT_LOWER, arm64.EC_BKPT_SAME => .breakpoint,
        arm64.EC_IABT_LOWER => .{ .fault = .{ .addr = ctl.addr, .access = .exec, .syndrome = esr } },
        arm64.EC_DABT_LOWER => .{ .fault = .{ .addr = ctl.addr, .access = if (esr & (1 << 6) != 0) .write else .read, .syndrome = esr } },
        else => .{ .fault = .{ .addr = u.pc, .access = .exec, .syndrome = esr } },
    };
}

/// The host's CTR_EL0, which says whether instruction fetches see stores
/// without cache maintenance (DIC, bit 29) and data without cleaning it
/// to the point of unification (IDC, bit 28), and the cache lines' sizes.
var ctr_el0: u64 = 0;
var ctr_read: std.atomic.Value(bool) = .init(false);

fn ctr() u64 {
    if (!ctr_read.load(.acquire)) {
        ctr_el0 = asm volatile ("mrs %[r], ctr_el0"
            : [r] "=r" (-> u64),
        );
        ctr_read.store(true, .release);
    }
    return ctr_el0;
}

/// Makes code h9 wrote through its own mapping of guest memory visible
/// to the guest's instruction fetches, as Linux's __clear_cache does: the
/// stub maps the same pages, and the host kernel syncs the caches only
/// when a page is first mapped executable there. Nothing to do on CPUs
/// whose caches are coherent for it (CTR_EL0's DIC and IDC, as on
/// Neoverse cores).
fn syncCode(mem: []const u8) void {
    if (!is_arm or mem.len == 0) return;
    const c = ctr();
    const start = @intFromPtr(mem.ptr);
    const end = start + mem.len;
    if (c & (1 << 28) == 0) {
        const line = @as(usize, 4) << @intCast((c >> 16) & 0xf);
        var a = start & ~(line - 1);
        while (a < end) : (a += line) asm volatile ("dc cvau, %[a]"
            :
            : [a] "r" (a),
            : .{ .memory = true });
    }
    asm volatile ("dsb ish" ::: .{ .memory = true });
    if (c & (1 << 29) == 0) {
        const line = @as(usize, 4) << @intCast(c & 0xf);
        var a = start & ~(line - 1);
        while (a < end) : (a += line) asm volatile ("ic ivau, %[a]"
            :
            : [a] "r" (a),
            : .{ .memory = true });
        asm volatile ("dsb ish" ::: .{ .memory = true });
    }
    asm volatile ("isb" ::: .{ .memory = true });
}

/// The SP alignment fault's exception class.
const ec_sp_align = 0x26;

/// A load or store with SP as its base, decoded (`decodeSpAccess`).
const SpAccess = struct {
    load: bool,
    /// Bytes per register: 1, 2, 4, 8, or 16.
    size: u8,
    pair: bool = false,
    /// A sign-extending load, into X or (`to32`) W.
    signed: bool = false,
    to32: bool = false,
    /// To or from V registers.
    fp: bool = false,
    rt: u5,
    rt2: u5 = 0,
    off: i64,
    mode: enum { offset, pre, post },
    /// A prefetch: nothing to do but step past it.
    prefetch: bool = false,
};

/// Decodes `insn` if it's a load or store, or a pair of them, whose base
/// is SP, in the immediate forms compilers use for the stack: LDR and STR
/// (unsigned offset, unscaled, pre- and post-index), their byte, half,
/// signed, and FP/SIMD variants, and LDP and STP.
fn decodeSpAccess(insn: u32) ?SpAccess {
    if ((insn >> 5) & 31 != 31) return null;
    const rt: u5 = @truncate(insn);
    const v = (insn >> 26) & 1 == 1;
    if (insn & 0x3A000000 == 0x28000000) {
        // LDP, STP, LDPSW, and their FP forms.
        const opc = insn >> 30;
        const load = (insn >> 22) & 1 == 1;
        const size: u8 = if (v) switch (opc) {
            0 => 4,
            1 => 8,
            2 => 16,
            else => return null,
        } else switch (opc) {
            0 => 4,
            1 => if (load) 4 else return null,
            2 => 8,
            else => return null,
        };
        const imm7: i64 = @as(i7, @bitCast(@as(u7, @truncate(insn >> 15))));
        return .{
            .load = load,
            .size = size,
            .pair = true,
            .signed = !v and opc == 1,
            .fp = v,
            .rt = rt,
            .rt2 = @truncate(insn >> 10),
            .off = imm7 * size,
            .mode = switch ((insn >> 23) & 3) {
                1 => .post,
                3 => .pre,
                else => .offset,
            },
        };
    }
    var off: i64 = undefined;
    var mode: @FieldType(SpAccess, "mode") = .offset;
    const sz = insn >> 30;
    const opc = (insn >> 22) & 3;
    const bytes: u8 = if (v and sz == 0 and opc & 2 != 0) 16 else @as(u8, 1) << @intCast(sz);
    if (insn & 0x3B000000 == 0x39000000) {
        off = @as(i64, (insn >> 10) & 0xfff) * bytes;
    } else if (insn & 0x3B200000 == 0x38000000) {
        off = @as(i9, @bitCast(@as(u9, @truncate(insn >> 12))));
        mode = switch ((insn >> 10) & 3) {
            1 => .post,
            3 => .pre,
            else => .offset,
        };
    } else return null;
    if (v) {
        if (sz != 0 and opc & 2 != 0) return null;
        return .{ .load = opc & 1 == 1, .size = bytes, .fp = true, .rt = rt, .off = off, .mode = mode };
    }
    return switch (opc) {
        0 => .{ .load = false, .size = bytes, .rt = rt, .off = off, .mode = mode },
        1 => .{ .load = true, .size = bytes, .rt = rt, .off = off, .mode = mode },
        2 => if (sz == 3)
            .{ .load = true, .size = 8, .rt = rt, .off = off, .mode = mode, .prefetch = true }
        else
            .{ .load = true, .size = bytes, .signed = true, .rt = rt, .off = off, .mode = mode },
        else => if (sz < 2) .{ .load = true, .size = bytes, .signed = true, .to32 = true, .rt = rt, .off = off, .mode = mode } else null,
    };
}

/// Copies between `buf` and guest memory at `va`, across the regions it
/// spans, if they're all there and allow the access; otherwise returns
/// the first address that isn't, for a fault there.
fn guestAccess(as: *AddressSpace, va: u64, buf: []u8, write: bool) ?u64 {
    as.lockSpin();
    defer as.lock.unlock();
    var done: usize = 0;
    while (done < buf.len) {
        const a = va +% done;
        const r = for (as.regions.items) |r| {
            if (a >= r.va and a - r.va < r.mem.len) break r;
        } else return a;
        if (if (write) !r.perms.write else !r.perms.read) return a;
        const n = @min(buf.len - done, r.mem.len - (a - r.va));
        const mem = r.mem[a - r.va ..][0..n];
        if (write) @memcpy(mem, buf[done..][0..n]) else @memcpy(buf[done..][0..n], mem);
        done += n;
    }
    return null;
}

/// Carries out an arm64 load or store through a misaligned SP, which
/// faulted: Linux runs user code with SP alignment checking on
/// (SCTLR_EL1.SA0), which 9front turns off, and KVM's and HVF's shims
/// leave off. 9front keeps SP only 8-byte aligned, and a libthread
/// thread's stack comes from malloc, 8 off a multiple of 16, so its every
/// SP-based access faults here. Returns null when it's done and the guest
/// may run on, past the instruction; otherwise the exit to report: the
/// fault as it was if the instruction isn't one this knows, or a data
/// abort at a page that isn't there or doesn't allow the access, which
/// the machine fixes (bringing the page in, breaking copy-on-write) before
/// the access faults again.
fn emulateSp(as: *AddressSpace, u: *arm64.Ureg, x: *engine.Arm64Extra) ?engine.Exit {
    const align_fault: engine.Exit = .{ .fault = .{ .addr = u.pc, .access = .exec, .syndrome = u.type } };
    var ib: [4]u8 = undefined;
    if (guestAccess(as, u.pc, &ib, false) != null) return align_fault;
    const d = decodeSpAccess(std.mem.readInt(u32, &ib, .little)) orelse return align_fault;
    const n: usize = d.size;
    const total = if (d.pair) 2 * n else n;
    const addr = if (d.mode == .post) u.sp else u.sp +% @as(u64, @bitCast(d.off));
    var buf: [32]u8 = @splat(0);
    if (!d.prefetch) {
        if (!d.load) {
            regBytes(u, x, d, d.rt, buf[0..n]);
            if (d.pair) regBytes(u, x, d, d.rt2, buf[n..][0..n]);
        }
        if (guestAccess(as, addr, buf[0..total], !d.load)) |bad| {
            // A data abort from EL0, a translation fault, with WnR for a
            // store, as KVM reports one.
            const wnr: u64 = if (d.load) 0 else 1 << 6;
            const esr: u64 = arm64.EC_DABT_LOWER << 26 | 1 << 25 | wnr | 0x07;
            u.type = esr;
            return .{ .fault = .{ .addr = bad, .access = if (d.load) .read else .write, .syndrome = esr } };
        }
        if (d.load) {
            setReg(u, x, d, d.rt, buf[0..n]);
            if (d.pair) setReg(u, x, d, d.rt2, buf[n..][0..n]);
        }
    }
    if (d.mode != .offset) u.sp +%= @as(u64, @bitCast(d.off));
    u.pc += 4;
    return null;
}

/// Register `r`'s low `out.len` bytes, for a store.
fn regBytes(u: *const arm64.Ureg, x: *const engine.Arm64Extra, d: SpAccess, r: u5, out: []u8) void {
    if (d.fp) {
        const v = std.mem.toBytes(x.v[r]);
        @memcpy(out, v[0..out.len]);
    } else {
        const v: u64 = if (r == 31) 0 else u.r[r];
        const b = std.mem.toBytes(v);
        @memcpy(out, b[0..out.len]);
    }
}

/// Loads `in` into register `r`: zero-extended, or sign-extended into X
/// or W as `d` says; a V register's other bits are cleared.
fn setReg(u: *arm64.Ureg, x: *engine.Arm64Extra, d: SpAccess, r: u5, in: []const u8) void {
    if (d.fp) {
        var b: [16]u8 = @splat(0);
        @memcpy(b[0..in.len], in);
        x.v[r] = std.mem.readInt(u128, &b, .little);
        return;
    }
    if (r == 31) return;
    var b: [8]u8 = @splat(0);
    @memcpy(b[0..in.len], in);
    var v = std.mem.readInt(u64, &b, .little);
    if (d.signed) {
        const shift: u6 = @intCast(64 - 8 * in.len);
        v = @bitCast(@as(i64, @bitCast(v << shift)) >> shift);
        if (d.to32) v &= 0xffff_ffff;
    }
    u.r[r] = v;
}

test "decodeSpAccess decodes the stack's loads and stores" {
    // str x30, [sp, #-16]!
    const a = decodeSpAccess(0xf81f0ffe).?;
    try std.testing.expect(!a.load and a.size == 8 and a.rt == 30 and a.off == -16 and a.mode == .pre);
    // ldp x29, x30, [sp], #16
    const b = decodeSpAccess(0xa8c17bfd).?;
    try std.testing.expect(b.load and b.pair and b.size == 8 and b.rt == 29 and b.rt2 == 30 and b.off == 16 and b.mode == .post);
    // stp x29, x30, [sp, #-32]!
    const c = decodeSpAccess(0xa9be7bfd).?;
    try std.testing.expect(!c.load and c.pair and c.off == -32 and c.mode == .pre);
    // ldr w0, [sp, #12]
    const e = decodeSpAccess(0xb9400fe0).?;
    try std.testing.expect(e.load and e.size == 4 and e.off == 12 and e.mode == .offset and !e.signed);
    // ldrsb x1, [sp, #3]
    const f = decodeSpAccess(0x39800fe1).?;
    try std.testing.expect(f.load and f.size == 1 and f.signed and !f.to32 and f.off == 3);
    // str d8, [sp, #8]
    const g = decodeSpAccess(0xfd0007e8).?;
    try std.testing.expect(!g.load and g.fp and g.size == 8 and g.off == 8);
    // ldr q0, [sp, #32]
    const h = decodeSpAccess(0x3dc00be0).?;
    try std.testing.expect(h.load and h.fp and h.size == 16 and h.off == 32);
    // ldur x2, [sp, #-8]
    const i = decodeSpAccess(0xf85f83e2).?;
    try std.testing.expect(i.load and i.size == 8 and i.off == -8 and i.mode == .offset);
    // Not SP-based: ldr x0, [x1]
    try std.testing.expect(decodeSpAccess(0xf9400020) == null);
    // Not a load or store: add sp, sp, #16
    try std.testing.expect(decodeSpAccess(0x910043ff) == null);
}
