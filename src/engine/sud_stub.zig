//! The sud engine's stub (design/epoch-0/native-backend.md): a tiny static
//! x86_64 or arm64 Linux program, linked at `abi.stub_base`, that hosts one guest
//! address space. h9 starts one per address space, with the guest's RAM
//! file, its control pages, and the spin budget h9 and every stub share
//! as file descriptors 3, 4, and 5.
//!
//! At startup the stub unmaps everything outside its own range (the
//! kernel's stack, vDSO and vvar), so the whole of 9front's amd64 layout
//! is free; installs one signal handler, on an alternate stack, for the
//! signals guest code raises; turns on Syscall User Dispatch, so every
//! syscall made outside its own range raises SIGSYS; and installs a
//! seccomp filter that lets through only the few calls the stub itself
//! makes, from its own range.
//!
//! That first thread is the control thread: it never runs guest code,
//! and carries out what h9 asks on control page 0 (start a thread, or map
//! and unmap ranges for a TLB shootdown). Each other thread runs one of
//! h9's vCPUs at a time, so a guest's threads run in parallel in one
//! address space, as on a hypervisor. A new thread turns on dispatch for
//! itself, then traps once (UD2) to enter the handler, which is the only
//! way in or out of guest code.
//!
//! The handler writes the guest's registers and why it stopped to the
//! thread's control page, tells h9, and waits. When h9 resumes it, it
//! carries out the map and unmap requests h9 queued, loads the registers
//! back into the signal frame, and returns into the guest through
//! rt_sigreturn. It finds its thread from its alternate stack, since the
//! stub has no libc and no thread-local storage: FS (TPIDR_EL0 on arm64)
//! belongs to the guest.
//!
//! On arm64 there's no Syscall User Dispatch: Linux has it only where the
//! architecture uses the generic entry code, which arm64 doesn't yet. So
//! the seccomp filter does the trapping too, as the proposal planned for
//! that case: a syscall from outside the stub's range is
//! SECCOMP_RET_TRAP, which raises the same SIGSYS with the syscall not
//! run and the registers as the guest left them, as gVisor's systrap
//! platform does. h9's probe checks it per host, as on x86_64. A new
//! thread enters the handler with UDF rather than UD2.

const std = @import("std");
const linux = std.os.linux;
const abi = @import("sud_abi.zig");
const builtin = @import("builtin");
const is_arm = builtin.cpu.arch == .aarch64;

const ctls: *volatile [abi.max_threads]abi.Ctl = @ptrFromInt(abi.ctl_addr);
const sched: *volatile abi.Sched = @ptrFromInt(abi.sched_addr);

comptime {
    if (@sizeOf(abi.Ctl) > abi.ctl_size) @compileError("Ctl doesn't fit");
}

export var stub_stack: [16 * 1024]u8 align(16) = undefined;
/// Each thread's stack until it first traps, and its signal stack, which
/// the handler runs on and finds the thread from.
const thread_stack_size = 4096;
var thread_stacks: [abi.max_threads][thread_stack_size]u8 align(16) = undefined;
const alt_size = 32 * 1024;
var alt_stacks: [abi.max_threads][alt_size]u8 align(16) = undefined;
/// Syscall User Dispatch's selector, read-only so the guest can't flip it
/// (SYSCALL_DISPATCH_FILTER_BLOCK).
const selector: u8 = 1;
/// Per thread: whether it has yet to report `ready`, and its FS base as
/// last set or read.
var starting: [abi.max_threads]bool = @splat(true);
var fs_bases: [abi.max_threads]u64 = @splat(0);
var gs_bases: [abi.max_threads]u64 = @splat(0);
var parent: usize = 0;
/// Whether the kernel lets user code read and write the FS and GS bases
/// itself (FSGSBASE, Linux 5.9 and later on CPUs that have it), which
/// saves the handler an arch_prctl for each at every exit, and one at a
/// resume that changes either.
var fsgsbase = false;

/// CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD |
/// CLONE_SYSVSEM: the only clone the filter lets through.
const clone_flags = 0x100 | 0x200 | 0x400 | 0x800 | 0x10000 | 0x40000;

pub export fn _start() callconv(.naked) noreturn {
    if (is_arm) asm volatile (
        \\ mov x0, sp
        \\ adrp x1, stub_stack
        \\ add x1, x1, :lo12:stub_stack
        \\ add x1, x1, #16384
        \\ mov sp, x1
        \\ mov x29, #0
        \\ mov x30, #0
        \\ bl stubMain
        \\ udf #0
    ) else asm volatile (
        \\ movq %%rsp, %%rdi
        \\ leaq stub_stack+16384(%%rip), %%rsp
        \\ xorl %%ebp, %%ebp
        \\ call stubMain
        \\ ud2
    );
}

fn sys(n: linux.SYS, a: usize, b: usize, c: usize, d: usize, e: usize, f: usize) usize {
    return linux.syscall6(n, a, b, c, d, e, f);
}

fn die(code: usize) noreturn {
    _ = sys(.exit_group, code, 0, 0, 0, 0, 0);
    unreachable;
}

fn check(rc: usize, code: usize) void {
    if (rc > std.math.maxInt(usize) - 4095) die(code);
}

const PR_SET_NO_NEW_PRIVS = 38;
const PR_SET_SYSCALL_USER_DISPATCH = 59;
const PR_SYS_DISPATCH_ON = 1;
const ARCH_SET_FS = 0x1002;
const ARCH_GET_FS = 0x1003;
const ARCH_SET_GS = 0x1001;
const ARCH_GET_GS = 0x1004;

const SA_SIGINFO = 4;
const SA_ONSTACK = 0x0800_0000;
const SA_RESTORER = 0x0400_0000;

const KSigaction = extern struct {
    handler: usize,
    flags: u64,
    restorer: usize,
    mask: u64,
};

export fn stubRestore() callconv(.naked) noreturn {
    if (is_arm) asm volatile (
        \\ mov x8, #139
        \\ svc #0
    ) else asm volatile (
        \\ movl $15, %%eax
        \\ syscall
    );
}

export fn stubMain(sp: [*]const usize) callconv(.c) noreturn {
    parent = sys(.getppid, 0, 0, 0, 0, 0, 0);
    // The aux vector, on the kernel's stack, before that goes below.
    if (!is_arm) fsgsbase = hwcap2(sp) & HWCAP2_FSGSBASE != 0;
    // Everything but the stub's own range: the kernel's stack, vDSO and
    // vvar, wherever ASLR put them.
    check(sys(.munmap, 0, abi.stub_base, 0, 0, 0, 0), 10);
    check(sys(.munmap, abi.stub_end, abi.user_top - abi.stub_end, 0, 0, 0, 0), 11);
    const PROT_RW = 3; // PROT_READ | PROT_WRITE
    const MAP_SHARED_FIXED = 0x01 | 0x10;
    check(sys(.mmap, abi.ctl_addr, abi.ctls_size, PROT_RW, MAP_SHARED_FIXED, abi.ctl_fd, 0), 12);
    _ = sys(.close, abi.ctl_fd, 0, 0, 0, 0, 0);
    check(sys(.mmap, abi.sched_addr, abi.sched_size, PROT_RW, MAP_SHARED_FIXED, abi.sched_fd, 0), 20);
    _ = sys(.close, abi.sched_fd, 0, 0, 0, 0, 0);

    altStack(0);
    const act: KSigaction = .{
        .handler = @intFromPtr(&handler),
        .flags = SA_SIGINFO | SA_ONSTACK | SA_RESTORER,
        .restorer = @intFromPtr(&stubRestore),
        .mask = ~@as(u64, 0),
    };
    for ([_]u32{ 4, 5, 7, 8, 11, 23, 31 }) |sig| { // ILL TRAP BUS FPE SEGV URG SYS
        check(sys(.rt_sigaction, sig, @intFromPtr(&act), 0, 8, 0, 0), 14);
    }
    // h9's threads may block signals; the guest runs with none blocked.
    const none: u64 = 0;
    check(sys(.rt_sigprocmask, linux.SIG.SETMASK, @intFromPtr(&none), 0, 8, 0, 0), 15);

    check(sys(.prctl, PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0, 0), 16);
    if (!is_arm) dispatchOn();
    installFilter();

    // The control thread: requests on page 0, until h9 goes away.
    const c = &ctls[0];
    c.tid = @intCast(sys(.gettid, 0, 0, 0, 0, 0, 0));
    setAwake(c, true);
    exited(c, .ready);
    while (true) {
        _ = waitHost(c);
        doOps(c);
        exited(c, .ops_done);
    }
}

const AT_HWCAP2 = 26;
const HWCAP2_FSGSBASE = 1 << 1;

/// AT_HWCAP2 from the aux vector after argv and envp, at the entry `sp`.
fn hwcap2(sp: [*]const usize) usize {
    var i: usize = 1 + sp[0] + 1;
    while (sp[i] != 0) i += 1;
    i += 1;
    while (sp[i] != 0) : (i += 2) {
        if (sp[i] == AT_HWCAP2) return sp[i + 1];
    }
    return 0;
}

fn getFs() u64 {
    if (is_arm) return 0;
    if (fsgsbase) return asm volatile ("rdfsbase %[r]"
        : [r] "=r" (-> u64),
    );
    var fs: u64 = 0;
    _ = sys(.arch_prctl, ARCH_GET_FS, @intFromPtr(&fs), 0, 0, 0, 0);
    return fs;
}

fn getGs() u64 {
    if (is_arm) return 0;
    if (fsgsbase) return asm volatile ("rdgsbase %[r]"
        : [r] "=r" (-> u64),
    );
    var gs: u64 = 0;
    _ = sys(.arch_prctl, ARCH_GET_GS, @intFromPtr(&gs), 0, 0, 0, 0);
    return gs;
}

/// arch_prctl takes only bases below TASK_SIZE, and fails on others,
/// where WRFSBASE would fault on a non-canonical one or take a kernel
/// address, so those still go to arch_prctl, to fail as before.
fn setFs(v: u64) void {
    if (is_arm) return;
    if (fsgsbase and userBase(v)) {
        asm volatile ("wrfsbase %[v]"
            :
            : [v] "r" (v),
        );
    } else _ = sys(.arch_prctl, ARCH_SET_FS, v, 0, 0, 0, 0);
}

fn setGs(v: u64) void {
    if (is_arm) return;
    if (fsgsbase and userBase(v)) {
        asm volatile ("wrgsbase %[v]"
            :
            : [v] "r" (v),
        );
    } else _ = sys(.arch_prctl, ARCH_SET_GS, v, 0, 0, 0, 0);
}

fn userBase(v: u64) bool {
    return v < abi.user_top;
}

fn altStack(k: usize) void {
    const ss: linux.stack_t = .{ .sp = &alt_stacks[k], .flags = 0, .size = alt_size };
    check(sys(.sigaltstack, @intFromPtr(&ss), 0, 0, 0, 0, 0), 13);
}

/// Per thread: a new thread doesn't inherit it. x86_64 only; the seccomp
/// filter, which threads do inherit, traps on arm64.
fn dispatchOn() void {
    check(sys(.prctl, PR_SET_SYSCALL_USER_DISPATCH, PR_SYS_DISPATCH_ON, abi.stub_base, abi.stub_end - abi.stub_base, @intFromPtr(&selector), 0), 17);
}

/// Starts thread `k` on its own stack, in `threadMain`. Returns clone's
/// result, which h9 reads from `err`.
fn startThread(k: usize) usize {
    if (k == 0 or k >= abi.max_threads) return @bitCast(@as(isize, -22));
    const top = @intFromPtr(&thread_stacks[k]) + thread_stack_size;
    // arm64's clone is (flags, stack, parent_tid, tls, child_tid). The
    // child has the parent's registers, so x19 holds `k` there.
    if (is_arm) return asm volatile (
        \\ svc #0
        \\ cbnz x0, 1f
        \\ mov x0, x19
        \\ mov x29, #0
        \\ mov x30, #0
        \\ bl threadMain
        \\ udf #0
        \\ 1:
        : [ret] "={x0}" (-> usize),
        : [number] "{x8}" (@intFromEnum(linux.SYS.clone)),
          [flags] "{x0}" (clone_flags),
          [stack] "{x1}" (top),
          [ptid] "{x2}" (0),
          [tls] "{x3}" (0),
          [ctid] "{x4}" (0),
          [k] "{x19}" (k),
        : .{ .memory = true });
    const rc = asm volatile (
        \\ syscall
        \\ testq %%rax, %%rax
        \\ jnz 1f
        \\ movq %%r12, %%rdi
        \\ call threadMain
        \\ ud2
        \\ 1:
        : [ret] "={rax}" (-> usize),
        : [number] "{rax}" (@intFromEnum(linux.SYS.clone)),
          [flags] "{rdi}" (clone_flags),
          [stack] "{rsi}" (top),
          [ptid] "{rdx}" (0),
          [ctid] "{r10}" (0),
          [tls] "{r8}" (0),
          [k] "{r12}" (k),
        : .{ .rcx = true, .r11 = true, .memory = true });
    return rc;
}

export fn threadMain(k: usize) callconv(.c) noreturn {
    altStack(k);
    if (!is_arm) dispatchOn();
    ctls[k].tid = @intCast(sys(.gettid, 0, 0, 0, 0, 0, 0));
    setAwake(&ctls[k], true);
    // Into the handler, which reports `ready` and enters the guest.
    if (is_arm) asm volatile ("udf #0") else asm volatile ("ud2");
    unreachable;
}

// ---- seccomp ----

const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };

const BPF_LD_W_ABS = 0x20;
const BPF_JEQ_K = 0x15;
const BPF_RET_K = 0x06;
const RET_ALLOW = 0x7fff_0000;
const RET_KILL_PROCESS = 0x8000_0000;
const RET_TRAP = 0x0003_0000;
const AUDIT_ARCH_X86_64 = 0xc000_003e;
const AUDIT_ARCH_AARCH64 = 0xc000_00b7;
const audit_arch = if (is_arm) AUDIT_ARCH_AARCH64 else AUDIT_ARCH_X86_64;

/// The calls the stub makes after this point, besides `mmap` and `clone`.
const allowed = if (is_arm)
    [_]linux.SYS{ .futex, .rt_sigreturn, .munmap, .exit_group, .getppid, .gettid, .sigaltstack }
else
    [_]linux.SYS{ .futex, .rt_sigreturn, .munmap, .exit_group, .getppid, .arch_prctl, .gettid, .sigaltstack, .prctl };

/// A syscall from outside the stub's range: Syscall User Dispatch traps
/// those on x86_64 before seccomp sees them, so one that gets here got
/// past it, and kills the stub; on arm64 this is the trap.
const Label = enum { next, kill, allow, mmap, clone, outside };
const Ins = struct { code: u16, k: u32, jt: Label = .next, jf: Label = .next };

/// Allows `allowed`, `mmap` of the RAM file, and `clone` of a thread,
/// from the stub's range only; kills the stub on anything else from the
/// range. On x86_64, Syscall User Dispatch already turns every syscall
/// from outside the range into SIGSYS, so this is the backstop: it holds
/// if the guest finds a way past dispatch, or jumps into the stub's
/// code, and kills the stub on a syscall from outside the range too. On
/// arm64 a syscall from outside the range is SECCOMP_RET_TRAP, the
/// SIGSYS that hands it to h9.
fn installFilter() void {
    const f = comptime blk: {
        var p: [64]Ins = undefined;
        var n: usize = 0;
        const add = struct {
            fn f(q: *[64]Ins, i: *usize, ins: Ins) void {
                q[i.*] = ins;
                i.* += 1;
            }
        }.f;
        add(&p, &n, .{ .code = BPF_LD_W_ABS, .k = 4 }); // arch
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = audit_arch, .jf = .kill });
        add(&p, &n, .{ .code = BPF_LD_W_ABS, .k = 12 }); // instruction_pointer, high half
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = @intCast(abi.stub_base >> 32), .jf = .outside });
        add(&p, &n, .{ .code = BPF_LD_W_ABS, .k = 0 }); // nr
        for (allowed) |sc| add(&p, &n, .{ .code = BPF_JEQ_K, .k = @intFromEnum(sc), .jt = .allow });
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = @intFromEnum(linux.SYS.mmap), .jt = .mmap });
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = @intFromEnum(linux.SYS.clone), .jt = .clone, .jf = .kill });
        const mmap_at = n;
        // mmap: only of the RAM file (args[4], at 16 + 4 * 8).
        add(&p, &n, .{ .code = BPF_LD_W_ABS, .k = 48 });
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = abi.ram_fd, .jt = .allow, .jf = .kill });
        const clone_at = n;
        // clone: only these flags (args[0], both halves).
        add(&p, &n, .{ .code = BPF_LD_W_ABS, .k = 16 });
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = clone_flags, .jf = .kill });
        add(&p, &n, .{ .code = BPF_LD_W_ABS, .k = 20 });
        add(&p, &n, .{ .code = BPF_JEQ_K, .k = 0, .jt = .allow, .jf = .kill });
        const kill_at = n;
        add(&p, &n, .{ .code = BPF_RET_K, .k = RET_KILL_PROCESS });
        const allow_at = n;
        add(&p, &n, .{ .code = BPF_RET_K, .k = RET_ALLOW });
        const outside_at = n;
        add(&p, &n, .{ .code = BPF_RET_K, .k = if (is_arm) RET_TRAP else RET_KILL_PROCESS });
        var out: [n]SockFilter = undefined;
        for (p[0..n], 0..) |ins, i| {
            const at = struct {
                fn f(l: Label, j: usize, m: usize, c: usize, k: usize, a: usize, o: usize) u8 {
                    const t = switch (l) {
                        .next => j + 1,
                        .mmap => m,
                        .clone => c,
                        .kill => k,
                        .allow => a,
                        .outside => o,
                    };
                    return @intCast(t - (j + 1));
                }
            }.f;
            out[i] = .{
                .code = ins.code,
                .k = ins.k,
                .jt = at(ins.jt, i, mmap_at, clone_at, kill_at, allow_at, outside_at),
                .jf = at(ins.jf, i, mmap_at, clone_at, kill_at, allow_at, outside_at),
            };
        }
        break :blk out;
    };
    const prog: SockFprog = .{ .len = f.len, .filter = &f };
    const PR_SET_SECCOMP = 22;
    const SECCOMP_MODE_FILTER = 2;
    check(sys(.prctl, PR_SET_SECCOMP, SECCOMP_MODE_FILTER, @intFromPtr(&prog), 0, 0, 0), 18);
}

// ---- the handler ----

/// struct sigcontext (x86_64), at uc_mcontext.
const Mcontext = extern struct {
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,
    di: u64,
    si: u64,
    bp: u64,
    bx: u64,
    dx: u64,
    ax: u64,
    cx: u64,
    sp: u64,
    ip: u64,
    flags: u64,
    cs: u16,
    gs: u16,
    fs: u16,
    ss: u16,
    err: u64,
    trapno: u64,
    oldmask: u64,
    cr2: u64,
    fpstate: ?[*]u8,
};

const Ucontext = extern struct {
    flags: u64,
    link: usize,
    ss_sp: usize,
    ss_flags: u64,
    ss_size: u64,
    mc: Mcontext,
};

const Siginfo = extern struct {
    signo: i32,
    errno: i32,
    code: i32,
    _pad: i32,
    addr: u64,
};

const FP_XSTATE_MAGIC1: u32 = 0x4650_5853;

fn futexWait(p: *volatile u32, v: u32, ts: ?*const linux.timespec) void {
    _ = sys(.futex, @intFromPtr(p), 0, v, @intFromPtr(ts), 0, 0); // FUTEX_WAIT, shared
}

fn futexWake(p: *volatile u32) void {
    _ = sys(.futex, @intFromPtr(p), 1, 1, 0, 0, 0); // FUTEX_WAKE, shared
}

fn load(p: *volatile u32) u32 {
    return @atomicLoad(u32, @volatileCast(p), .seq_cst);
}

fn store(p: *volatile u32, v: u32) void {
    @atomicStore(u32, @volatileCast(p), v, .seq_cst);
}

/// Spins at most this many rounds for h9's answer before sleeping on the
/// futex (about 50 µs on a 2 GHz Xeon).
const spin_rounds = 4000;

/// Counts the thread in `sched.busy` while it's awake: from when it
/// starts, through running guest code and spinning, until it sleeps on
/// its futex. The flag goes first and comes off last, so if the stub is
/// killed in between, h9 takes out one too many rather than one too few.
fn setAwake(ctl: *volatile abi.Ctl, on: bool) void {
    if (on) {
        store(&ctl.awake, 1);
        _ = @atomicRmw(i32, @volatileCast(&sched.busy), .Add, 1, .seq_cst);
    } else {
        _ = @atomicRmw(i32, @volatileCast(&sched.busy), .Sub, 1, .seq_cst);
        store(&ctl.awake, 0);
    }
}

/// Whether this thread may keep spinning: only while the threads awake
/// for guests, itself among them, leave a CPU for the h9 thread serving
/// it. Past that, spinning takes a CPU from the guest or h9.
fn maySpin() bool {
    return @atomicLoad(i32, @volatileCast(&sched.busy), .monotonic) < @atomicLoad(i32, @volatileCast(&sched.ncpus), .monotonic);
}

/// Waits for h9 to hand the stub something other than `exited`. If h9
/// goes away, the stub follows.
fn waitHost(ctl: *volatile abi.Ctl) u32 {
    var i: usize = 0;
    while (i < spin_rounds and maySpin()) : (i += 1) {
        const s = load(&ctl.state);
        if (s != @intFromEnum(abi.State.exited)) return s;
        std.atomic.spinLoopHint();
    }
    const ts: linux.timespec = .{ .sec = 1, .nsec = 0 };
    setAwake(ctl, false);
    defer setAwake(ctl, true);
    while (true) {
        store(&ctl.stub_waiting, 1);
        const s = load(&ctl.state);
        if (s != @intFromEnum(abi.State.exited)) {
            store(&ctl.stub_waiting, 0);
            return s;
        }
        futexWait(&ctl.state, s, &ts);
        store(&ctl.stub_waiting, 0);
        if (sys(.getppid, 0, 0, 0, 0, 0, 0) != parent) die(0);
    }
}

fn exited(ctl: *volatile abi.Ctl, why: abi.Why) void {
    ctl.why = why;
    store(&ctl.state, @intFromEnum(abi.State.exited));
    if (load(&ctl.host_waiting) != 0) futexWake(&ctl.state);
}

fn doOps(ctl: *volatile abi.Ctl) void {
    const n = @min(ctl.nops, abi.max_ops);
    for (0..n) |i| {
        const op = ctl.ops[i];
        switch (op.kind) {
            .map => _ = sys(.mmap, op.va, op.len, op.prot, 0x01 | 0x10, abi.ram_fd, op.off),
            .unmap => _ = sys(.munmap, op.va, op.len, 0, 0, 0, 0),
            .thread => ctl.err = startThread(@intCast(op.va)),
            _ => {},
        }
    }
    ctl.nops = 0;
}

fn saveRegs(ctl: *volatile abi.Ctl, k: usize, mc: *const Mcontext) void {
    const r = &ctl.regs;
    r.ax = mc.ax;
    r.bx = mc.bx;
    r.cx = mc.cx;
    r.dx = mc.dx;
    r.si = mc.si;
    r.di = mc.di;
    r.bp = mc.bp;
    r.r8 = mc.r8;
    r.r9 = mc.r9;
    r.r10 = mc.r10;
    r.r11 = mc.r11;
    r.r12 = mc.r12;
    r.r13 = mc.r13;
    r.r14 = mc.r14;
    r.r15 = mc.r15;
    r.pc = mc.ip;
    r.sp = mc.sp;
    r.flags = mc.flags;
    if (mc.fpstate) |fp| {
        @memcpy(@volatileCast(&ctl.fx), fp[0..abi.fx_len]);
        const magic = std.mem.readInt(u32, fp[464..468], .little);
        ctl.xstate_bv = if (magic == FP_XSTATE_MAGIC1) std.mem.readInt(u64, fp[512..520], .little) else 3;
        // The XSAVE state past the FXSAVE image goes with the vCPU: to
        // the next stub thread it runs on, and into a guest signal
        // frame, so a handler's AVX doesn't leak into what it
        // interrupted. Components in their initial state aren't copied.
        const n = xsLen(fp);
        ctl.xlen = n;
        if (n > 0) {
            ctl.xfeatures = std.mem.readInt(u64, fp[472..480], .little);
            const xs = @volatileCast(&ctl.xs);
            if (ctl.xstate_bv & ~@as(u64, 3) != 0) {
                @memcpy(xs[0..n], fp[512..][0..n]);
            } else {
                @memcpy(xs[0..64], fp[512..576]);
            }
        }
    }
    const fs = getFs();
    fs_bases[k] = fs;
    ctl.fs_base = fs;
    const gs = getGs();
    gs_bases[k] = gs;
    ctl.gs_base = gs;
}

fn loadRegs(ctl: *volatile abi.Ctl, k: usize, mc: *Mcontext) void {
    const r = &ctl.regs;
    mc.ax = r.ax;
    mc.bx = r.bx;
    mc.cx = r.cx;
    mc.dx = r.dx;
    mc.si = r.si;
    mc.di = r.di;
    mc.bp = r.bp;
    mc.r8 = r.r8;
    mc.r9 = r.r9;
    mc.r10 = r.r10;
    mc.r11 = r.r11;
    mc.r12 = r.r12;
    mc.r13 = r.r13;
    mc.r14 = r.r14;
    mc.r15 = r.r15;
    mc.ip = r.pc;
    mc.sp = r.sp;
    mc.flags = r.flags;
    if (mc.fpstate) |fp| {
        @memcpy(fp[0..abi.fx_len], @volatileCast(&ctl.fx));
        // Reserved MXCSR bits would make rt_sigreturn fail.
        const mxcsr = std.mem.readInt(u32, fp[24..28], .little);
        std.mem.writeInt(u32, fp[24..28], mxcsr & 0xffff, .little);
        if (std.mem.readInt(u32, fp[464..468], .little) == FP_XSTATE_MAGIC1) {
            const n = xsLen(fp);
            if (n > 0 and ctl.xlen == n) {
                const xs = @volatileCast(&ctl.xs);
                const bv = std.mem.readInt(u64, xs[0..8], .little);
                // The header's reserved bytes must be zero, and its
                // features the frame's, or rt_sigreturn fails.
                @memset(fp[520..576], 0);
                const feat = std.mem.readInt(u64, fp[472..480], .little);
                std.mem.writeInt(u64, fp[512..520], bv & feat, .little);
                if (bv & ~@as(u64, 3) != 0) @memcpy(fp[576..][0 .. n - 64], xs[64..n]);
            }
            // x87 and SSE come from the image, not their initial state.
            const bv = std.mem.readInt(u64, fp[512..520], .little);
            std.mem.writeInt(u64, fp[512..520], bv | 3, .little);
        }
    }
    if (ctl.fs_base != fs_bases[k]) {
        fs_bases[k] = ctl.fs_base;
        setFs(fs_bases[k]);
    }
    if (ctl.gs_base != gs_bases[k]) {
        gs_bases[k] = ctl.gs_base;
        setGs(gs_bases[k]);
    }
}

/// How many bytes of the frame's XSAVE state past the FXSAVE image fit
/// in `Ctl.xs`: none without the XSAVE marker, or if it's bigger than
/// `xs` holds (AMX's tiles), so that state then stays with the thread.
fn xsLen(fp: [*]u8) u32 {
    if (std.mem.readInt(u32, fp[464..468], .little) != FP_XSTATE_MAGIC1) return 0;
    const size = std.mem.readInt(u32, fp[480..484], .little);
    if (size < 576 or size - 512 > abi.xs_max) return 0;
    return size - 512;
}

fn handler(sig: i32, info: *const Siginfo, ucp: *anyopaque) callconv(.c) void {
    // The thread, from the signal stack this frame is on.
    const k = (@intFromPtr(ucp) - @intFromPtr(&alt_stacks)) / alt_size;
    if (k >= abi.max_threads) die(19);
    const ctl = &ctls[k];
    if (starting[k]) {
        starting[k] = false;
        exited(ctl, .ready);
    } else {
        const why: abi.Why = switch (sig) {
            31 => .syscall,
            23 => blk: {
                // A kick h9 has since taken back, or one meant for an
                // earlier run: carry on.
                if (@atomicRmw(u32, @volatileCast(&ctl.kick), .Xchg, 0, .seq_cst) == 0) return;
                break :blk .interrupted;
            },
            else => .trap,
        };
        if (is_arm) {
            a64.save(ctl, sig, info, @ptrCast(@alignCast(ucp)));
        } else {
            const mc = &@as(*Ucontext, @ptrCast(@alignCast(ucp))).mc;
            saveRegs(ctl, k, mc);
            ctl.signo = @intCast(sig);
            ctl.trapno = mc.trapno;
            ctl.err = mc.err;
            ctl.addr = if (sig == 11 or sig == 7) info.addr else mc.ip;
        }
        exited(ctl, why);
    }
    while (true) {
        const s = waitHost(ctl);
        doOps(ctl);
        if (s == @intFromEnum(abi.State.ops)) {
            exited(ctl, .ops_done);
            continue;
        }
        break;
    }
    if (is_arm) {
        a64.load(ctl, @ptrCast(@alignCast(ucp)));
    } else {
        loadRegs(ctl, k, &@as(*Ucontext, @ptrCast(@alignCast(ucp))).mc);
    }
    store(&ctl.state, @intFromEnum(abi.State.guest));
}

/// arm64's signal frame (arch/arm64/include/uapi/asm/sigcontext.h and
/// ucontext.h), and how the handler reads and writes it.
const a64 = struct {
    const Sigcontext = extern struct {
        fault_address: u64,
        regs: [31]u64,
        sp: u64,
        pc: u64,
        pstate: u64,
        /// Records, each a header (magic, size) and its body, up to one
        /// with magic 0; an EXTRA record points at more past the frame.
        reserved: [4096]u8 align(16),
    };

    const Uctx = extern struct {
        flags: u64,
        link: usize,
        ss_sp: usize,
        ss_flags: i32,
        _pad: i32,
        ss_size: u64,
        sigmask: u64,
        _unused: [120]u8,
        mc: Sigcontext align(16),
    };

    comptime {
        if (is_arm and @offsetOf(Uctx, "mc") != 176) @compileError("ucontext layout");
    }

    const FPSIMD_MAGIC = 0x4650_8001;
    const ESR_MAGIC = 0x4553_5201;
    const SVE_MAGIC = 0x5356_4501;
    const EXTRA_MAGIC = 0x4558_5401;

    const NZCV: u64 = 0xf << 28;
    const IL: u64 = 1 << 25;
    const EC_UNKNOWN = 0x00;
    const EC_PC_ALIGN = 0x22;
    const EC_DABT_LOWER = 0x24;
    const EC_FP_EXC64 = 0x2c;
    const EC_BRK64 = 0x3c;

    /// The record with `magic`, in the frame or past it.
    fn record(mc: *Sigcontext, magic: u32) ?[*]u8 {
        var base: [*]u8 = &mc.reserved;
        var len: usize = mc.reserved.len;
        var off: usize = 0;
        while (off + 8 <= len) {
            const p = base + off;
            const m = std.mem.readInt(u32, p[0..4], .little);
            const size = std.mem.readInt(u32, p[4..8], .little);
            if (m == 0 or size < 8 or size > len - off) return null;
            if (m == magic) return p;
            if (m == EXTRA_MAGIC and size >= 24) {
                // The rest of the records: one EXTRA, then the end.
                const datap = std.mem.readInt(u64, p[8..16], .little);
                const n = std.mem.readInt(u32, p[16..20], .little);
                base = @ptrFromInt(datap);
                len = n;
                off = 0;
                continue;
            }
            off += size;
        }
        return null;
    }

    /// The exception's syndrome: the frame's ESR record for the signals
    /// whose frames carry a fresh one (an abort, an alignment fault, a
    /// trapped system instruction), and otherwise one made from the
    /// signal: the record keeps the last fault's ESR, so a BRK's SIGTRAP
    /// could carry a stale one.
    fn esr(mc: *Sigcontext, sig: i32, info: *const Siginfo) u64 {
        if (sig == 11 or sig == 7 or sig == 4) if (record(mc, ESR_MAGIC)) |p| {
            const e = std.mem.readInt(u64, p[8..16], .little);
            if (e != 0) return e;
        };
        return switch (sig) {
            5 => EC_BRK64 << 26 | IL,
            8 => EC_FP_EXC64 << 26 | IL,
            4 => EC_UNKNOWN << 26 | IL,
            // BUS_ADRALN at the PC, or an alignment fault on data.
            7 => if (info.addr == mc.pc) EC_PC_ALIGN << 26 | IL else EC_DABT_LOWER << 26 | IL | 0x21,
            // A translation fault on a read.
            else => EC_DABT_LOWER << 26 | IL | 0x07,
        };
    }

    fn save(ctl: *volatile abi.Ctl, sig: i32, info: *const Siginfo, uc: *Uctx) void {
        const mc = &uc.mc;
        const r = &ctl.regs;
        for (0..31) |i| r.r[i] = mc.regs[i];
        r.sp = mc.sp;
        r.pc = mc.pc;
        // The syscall's own address (si_call_addr, the PC after the SVC):
        // the frame's is 4 back if the guest's x0 happened to be
        // -ERESTARTNOINTR, as the kernel takes x0 for the result of an
        // interrupted syscall and rewinds to restart it. A guest's x0 of
        // -ERESTARTSYS, -ERESTARTNOHAND or -ERESTART_RESTARTBLOCK comes
        // back -EINTR, as the same code thinks the syscall was
        // interrupted; that can't be told from a guest's -EINTR.
        if (sig == 31) r.pc = info.addr;
        r.pstate = mc.pstate;
        if (record(mc, FPSIMD_MAGIC)) |p| {
            ctl.fpsr = std.mem.readInt(u32, p[8..12], .little);
            ctl.fpcr = std.mem.readInt(u32, p[12..16], .little);
            @memcpy(std.mem.sliceAsBytes(@volatileCast(&ctl.v)), p[16..][0 .. 32 * 16]);
        }
        ctl.tls = asm volatile ("mrs %[r], tpidr_el0"
            : [r] "=r" (-> u64),
        );
        ctl.signo = @intCast(sig);
        if (sig != 31 and sig != 23) {
            ctl.trapno = esr(mc, sig, info);
            ctl.err = @bitCast(@as(i64, info.code));
            ctl.addr = if (sig == 11 or sig == 7) info.addr else mc.pc;
        }
    }

    fn load(ctl: *volatile abi.Ctl, uc: *Uctx) void {
        const mc = &uc.mc;
        const r = &ctl.regs;
        for (0..31) |i| mc.regs[i] = r.r[i];
        mc.sp = r.sp;
        mc.pc = r.pc;
        // Only the flags: the kernel refuses a frame whose PSTATE isn't
        // EL0's, and keeps the rest (SSBS, BTYPE) as they were.
        mc.pstate = (mc.pstate & ~NZCV) | (r.pstate & NZCV);
        if (record(mc, FPSIMD_MAGIC)) |p| {
            std.mem.writeInt(u32, p[8..12], ctl.fpsr, .little);
            std.mem.writeInt(u32, p[12..16], ctl.fpcr, .little);
            @memcpy(p[16..][0 .. 32 * 16], std.mem.sliceAsBytes(@volatileCast(&ctl.v)));
        }
        // A thread that has used SVE has its Z registers in the frame,
        // and the kernel restores the V registers from their low halves,
        // not from the FPSIMD record. The rest of each Z register, and the
        // predicates, stay with the stub thread (h9 doesn't advertise SVE).
        if (record(mc, SVE_MAGIC)) |p| {
            const size = std.mem.readInt(u32, p[4..8], .little);
            const vl: usize = std.mem.readInt(u16, p[8..10], .little);
            if (size > 16 and vl >= 16 and 16 + 32 * vl <= size) {
                const v = std.mem.sliceAsBytes(@volatileCast(&ctl.v));
                for (0..32) |i| @memcpy(p[16 + i * vl ..][0..16], v[i * 16 ..][0..16]);
            }
        }
        asm volatile ("msr tpidr_el0, %[v]"
            :
            : [v] "r" (ctl.tls),
        );
    }
};

pub const panic = std.debug.no_panic;
