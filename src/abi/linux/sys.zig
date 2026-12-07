//! The Linux syscall table (design/epoch-0/linux-personality.md, "Syscalls"),
//! served by drawterm's kern on the calling process's own thread, as
//! src/abi/plan9/syscall.zig serves 9front's.
//!
//! Every entry is served (translated onto the kernel), stubbed (a fixed
//! answer that's right for h9) or absent (-ENOSYS, and a line under
//! --trace), so ENOSYS always means "not known to h9". Results are Linux's:
//! a value, or -errno. Arguments the ABI types as `int` are narrowed to 32
//! bits on entry.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("../../engine.zig");
const kern = @import("../../kern.zig");
const vclock = @import("vclock.zig");
const mm = @import("mm.zig");
const nr = @import("nr.zig");
const kc = @import("kc.zig");
pub const cputime = @import("cputime.zig");
const locks = @import("locks.zig");
const shmfile = @import("shmfile.zig");
const pagecache = @import("pagecache.zig");
const sysvshm = @import("sysvshm.zig");
const itimer = @import("itimer.zig");
const attr = @import("../../dotl/attr.zig");
const sig = @import("signal.zig");
const netlink = @import("netlink.zig");

const E = attr.E;
const Sys = nr.Sys;
const page = engine.page_size;

/// What the process model does after a call.
pub const Outcome = union(enum) {
    /// Return this to the guest.
    ret: u64,
    /// The process exits with this status (an `exits` string).
    exits: []const u8,
    /// fork, vfork or clone.
    clone: Clone,
    /// execve. The strings belong to the process's allocator.
    exec: Exec,
    /// rt_sigreturn: the process model restores the frame.
    sigreturn,
};

pub const Clone = struct {
    flags: u64,
    /// The child's stack, or 0 to keep the caller's.
    stack: u64 = 0,
    ptid: u64 = 0,
    ctid: u64 = 0,
    tls: u64 = 0,
};

pub const CLONE_VM = 0x100;
pub const CLONE_FS = 0x200;
pub const CLONE_FILES = 0x400;
pub const CLONE_SIGHAND = 0x800;
pub const CLONE_VFORK = 0x4000;
pub const CLONE_PARENT = 0x8000;
pub const CLONE_THREAD = 0x10000;
pub const CLONE_SETTLS = 0x80000;
pub const CLONE_PARENT_SETTID = 0x100000;
pub const CLONE_CHILD_CLEARTID = 0x200000;
pub const CLONE_CHILD_SETTID = 0x1000000;
const CLONE_NEW_ANY: u64 = 0x7e020000; // NEWNS|NEWCGROUP|NEWUTS|NEWIPC|NEWUSER|NEWPID|NEWNET (and NEWTIME is 0x80)

pub const Exec = struct {
    path: [:0]u8,
    argv: [][:0]u8,
    envp: [][:0]u8,

    pub fn deinit(e: Exec, gpa: std.mem.Allocator) void {
        gpa.free(e.path);
        for (e.argv) |a| gpa.free(a);
        gpa.free(e.argv);
        for (e.envp) |a| gpa.free(a);
        gpa.free(e.envp);
    }
};

pub const ThreadKill = struct { tgid: u32 = 0 };

/// What the process model provides to calls that reach other processes.
pub const Host = struct {
    ctx: *anyopaque,
    /// Posts signal `signo` (0 only checks) to pid > 0, to the process
    /// group -pid for pid < -1, to the caller's group for 0, or to every
    /// process for -1. With `thread`, pid is a thread's tid and the signal
    /// is that thread's alone (tgkill), in thread group `thread.tgid` if
    /// it isn't 0. Returns 0 or -errno.
    kill: *const fn (ctx: *anyopaque, from: *Process, pid: i64, signo: u8, thread: ?ThreadKill) i64,
    /// The process group of pid, or null if there's no such process.
    pgidOf: *const fn (ctx: *anyopaque, pid: u32) ?u32,
    /// prlimit on another process: `Process.limit` on pid's, or -ESRCH.
    prlimitOf: *const fn (ctx: *anyopaque, pid: u32, res: u32, new: ?[2]u64, old: *[2]u64) i64,
    /// Connects window console `key`, which the caller has open as
    /// `path` (its fd2path), to a pty pair through the console's bridge
    /// (design/linux-window-tty.md), making the bridge if there's none.
    /// Returns the pair's number, or -errno.
    bridge: ?*const fn (ctx: *anyopaque, from: *Process, key: ConsKey, path: []const u8) i64 = null,
};

/// A window console's identity (design/linux-window-tty.md): its
/// channel's device, device instance (a mount's, for 'M'), and qid path.
pub const ConsKey = struct {
    dc: u21,
    dev: u64,
    qpath: u64,

    pub fn of(info: kc.FdInfo) ConsKey {
        return .{ .dc = info.dc, .dev = info.dev, .qpath = info.qpath };
    }

    pub fn eql(a: ConsKey, b: ConsKey) bool {
        return a.dc == b.dc and a.dev == b.dev and a.qpath == b.qpath;
    }
};

/// A process's user and group ids. h9 has no users: they change what the
/// id calls and `stat` report, and nothing else. A program that drops
/// root (`su`, PostgreSQL's checks) sees itself as that user, and every
/// file as its own, so its ownership checks pass; access is still the
/// namespace's and the sandbox's.
pub const Cred = struct {
    uid: [3]u32 = .{ 0, 0, 0 },
    gid: [3]u32 = .{ 0, 0, 0 },
    groups: [32]u32 = undefined,
    ngroups: u8 = 0,

    /// What an unprivileged process may set an id to: one of its own.
    fn mayBe(ids: [3]u32, want: u32) bool {
        return want == ids[0] or want == ids[1] or want == ids[2];
    }

    fn root(c: *const Cred) bool {
        return c.uid[1] == 0;
    }

    /// setresuid/setresgid: -1 keeps an id.
    fn setRes(c: *Cred, ids: *[3]u32, r: i64, e: i64, s: i64) i64 {
        const want = [3]i64{ r, e, s };
        for (want) |w| if (w != -1 and (w < 0 or w > std.math.maxInt(u32) or (!c.root() and !mayBe(ids.*, @intCast(w))))) return -E.PERM;
        for (want, 0..) |w, i| if (w != -1) {
            ids[i] = @intCast(w);
        };
        return 0;
    }

    /// setuid/setgid: root sets all three, others only the effective id.
    fn setOne(c: *Cred, ids: *[3]u32, v: i64) i64 {
        if (v < 0 or v > std.math.maxInt(u32)) return -E.INVAL;
        const id: u32 = @intCast(v);
        if (c.root()) {
            ids.* = .{ id, id, id };
            return 0;
        }
        if (!mayBe(ids.*, id)) return -E.PERM;
        ids[1] = id;
        return 0;
    }

    /// setreuid/setregid: the saved id follows a changed real id, or an
    /// effective id set to something other than the real one.
    fn setRe(c: *Cred, ids: *[3]u32, r: i64, e: i64) i64 {
        const old = ids.*;
        if (r != -1 and (r < 0 or r > std.math.maxInt(u32) or (!c.root() and r != old[0] and r != old[1]))) return -E.PERM;
        if (e != -1 and (e < 0 or e > std.math.maxInt(u32) or (!c.root() and !mayBe(old, @intCast(e))))) return -E.PERM;
        if (r != -1) ids[0] = @intCast(r);
        if (e != -1) ids[1] = @intCast(e);
        if (r != -1 or (e != -1 and ids[1] != old[0])) ids[2] = ids[1];
        return 0;
    }
};

pub const FdFlags = packed struct(u8) {
    append: bool = false,
    nonblock: bool = false,
    /// Opened with O_PATH.
    path: bool = false,
    /// Opened with O_DSYNC: each write syncs the file before it returns.
    dsync: bool = false,
    /// Opened with O_SYNC, which Linux spells O_DSYNC plus __O_SYNC.
    sync: bool = false,
    /// A directory opened without O_DIRECTORY: read is EISDIR.
    dir: bool = false,
    _: u2 = 0,
};

/// Directory entries read but not yet returned by getdents64.
const DirBuf = struct {
    buf: [8192]u8 = undefined,
    len: usize = 0,
    off: usize = 0,
    eof: bool = false,
    /// Hashes of the names returned so far: a union directory lists a
    /// name once for each of its members, and Linux lists it once.
    seen: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Held while a getdents64 or lseek uses the buffer: threads sharing
    /// the fd take turns, as Linux serializes them on the file's position.
    mu: std.atomic.Mutex = .unlocked,
    /// The group's table's reference, and one for each call using the
    /// buffer, so a close on another thread doesn't free it under one.
    /// Under the group's lock.
    refs: u32 = 1,

    fn lock(b: *DirBuf) void {
        while (!b.mu.tryLock()) std.atomic.spinLoopHint();
    }
};

fn freeDirBuf(gpa: std.mem.Allocator, b: *DirBuf) void {
    b.seen.deinit(gpa);
    gpa.destroy(b);
}

/// Drops a reference to b, freeing it with the last. Under the group's lock.
fn unrefDirBuf(gpa: std.mem.Allocator, b: *DirBuf) void {
    b.refs -= 1;
    if (b.refs == 0) freeDirBuf(gpa, b);
}

/// A reaped child: its pid, wait status, and CPU time in ms, which
/// counts its own reaped children.
const WaitRec = struct { pid: u32, status: u32, user_ms: u64 = 0, sys_ms: u64 = 0 };

/// What the threads of one process share (design/epoch-0/linux-threads.md):
/// per-fd state, sockets and epoll interest lists, and its members, for
/// signal actions, exit_group and execve. A process without threads is a
/// group of one. Each member holds a reference.
pub const Group = struct {
    gpa: std.mem.Allocator,
    refs: std.atomic.Value(u32) = .init(1),
    /// Guards everything below. Held only briefly, never across a wait.
    lock: std.atomic.Mutex = .unlocked,
    /// The leader's pid, which getpid returns.
    tgid: u32,
    members: std.ArrayList(*Process) = .empty,
    fdflags: std.AutoHashMapUnmanaged(i32, FdFlags) = .empty,
    dirbufs: std.AutoHashMapUnmanaged(i32, *DirBuf) = .empty,
    /// Sockets by conversation, and epoll interest lists by the #ε
    /// instance's qid (design/epoch-0/linux-net.md).
    /// Each on the heap, so a pointer to one stays good while other
    /// threads add more.
    socks: std.AutoHashMapUnmanaged(u32, *Sock) = .empty,
    epolls: std.AutoHashMapUnmanaged(u64, *Epoll) = .empty,
    /// signalfds by the #ε instance's qid (`signalfd`).
    sigfds: std.AutoHashMapUnmanaged(u64, SigFd) = .empty,
    /// Named AF_UNIX sockets by their pipe end's qid (`unixOf`).
    usocks: std.AutoHashMapUnmanaged(u64, *USock) = .empty,
    /// pread64's read-ahead, by fd (`cachedRead`).
    rcaches: std.AutoHashMapUnmanaged(i32, *ReadCache) = .empty,
    /// How the group ends, once exit_group or a fatal signal has said:
    /// every thread dies, and the leader exits with this status.
    end: ?End = null,
    end_buf: [kern.ERRMAX]u8 = undefined,
    /// Set by a thread's execve while the others are killed: their deaths
    /// don't end the group. The tid of the thread doing it, or 0.
    execing: u32 = 0,
    /// A thread's execve for the leader to run (the process model's).
    exec_req: ?*anyopaque = null,
    /// The CPU time of the members that have ended, and of the children
    /// reaped (getrusage's RUSAGE_SELF and RUSAGE_CHILDREN).
    cpu_ended: cputime.Times = .{},
    cpu_children: cputime.Times = .{},
    /// The working directory a member last changed to, as a clone
    /// (kc.dotGet), and how many times one has. Linux's threads share it
    /// (CLONE_FS) and h9's are processes with their own, so each member
    /// takes it at its next call when its own `dot_gen` is behind
    /// (`syncDot`): Erlang's file server changes directory in one thread
    /// and Mix compiles relative paths in another.
    dot: ?*anyopaque = null,
    dot_gen: std.atomic.Value(u32) = .init(0),
    /// Resource limits setrlimit or prlimit set, by resource; the rest
    /// are `rlimit`'s defaults. Inherited by fork and kept by execve.
    rlims: [nrlim]?[2]u64 = @splat(null),

    pub const End = struct { msg: []const u8, killed: bool };

    pub fn lockSpin(g: *Group) void {
        while (!g.lock.tryLock()) std.atomic.spinLoopHint();
    }

    fn destroy(g: *Group) void {
        if (g.dot) |d| kc.chanPut(d);
        var it = g.dirbufs.valueIterator();
        while (it.next()) |b| freeDirBuf(g.gpa, b.*);
        g.dirbufs.deinit(g.gpa);
        g.fdflags.deinit(g.gpa);
        var si = g.socks.valueIterator();
        while (si.next()) |so| g.gpa.destroy(so.*);
        g.socks.deinit(g.gpa);
        var ei = g.epolls.valueIterator();
        while (ei.next()) |e| {
            e.*.entries.deinit(g.gpa);
            g.gpa.destroy(e.*);
        }
        g.epolls.deinit(g.gpa);
        g.sigfds.deinit(g.gpa);
        var ui = g.usocks.valueIterator();
        while (ui.next()) |u| g.gpa.destroy(u.*);
        g.usocks.deinit(g.gpa);
        var ri = g.rcaches.valueIterator();
        while (ri.next()) |c| g.gpa.destroy(c.*);
        g.rcaches.deinit(g.gpa);
        g.members.deinit(g.gpa);
        g.gpa.destroy(g);
    }

    /// Removes `p` from the members and drops its reference.
    fn leave(g: *Group, p: *Process) void {
        g.lockSpin();
        for (g.members.items, 0..) |q, i| if (q == p) {
            _ = g.members.orderedRemove(i);
            break;
        };
        g.lock.unlock();
        if (g.refs.fetchSub(1, .acq_rel) == 1) g.destroy();
    }

    /// The members' count.
    pub fn count(g: *Group) usize {
        g.lockSpin();
        defer g.lock.unlock();
        return g.members.items.len;
    }

    /// Starts an execve by thread `tid`, unless another is under way or
    /// the group is ending.
    pub fn beginExec(g: *Group, tid: u32) bool {
        g.lockSpin();
        defer g.lock.unlock();
        if (g.execing != 0 or g.end != null) return false;
        g.execing = tid;
        return true;
    }

    pub fn endExec(g: *Group) void {
        g.lockSpin();
        defer g.lock.unlock();
        g.execing = 0;
    }

    /// Sets how the group ends, unless it's already set or an execve is
    /// killing the other threads. Returns whether this call set it.
    pub fn setEnd(g: *Group, msg: []const u8, killed: bool) bool {
        g.lockSpin();
        defer g.lock.unlock();
        if (g.end != null or g.execing != 0) return false;
        const n = @min(msg.len, g.end_buf.len);
        @memcpy(g.end_buf[0..n], msg[0..n]);
        g.end = .{ .msg = g.end_buf[0..n], .killed = killed };
        return true;
    }

    /// Whether the group is ending (exit_group or a fatal signal).
    pub fn ending(g: *Group) bool {
        g.lockSpin();
        defer g.lock.unlock();
        return g.end != null;
    }

    /// The members' tids other than `self`, into `buf`.
    pub fn others(g: *Group, self: u32, buf: []u32) []u32 {
        g.lockSpin();
        defer g.lock.unlock();
        var n: usize = 0;
        for (g.members.items) |q| {
            if (q.pid == self or n == buf.len) continue;
            buf[n] = q.pid;
            n += 1;
        }
        return buf[0..n];
    }

    /// Sets conversation conv's socket state. Called with the lock held.
    fn putSock(g: *Group, conv: u32, v: Sock) std.mem.Allocator.Error!void {
        const gop = try g.socks.getOrPut(g.gpa, conv);
        if (!gop.found_existing) {
            gop.value_ptr.* = g.gpa.create(Sock) catch |e| {
                _ = g.socks.remove(conv);
                return e;
            };
        }
        gop.value_ptr.*.* = v;
    }

    /// Sets a signal's action in every member (CLONE_SIGHAND).
    fn setAction(g: *Group, signo: u32, a: sig.Action) void {
        g.lockSpin();
        defer g.lock.unlock();
        for (g.members.items) |q| q.sig.actions[signo] = a;
    }

    /// A member other than `self` that doesn't block signo, if any.
    pub fn unblocked(g: *Group, self: u32, signo: u32) ?u32 {
        g.lockSpin();
        defer g.lock.unlock();
        for (g.members.items) |q| {
            if (q.pid != self and load64(&q.sig.mask) & sig.bit(signo) == 0) return q.pid;
        }
        return null;
    }
};

pub const Process = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arch: engine.Arch,
    pid: u32,
    mm: *mm.Mm,
    host: Host,
    sig: sig.State = .{},
    /// set_tid_address and CLONE_CHILD_CLEARTID: zeroed at exit.
    clear_tid: u64 = 0,
    pgid: u32,
    sid: u32,
    umask: u32 = 0o022,
    /// The ids the process reports and may change (`Cred`).
    cred: Cred = .{},
    /// The thread group: what the process's threads share. Set by
    /// `newGroup`, `forkChild` and `threadChild`.
    g: *Group = undefined,
    /// The group's `dot_gen` this thread's working directory is from.
    dot_gen: u32 = 0,
    /// set_robust_list's head, walked at thread exit.
    robust_list: u64 = 0,
    /// Set by exit (not exit_group): only this thread ends.
    thread_exit: bool = false,
    /// prctl's PR_SET_KEEPCAPS, the thread's own; execve clears it.
    keepcaps: bool = false,

    /// Exits reaped by await that a wait4 for another pid passed over.
    waits: std.ArrayList(WaitRec) = .empty,
    /// The host thread's CPU time when this thread started running on it.
    cpu0: cputime.Times = .{},
    /// The guest-visible CPU features (engine.Engine.hwcaps).
    hwcap: u64 = 0,
    hwcap2: u64 = 0,
    /// The vDSO's address, or 0.
    vdso: u64 = 0,
    ncpu: u32 = 1,
    mem_limit: u64 = 0,
    /// Whether the console is a terminal (isatty): the host's stdin and
    /// stdout both are.
    console_tty: bool = true,
    /// Made a session leader by setsid: its first open of a pty slave
    /// without O_NOCTTY makes that its controlling terminal, as on Linux.
    /// The machine's first process leads a session too, but the console
    /// is its terminal (design/epoch-0/linux-pty.md).
    new_session: bool = false,
    /// The resize notes this thread has consumed, counted against its
    /// window's `/env/WINCH` (design/linux-window-tty.md, "Resizes and
    /// notes"). Each thread gets each of the group's notes once, so each
    /// counts its own.
    winch_seen: u32 = 0,
    /// The exe's guest path, for /proc/self/exe.
    exe: [256]u8 = undefined,
    exe_len: usize = 0,
    trace: ?*std.Io.Writer = null,
    trace_lock: ?*std.atomic.Mutex = null,
    /// recvmsg's SCM_RIGHTS: set while it reads, and the fds the read took.
    scm_want: bool = false,
    scm_got: ?ScmBatch = null,
    /// Set when the last call returned -EINTR, with what restarts it.
    restart: ?Restart = null,
    /// The current call's timespecs are 32-bit: i386's calls other than
    /// the *_time64 ones (design/epoch-0/linux-i386.md).
    time32: bool = false,
    name_buf: [4096]u8 = undefined,
    name2_buf: [4096]u8 = undefined,
    msg: [kern.ERRMAX + 32]u8 = undefined,

    pub const Restart = struct { pc: u64, arg0: u64, nr: u64, always_eintr: bool = false };

    pub fn deinit(p: *Process) void {
        p.waits.deinit(p.gpa);
        p.g.leave(p);
    }

    /// Makes the process the only member of a new thread group.
    pub fn newGroup(p: *Process) std.mem.Allocator.Error!void {
        const g = try p.gpa.create(Group);
        g.* = .{ .gpa = p.gpa, .tgid = p.pid };
        g.members.append(p.gpa, p) catch |e| {
            p.gpa.destroy(g);
            return e;
        };
        p.g = g;
    }

    /// The thread group's leader: getpid's answer.
    pub fn tgid(p: *const Process) u32 {
        return p.g.tgid;
    }

    /// Records the working directory the calling thread just changed to
    /// as the group's, for the other members' next calls.
    fn shareDot(p: *Process) void {
        const g = p.g;
        // Alone, it has no one to share with; a thread it makes later
        // starts in its directory.
        if (@atomicLoad(usize, &g.members.items.len, .monotonic) <= 1) return;
        const d = kc.dotGet() orelse return;
        g.lockSpin();
        const old = g.dot;
        g.dot = d;
        p.dot_gen = g.dot_gen.load(.monotonic) +% 1;
        g.dot_gen.store(p.dot_gen, .release);
        g.lock.unlock();
        if (old) |o| kc.chanPut(o);
    }

    /// Takes the group's working directory if another member changed it
    /// since this thread last did or took it.
    fn syncDot(p: *Process) void {
        const g = p.g;
        if (g.dot_gen.load(.acquire) == p.dot_gen) return;
        g.lockSpin();
        const gen = g.dot_gen.load(.monotonic);
        const d = g.dot;
        if (d) |x| kc.chanRef(x);
        g.lock.unlock();
        p.dot_gen = gen;
        const x = d orelse return;
        defer kc.chanPut(x);
        kc.setDot(x) catch {};
    }

    /// getrlimit and setrlimit in one: puts resource res's limits in
    /// `old`, then sets them to `new` if it isn't null. Returns 0 or
    /// -errno. Every process is root, so a hard limit may go up.
    pub fn limit(p: *Process, res: u32, new: ?[2]u64, old: *[2]u64) i64 {
        old.* = rlimit(p, res) orelse return -E.INVAL;
        if (new) |l| {
            if (res >= nrlim or l[0] > l[1]) return -E.INVAL;
            p.g.lockSpin();
            p.g.rlims[res] = l;
            p.g.lock.unlock();
        }
        return 0;
    }

    pub fn isLeader(p: *const Process) bool {
        return p.pid == p.g.tgid;
    }

    /// The state a new thread starts with (design/epoch-0/linux-threads.md):
    /// the same memory and thread group, the creator's signal actions and
    /// mask, nothing pending.
    pub fn threadChild(p: *Process, tid: u32) Process {
        var c = p.baseCopy(tid, p.mm.get());
        c.sig = p.sig.forkCopy();
        c.sig.altstack = .{};
        @memcpy(c.exe[0..p.exe_len], p.exe[0..p.exe_len]);
        c.exe_len = p.exe_len;
        _ = p.g.refs.fetchAdd(1, .acq_rel);
        c.g = p.g;
        // The kernel's fork gave it the creator's directory.
        c.dot_gen = p.dot_gen;
        return c;
    }

    fn baseCopy(p: *Process, pid: u32, m: *mm.Mm) Process {
        return .{
            .gpa = p.gpa,
            .io = p.io,
            .arch = p.arch,
            .pid = pid,
            .mm = m,
            .host = p.host,
            .pgid = p.pgid,
            .sid = p.sid,
            .umask = p.umask,
            .cred = p.cred,
            .keepcaps = p.keepcaps,
            .hwcap = p.hwcap,
            .hwcap2 = p.hwcap2,
            .vdso = p.vdso,
            .ncpu = p.ncpu,
            .mem_limit = p.mem_limit,
            .console_tty = p.console_tty,
            .winch_seen = p.winch_seen,
            .trace = p.trace,
            .trace_lock = p.trace_lock,
        };
    }

    /// Adds a process made by `threadChild` or `forkChild`, at its final
    /// address, to its group's members. On failure it's as if `deinit`
    /// had been called.
    pub fn joinGroup(c: *Process) std.mem.Allocator.Error!void {
        const g = c.g;
        g.lockSpin();
        g.members.append(c.gpa, c) catch |e| {
            g.lock.unlock();
            c.waits.deinit(c.gpa);
            if (g.refs.fetchSub(1, .acq_rel) == 1) g.destroy();
            return e;
        };
        g.lock.unlock();
    }

    /// The state a fork child starts with: signal handlers, mask, flags
    /// and groups are inherited; pending signals and waits aren't.
    pub fn forkChild(p: *Process, pid: u32, m: *mm.Mm) std.mem.Allocator.Error!Process {
        var c = p.baseCopy(pid, m);
        c.sig = p.sig.forkCopy();
        @memcpy(c.exe[0..p.exe_len], p.exe[0..p.exe_len]);
        c.exe_len = p.exe_len;
        const g = try c.gpa.create(Group);
        g.* = .{ .gpa = c.gpa, .tgid = pid };
        errdefer g.destroy();
        const pg = p.g;
        pg.lockSpin();
        defer pg.lock.unlock();
        g.rlims = pg.rlims;
        var it = pg.fdflags.iterator();
        while (it.next()) |e| try g.fdflags.put(c.gpa, e.key_ptr.*, e.value_ptr.*);
        var si = pg.socks.iterator();
        while (si.next()) |e| try g.putSock(e.key_ptr.*, e.value_ptr.*.*);
        // The child's interest lists start as copies; Linux shares them.
        var ei = pg.epolls.iterator();
        while (ei.next()) |e| {
            const ep = try c.gpa.create(Epoll);
            ep.* = .{ .entries = e.value_ptr.*.entries.clone(c.gpa) catch |err| {
                c.gpa.destroy(ep);
                return err;
            } };
            g.epolls.put(c.gpa, e.key_ptr.*, ep) catch |err| {
                ep.entries.deinit(c.gpa);
                c.gpa.destroy(ep);
                return err;
            };
        }
        var ufi = pg.usocks.iterator();
        while (ufi.next()) |e| {
            const u = try c.gpa.create(USock);
            u.* = e.value_ptr.*.*;
            g.usocks.put(c.gpa, e.key_ptr.*, u) catch |err| {
                c.gpa.destroy(u);
                return err;
            };
        }
        var sfi = pg.sigfds.iterator();
        while (sfi.next()) |e| try g.sigfds.put(c.gpa, e.key_ptr.*, .{ .fd = e.value_ptr.fd, .mask = e.value_ptr.mask });
        c.g = g;
        return c;
    }

    /// set_robust_list's list: struct robust_list_head is the first
    /// entry's address, the lock word's offset from an entry, and the
    /// entry being taken or released, if any.
    fn walkRobust(p: *Process) Err!void {
        const head = p.robust_list;
        const w = p.longSize();
        const off: i64 = try p.readLong(head + w);
        const pending = try p.readPtr(head + 2 * w);
        var entry = try p.readPtr(head);
        var n: usize = 0;
        while (entry != head and entry != 0 and n < 2048) : (n += 1) {
            // The next one first: waking a waiter may free this one.
            const next = try p.readPtr(entry);
            if (entry != pending) p.robustDied(entry +% @as(u64, @bitCast(off)));
            entry = next;
        }
        if (pending != 0) p.robustDied(pending +% @as(u64, @bitCast(off)));
    }

    fn robustDied(p: *Process, va: u64) void {
        const word = futexWord(p, va) catch return;
        var cur = @atomicLoad(u32, word, .seq_cst);
        while (cur & FUTEX_TID_MASK == p.pid) {
            const new = (cur & FUTEX_WAITERS) | FUTEX_OWNER_DIED;
            cur = @cmpxchgWeak(u32, word, cur, new, .seq_cst, .seq_cst) orelse {
                if (cur & FUTEX_WAITERS != 0) _ = kc.futexWake(p.mm, va, 1, 0xffffffff, 0, 0, null);
                return;
            };
        }
    }

    pub fn setExe(p: *Process, path: []const u8) void {
        const n = @min(path.len, p.exe.len);
        @memcpy(p.exe[0..n], path[0..n]);
        p.exe_len = n;
    }

    /// Drops per-fd state at exec, just before the kernel closes the
    /// close-on-exec fds: what closing each of those releases (an flock
    /// whose description this was the last fd of, say, which a parent
    /// that closed its own fd while the child still shared it would
    /// otherwise never see go).
    pub fn execFds(p: *Process) void {
        var fdbuf: [1024]c_int = undefined;
        const fds = fdbuf[0..@min(fdbuf.len, kc.fds(&fdbuf))];
        var ncexec: usize = 0;
        for (fds) |fd| {
            const info = kc.fdInfo(fd) catch continue;
            if (!info.cexec) continue;
            releaseLocks(p, fd);
            unixClosed(p, fd);
            kc.rclose(fd);
            fds[ncexec] = fd;
            ncexec += 1;
        }
        const g = p.g;
        g.lockSpin();
        defer g.lock.unlock();
        var it = g.dirbufs.iterator();
        while (it.next()) |e| unrefDirBuf(p.gpa, e.value_ptr.*);
        g.dirbufs.clearRetainingCapacity();
        // The close-on-exec fds' flags go with them. They're still open
        // here, so the sweep below keeps them, and pipe2, socketpair, and
        // the rest set a new fd's flags only when they're asked to: a
        // parent's O_NONBLOCK on a close-on-exec fd (cargo's) became the
        // child's next fd of that number, and Rust's spawn read EAGAIN
        // from its blocking CLOEXEC socket ("the CLOEXEC pipe failed").
        for (fds[0..ncexec]) |fd| _ = g.fdflags.remove(fd);
        // Flags of fds that survive stay; closed ones are dropped as
        // their numbers are reused (see `fdClosed`).
        var dead: std.ArrayList(i32) = .empty;
        defer dead.deinit(p.gpa);
        var fi = g.fdflags.keyIterator();
        while (fi.next()) |fd| if (kc.fdInfo(fd.*)) |_| {} else |_| dead.append(p.gpa, fd.*) catch {};
        for (dead.items) |fd| _ = g.fdflags.remove(fd);
    }

    fn fdClosed(p: *Process, fd: i32) void {
        releaseLocks(p, fd);
        unixClosed(p, fd);
        kc.rclose(fd);
        const g = p.g;
        g.lockSpin();
        defer g.lock.unlock();
        _ = g.fdflags.remove(fd);
        if (g.dirbufs.fetchRemove(fd)) |e| unrefDirBuf(p.gpa, e.value);
    }

    fn lockTrace(p: *Process) void {
        if (p.trace_lock) |l| while (!l.tryLock()) std.atomic.spinLoopHint();
    }

    fn unlockTrace(p: *Process) void {
        if (p.trace_lock) |l| l.unlock();
    }

    pub fn traceLine(p: *Process, comptime fmt: []const u8, args: anytype) void {
        const w = p.trace orelse return;
        p.lockTrace();
        defer p.unlockTrace();
        w.print("{d} linux " ++ fmt ++ "\n", .{p.pid} ++ args) catch {};
        w.flush() catch {};
    }

    // Guest memory, through the VMA layer: each range is checked against
    // the VMAs and its pages allocated before the host touches it.

    pub fn readMem(p: *Process, va: u64, dst: []u8) Err!void {
        p.mm.copy(va, dst, false) catch return error.Fault;
    }

    pub fn writeMem(p: *Process, va: u64, src: []const u8) Err!void {
        // Mm.copy copies both ways from a mutable slice; it only reads it.
        p.mm.copy(va, @constCast(src), true) catch return error.Fault;
    }

    pub fn readU64(p: *Process, va: u64) Err!u64 {
        var b: [8]u8 = undefined;
        try p.readMem(va, &b);
        return std.mem.readInt(u64, &b, .little);
    }

    pub fn writeU64(p: *Process, va: u64, v: u64) Err!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try p.writeMem(va, &b);
    }

    pub fn writeU32(p: *Process, va: u64, v: u32) Err!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try p.writeMem(va, &b);
    }

    pub fn readU32(p: *Process, va: u64) Err!u32 {
        var b: [4]u8 = undefined;
        try p.readMem(va, &b);
        return std.mem.readInt(u32, &b, .little);
    }

    /// Whether the process's longs and pointers are 32-bit (i386).
    pub fn is32(p: *const Process) bool {
        return p.arch == .i386;
    }

    /// Bytes in a pointer or a long.
    pub fn longSize(p: *const Process) usize {
        return if (p.is32()) 4 else 8;
    }

    /// A pointer or unsigned long.
    pub fn readPtr(p: *Process, va: u64) Err!u64 {
        return if (p.is32()) @as(u64, try p.readU32(va)) else try p.readU64(va);
    }

    pub fn writePtr(p: *Process, va: u64, v: u64) Err!void {
        if (p.is32()) try p.writeU32(va, @truncate(v)) else try p.writeU64(va, v);
    }

    /// A signed long.
    pub fn readLong(p: *Process, va: u64) Err!i64 {
        return if (p.is32()) @as(i32, @bitCast(try p.readU32(va))) else @bitCast(try p.readU64(va));
    }

    /// The `i`th iovec of the array at `va`: {base, len}.
    pub fn iovec(p: *Process, va: u64, i: u64) Err![2]u64 {
        const w = p.longSize();
        return .{ try p.readPtr(va + 2 * w * i), try p.readPtr(va + 2 * w * i + w) };
    }

    /// The sum of the lengths of the `cnt` iovecs at `va`. As on Linux, a
    /// sum past SSIZE_MAX is EINVAL: the lengths are the guest's, and
    /// unchecked they'd overflow.
    pub fn iovTotal(p: *Process, va: u64, cnt: u64) Err!u64 {
        var total: u64 = 0;
        var i: u64 = 0;
        while (i < cnt) : (i += 1) {
            total = std.math.add(u64, total, (try p.iovec(va, i))[1]) catch return error.Invalid;
            if (total > std.math.maxInt(i64)) return error.Invalid;
        }
        return total;
    }

    /// A NUL-terminated string at `va`, into `buf`.
    pub fn string(p: *Process, va: u64, buf: []u8) Err![:0]u8 {
        if (va == 0) return error.Fault;
        var i: usize = 0;
        while (i < buf.len) {
            const va_at = va + i;
            const n = @min(page - va_at % page, buf.len - i);
            // Through `copy`, which reads the pages under the Mm's lock,
            // so another thread's write that copies them (a copy-on-write
            // chunk after fork) can't move them under the read.
            const s = buf[i..][0..n];
            p.mm.copy(va_at, s, false) catch return error.Fault;
            if (std.mem.indexOfScalar(u8, s, 0)) |z| return buf[0 .. i + z :0];
            i += n;
        }
        return error.NameTooLong;
    }

    fn stringAlloc(p: *Process, va: u64, max: usize) Err![:0]u8 {
        var tmp: [4096]u8 = undefined;
        if (p.string(va, tmp[0..@min(tmp.len, max)])) |s| {
            return p.gpa.dupeSentinel(u8, s, 0) catch error.NoMem;
        } else |e| if (e != error.NameTooLong or max <= tmp.len) return if (e == error.NameTooLong) error.TooBig else e;
        // A long one: read it into a buffer of the most it may be.
        const big = p.gpa.alloc(u8, max) catch return error.NoMem;
        defer p.gpa.free(big);
        const s = p.string(va, big) catch |e| return if (e == error.NameTooLong) error.TooBig else e;
        return p.gpa.dupeSentinel(u8, s, 0) catch error.NoMem;
    }
};

pub const Err = error{ Fault, NameTooLong, TooBig, NoMem, Invalid };

fn errnoOf(e: Err) i64 {
    return switch (e) {
        error.Fault => -E.FAULT,
        error.NameTooLong => -E.NAMETOOLONG,
        error.TooBig => -E.@"2BIG",
        error.NoMem => -E.NOMEM,
        error.Invalid => -E.INVAL,
    };
}

/// -errno for the kernel's last error.
/// A relaxed 64-bit atomic load; a plain one on the web host, whose wasm32
/// has no 64-bit atomics and runs everything on one thread.
pub fn load64(ptr: *const u64) u64 {
    return if (@import("builtin").os.tag == .wasi) ptr.* else @atomicLoad(u64, ptr, .monotonic);
}

pub fn kerr() i64 {
    return -@as(i64, attr.errno(kern.errstr()));
}

/// The registers of a call, by the architecture's convention.
const Call = struct {
    nr: u64,
    a: [6]u64,

    fn of(u: *const engine.Ureg) Call {
        return switch (u.*) {
            .arm64 => |r| .{ .nr = r.r[8], .a = r.r[0..6].* },
            .amd64 => |r| .{ .nr = r.ax, .a = .{ r.di, r.si, r.dx, r.r10, r.r8, r.r9 } },
            // int 0x80: the number in eax, arguments in ebx, ecx, edx, esi,
            // edi and ebp.
            .i386 => |r| .{ .nr = r.ax, .a = .{ r.bx, r.cx, r.dx, r.si, r.di, r.bp } },
        };
    }
    fn int(c: Call, i: usize) i32 {
        return @bitCast(@as(u32, @truncate(c.a[i])));
    }
    fn uint(c: Call, i: usize) u32 {
        return @truncate(c.a[i]);
    }
};

pub fn setReturn(u: *engine.Ureg, v: u64) void {
    switch (u.*) {
        .arm64 => |*r| r.r[0] = v,
        .amd64 => |*r| r.ax = v,
        .i386 => |*r| r.ax = @truncate(v),
    }
}

pub fn lookup(arch: engine.Arch, number: u64) ?Sys {
    return switch (arch) {
        .arm64 => nr.lookup(.arm64, number),
        .amd64 => nr.lookup(.amd64, number),
        .i386 => nr.lookup(.i386, number),
    };
}

pub fn dispatch(p: *Process, u: *const engine.Ureg) Outcome {
    // Programs that read the clock through the vDSO may make no clock
    // calls, so any call keeps its line fitted.
    vclock.tick();
    var c = Call.of(u);
    p.restart = null;
    p.syncDot();
    var s = lookup(p.arch, c.nr) orelse {
        p.traceLine("syscall {d} = -ENOSYS (unknown)", .{c.nr});
        return ret(-E.NOSYS);
    };
    var direct: ?Outcome = null;
    if (p.is32()) {
        p.time32 = true;
        direct = ia32.serve(p, &s, &c) catch |e| ret(errnoOf(e));
    }
    const out = direct orelse (serve(p, s, c, u) catch |e| ret(errnoOf(e)));
    switch (out) {
        .ret => |r| {
            const v: i64 = @bitCast(r);
            if (v == -E.INTR) p.restart = .{
                .pc = u.pc(),
                .arg0 = c.a[0],
                .nr = c.nr,
                .always_eintr = switch (s) {
                    // Linux's ERESTARTNOHAND calls: interrupted by a handler,
                    // they return EINTR even with SA_RESTART.
                    .pause, .rt_sigsuspend, .rt_sigtimedwait, .nanosleep, .clock_nanosleep, .poll, .ppoll, .select, .pselect6, .epoll_wait, .epoll_pwait => true,
                    else => false,
                },
            };
            if (p.trace != null) {
                // Four arguments, so statx's mask and a call's buffer show.
                // The error string only when it's the one the errno came
                // from: a call that fails without the kernel (mmap's
                // ENOMEM, mkdir's EEXIST) leaves an older call's there.
                if (v == -E.NOSYS) p.traceLine("{t}(0x{x}, 0x{x}, 0x{x}, 0x{x}) = -ENOSYS (absent)", .{ s, c.a[0], c.a[1], c.a[2], c.a[3] }) else if (v < 0 and v > -4096) {
                    const es = kern.errstr();
                    if (attr.errno(es) == -v) p.traceLine("{t}(0x{x}, 0x{x}, 0x{x}, 0x{x}) = -{d} '{s}'", .{ s, c.a[0], c.a[1], c.a[2], c.a[3], -v, es }) else p.traceLine("{t}(0x{x}, 0x{x}, 0x{x}, 0x{x}) = -{d}", .{ s, c.a[0], c.a[1], c.a[2], c.a[3], -v });
                } else p.traceLine("{t}(0x{x}, 0x{x}, 0x{x}, 0x{x}) = 0x{x}", .{ s, c.a[0], c.a[1], c.a[2], c.a[3], r });
            }
        },
        .exits => |m| p.traceLine("{t} \"{s}\"", .{ s, m }),
        else => p.traceLine("{t}(0x{x}, 0x{x}, 0x{x})", .{ s, c.a[0], c.a[1], c.a[2] }),
    }
    return out;
}

/// A guest's length rounded up to whole pages, or null if that wraps: a
/// length near 2^64 (munmap(addr, -1)) would overflow alignForward, and
/// an overflow aborts h9 in a safe build, with every machine it runs.
fn pageUp(len: u64) ?u64 {
    if (len > std.math.maxInt(u64) - (page - 1)) return null;
    return std.mem.alignForward(u64, len, page);
}

fn memCall(p: *Process, s: Sys, c: Call) Err!Outcome {
    switch (s) {
        .brk => return ret(@intCast(mm.setBrk(p.mm, c.a[0]))),
        .mmap => return ret(try mmap(p, c.a[0], c.a[1], c.uint(2), c.uint(3), c.int(4), c.a[5])),
        .munmap => {
            const a = c.a[0];
            if (a % page != 0 or c.a[1] == 0) return ret(-E.INVAL);
            const len = pageUp(c.a[1]) orelse return ret(-E.INVAL);
            if (a >= mm.layout(p.mm).user_top or len > mm.layout(p.mm).user_top - a) return ret(-E.INVAL);
            p.mm.unmap(a, a + len) catch return ret(-E.NOMEM);
            p.mm.padShared(a, a + len) catch return ret(-E.NOMEM);
            return ret(0);
        },
        .mprotect => {
            const a = c.a[0];
            if (a % page != 0) return ret(-E.INVAL);
            const len = pageUp(c.a[1]) orelse return ret(-E.NOMEM);
            if (len == 0) return ret(0);
            // Past the top, or wrapping: nothing is mapped there.
            if (a >= mm.layout(p.mm).user_top or len > mm.layout(p.mm).user_top - a) return ret(-E.NOMEM);
            p.mm.protect(a, a + len, mm.protFromLinux(c.a[2])) catch |e| return ret(if (e == error.BadAddress) -E.NOMEM else -E.NOMEM);
            return ret(0);
        },
        .madvise => {
            const MADV_DONTNEED = 4;
            const MADV_FREE = 8;
            const a = c.a[0];
            if (a % page != 0) return ret(-E.INVAL);
            // As a kernel before 4.5: callers fall back to MADV_DONTNEED,
            // and Redis skips its arm64 fork check, which reads page counts
            // from /proc/self/smaps that h9 doesn't have.
            if (c.uint(2) == MADV_FREE) return ret(-E.INVAL);
            if (c.uint(2) == MADV_DONTNEED) {
                const len = pageUp(c.a[1]) orelse return ret(-E.INVAL);
                if (len > std.math.maxInt(u64) - a) return ret(-E.INVAL);
                if (a + len > mm.layout(p.mm).user_top) return ret(-E.NOMEM);
                p.mm.discard(a, a + len) catch return ret(-E.NOMEM);
            }
            return ret(0);
        },
        .mremap => return ret(try mremap(p, c.a[0], c.a[1], c.a[2], c.uint(3), c.a[4])),
        .mincore => {
            // Every mapped page counts as resident: h9 doesn't page out.
            const a = c.a[0];
            if (a % page != 0) return ret(-E.INVAL);
            const len = pageUp(c.a[1]) orelse return ret(-E.NOMEM);
            if (a >= mm.layout(p.mm).user_top or len > mm.layout(p.mm).user_top - a) return ret(-E.NOMEM);
            var va = a;
            while (va < a + len) {
                const v = p.mm.find(va) orelse return ret(-E.NOMEM);
                va = @min(v.end, a + len);
            }
            const ones: [256]u8 = @splat(1);
            var i: u64 = 0;
            const n = len / page;
            while (i < n) {
                const k = @min(n - i, ones.len);
                try p.writeMem(c.a[2] + i, ones[0..k]);
                i += k;
            }
            return ret(0);
        },
        .shmat => return ret(shmat(p, @truncate(c.int(0)), c.a[1], c.uint(2))),
        .shmdt => {
            const v = p.mm.find(c.a[0]) orelse return ret(-E.INVAL);
            if (v.kind != .shm or v.start != c.a[0]) return ret(-E.INVAL);
            const id: i32 = @intCast(v.offset);
            const end = v.end;
            p.mm.unmap(c.a[0], end) catch return ret(-E.INVAL);
            sysvshm.lock();
            if (sysvshm.find(p.mm.engine, id)) |sg| {
                sg.lpid = @intCast(p.tgid());
                sg.dtime = @divTrunc(kern.wallNs(), std.time.ns_per_s);
            }
            sysvshm.unlock();
            return ret(0);
        },
        else => unreachable,
    }
}

fn ret(v: i64) Outcome {
    return .{ .ret = @bitCast(v) };
}

fn okOr(r: kern.Error!void) Outcome {
    return if (r) |_| ret(0) else |_| ret(kerr());
}

const AT_FDCWD: i32 = -100;
const AT_SYMLINK_NOFOLLOW = 0x100;
const AT_REMOVEDIR = 0x200;
const AT_EMPTY_PATH = 0x1000;

// Open flags common to both architectures.
const O_ACCMODE = 3;
const O_CREAT = 0o100;
const O_EXCL = 0o200;
const O_NOCTTY = 0o400;
const O_TRUNC = 0o1000;
const O_APPEND = 0o2000;
const O_NONBLOCK = 0o4000;
const O_DSYNC = 0o10000;
/// O_SYNC is __O_SYNC (0o4000000) with O_DSYNC.
const O_SYNC = 0o4010000;
const O_CLOEXEC = 0o2000000;
const O_PATH = 0o10000000;

fn oDirectory(a: engine.Arch) u32 {
    return if (a == .arm64) 0o40000 else 0o200000;
}

fn oNofollow(a: engine.Arch) u32 {
    return if (a == .arm64) 0o100000 else 0o400000;
}

/// Plan 9 open flags.
const OTRUNC = 16;
const OCEXEC = 32;
const DMDIR: u32 = 0x80000000;
/// The mode bit that marks a FIFO's Dir (src/host/fscheck.h's H9_DMFIFO,
/// 9P2000.u's DMNAMEDPIPE), since Plan 9 has no file types.
const DMFIFO: u32 = 0x00200000;
/// 9P2000.u's DMSYMLINK: a link a Linux process's walk stopped at
/// (design/epoch-0/linux-symlinks.md, src/host/fscheck.h).
const DMSYMLINK: u32 = 0x02000000;

fn serve(p: *Process, s: Sys, c: Call, u: *const engine.Ureg) Err!Outcome {
    _ = u;
    switch (s) {
        // Files.
        .openat => return ret(try openAt(p, c.int(0), c.a[1], c.uint(2), c.uint(3))),
        .openat2 => return ret(try openAt2(p, c.int(0), c.a[1], c.a[2], c.a[3])),
        .open => return ret(try openAt(p, AT_FDCWD, c.a[0], c.uint(1), c.uint(2))),
        .creat => return ret(try openAt(p, AT_FDCWD, c.a[0], O_CREAT | 1 | O_TRUNC, c.uint(1))),
        .close => {
            const fd = c.int(0);
            p.fdClosed(fd);
            return okOr(if (fd < 0) error.Kern else kern.close(@intCast(fd)));
        },
        .read => return ret(try rw(p, c.int(0), c.a[1], c.a[2], -1, .read)),
        .write => {
            if (try passcredWrite(p, c.int(0), c.a[2])) |e| return ret(e);
            return ret(synced(p, c.int(0), try rw(p, c.int(0), c.a[1], c.a[2], -1, .write)));
        },
        .pread64 => return ret(try rw(p, c.int(0), c.a[1], c.a[2], @bitCast(c.a[3]), .read)),
        .pwrite64 => return ret(synced(p, c.int(0), try rw(p, c.int(0), c.a[1], c.a[2], @bitCast(c.a[3]), .write))),
        .readv => return ret(try rwv(p, c.int(0), c.a[1], c.a[2], -1, .read)),
        .writev => {
            if (passcred_live.load(.monotonic) > 0) {
                const total = try p.iovTotal(c.a[1], @min(c.a[2], 1024));
                if (try passcredWrite(p, c.int(0), total)) |e| return ret(e);
            }
            return ret(synced(p, c.int(0), try rwv(p, c.int(0), c.a[1], c.a[2], -1, .write)));
        },
        .preadv => return ret(try rwv(p, c.int(0), c.a[1], c.a[2], @bitCast(c.a[3]), .read)),
        .pwritev => return ret(synced(p, c.int(0), try rwv(p, c.int(0), c.a[1], c.a[2], @bitCast(c.a[3]), .write))),
        .sendfile => return ret(synced(p, c.int(0), try sendfile(p, c.int(0), c.int(1), c.a[2], c.a[3], p.is32()))),
        .splice => return ret(synced(p, c.int(2), try splice(p, c.int(0), c.a[1], c.int(2), c.a[3], c.a[4], @truncate(c.a[5])))),
        .lseek => return ret(lseek(p, c.int(0), @bitCast(c.a[1]), c.int(2))),
        .dup => {
            const fd = c.int(0);
            if (fd < 0) return ret(-E.BADF);
            const n = kern.dup(@intCast(fd), -1) catch return ret(kerr());
            kc.setCloexec(n, false) catch {};
            copyFlags(p, fd, n);
            return ret(n);
        },
        .dup2, .dup3 => {
            const fd = c.int(0);
            const to = c.int(1);
            if (fd < 0 or to < 0) return ret(-E.BADF);
            if (fd == to) {
                if (s == .dup3) return ret(-E.INVAL);
                _ = kc.fdInfo(fd) catch return ret(-E.BADF);
                return ret(fd);
            }
            p.fdClosed(to);
            const n = kern.dup(@intCast(fd), to) catch return ret(kerr());
            kc.setCloexec(n, s == .dup3 and c.uint(2) & O_CLOEXEC != 0) catch {};
            copyFlags(p, fd, n);
            return ret(n);
        },
        .fcntl => return ret(try fcntl(p, c.int(0), c.int(1), c.a[2])),
        .pipe2, .pipe => {
            const flags: u32 = if (s == .pipe2) c.uint(1) else 0;
            var b: [8]u8 = undefined;
            // Check the array before making the pipe, so a bad one leaks nothing.
            try p.writeMem(c.a[0], &b);
            const fds = kern.pipe() catch return ret(kerr());
            // Linux's capacity, not a 9front pipe's: Go's
            // TestClosedPipeRaceWrite overfills one with 128 KiB.
            _ = kc.pipeSize(fds[0], pipe_size);
            for (fds) |fd| {
                if (flags & O_CLOEXEC != 0) kc.setCloexec(fd, true) catch {};
                if (flags & O_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
            }
            std.mem.writeInt(i32, b[0..4], fds[0], .little);
            std.mem.writeInt(i32, b[4..8], fds[1], .little);
            try p.writeMem(c.a[0], &b);
            return ret(0);
        },
        .getdents64 => return ret(try getdents(p, c.int(0), c.a[1], c.uint(2))),
        .newfstatat => return ret(try statAt(p, c.int(0), c.a[1], c.a[2], c.uint(3), .native)),
        .fstat => return ret(try statFd(p, c.int(0), c.a[1], .native)),
        .stat => return ret(try statAt(p, AT_FDCWD, c.a[0], c.a[1], 0, .native)),
        .lstat => return ret(try statAt(p, AT_FDCWD, c.a[0], c.a[1], AT_SYMLINK_NOFOLLOW, .native)),
        .statx => return ret(try statAt(p, c.int(0), c.a[1], c.a[4], c.uint(2), .statx)),
        .faccessat => return ret(try access(p, c.int(0), c.a[1], c.uint(2))),
        .faccessat2 => {
            const AT_EACCESS = 0x200;
            if (c.uint(3) & ~@as(u32, AT_SYMLINK_NOFOLLOW | AT_EACCESS | AT_EMPTY_PATH) != 0) return ret(-E.INVAL);
            return ret(try access(p, c.int(0), c.a[1], c.uint(2)));
        },
        .access => return ret(try access(p, AT_FDCWD, c.a[0], c.uint(1))),
        .mkdirat => return ret(try mkdir(p, c.int(0), c.a[1], c.uint(2))),
        .mkdir => return ret(try mkdir(p, AT_FDCWD, c.a[0], c.uint(1))),
        .unlinkat => return ret(try unlink(p, c.int(0), c.a[1], c.uint(2))),
        .unlink => return ret(try unlink(p, AT_FDCWD, c.a[0], 0)),
        .rmdir => return ret(try unlink(p, AT_FDCWD, c.a[0], AT_REMOVEDIR)),
        .renameat => return ret(try rename(p, c.int(0), c.a[1], c.int(2), c.a[3], 0)),
        .renameat2 => return ret(try rename(p, c.int(0), c.a[1], c.int(2), c.a[3], c.uint(4))),
        .rename => return ret(try rename(p, AT_FDCWD, c.a[0], AT_FDCWD, c.a[1], 0)),
        .fchmod => return ret(try chmodFd(p, c.int(0), c.uint(1))),
        .fchmodat => return ret(try chmodAt(p, c.int(0), c.a[1], c.uint(2))),
        .fchmodat2 => return ret(try fchmodat2(p, c.int(0), c.a[1], c.uint(2), c.uint(3))),
        .chmod => return ret(try chmodAt(p, AT_FDCWD, c.a[0], c.uint(1))),
        // Linux ids mean nothing to h9's access checks, so changing the
        // owner of something that's there is accepted and has no effect.
        .fchown => return ret(if (kc.fdInfo(c.int(0))) |_| 0 else |_| -E.BADF),
        .chown => return ret(try chownAt(p, AT_FDCWD, c.a[0], 0)),
        .lchown => return ret(try chownAt(p, AT_FDCWD, c.a[0], AT_SYMLINK_NOFOLLOW)),
        .fchownat => return ret(try chownAt(p, c.int(0), c.a[1], c.uint(4))),
        .utimensat => return ret(try utimens(p, c.int(0), c.a[1], c.a[2])),
        .ftruncate => return ret(try truncateFd(p, c.int(0), c.a[1])),
        .fallocate => return ret(try fallocate(p, c.int(0), c.uint(1), c.a[2], c.a[3])),
        .truncate => return ret(try truncatePath(p, c.a[0], c.a[1])),
        .fsync => return ret(fsync(c.int(0), false)),
        .fdatasync => return ret(fsync(c.int(0), true)),
        // A hint to start writing back: fsync does the writing here.
        .sync_file_range => return ret(if (kc.fdInfo(c.int(0))) |_| 0 else |_| -E.BADF),
        .syncfs => return ret(syncfs(c.int(0))),
        // Host errors have no fd to report them on, as Linux's sync.
        .sync => {
            kc.sync() catch {};
            return ret(0);
        },
        .getcwd => {
            const cwd = kc.getcwd(&p.name_buf) catch return ret(kerr());
            // A path that filled the buffer was cut short: longer than
            // Linux's PATH_MAX, which getcwd fails on, and callers like
            // Go's Getwd then walk up with .. instead.
            if (cwd.len + 1 >= p.name_buf.len) return ret(-E.NAMETOOLONG);
            if (cwd.len + 1 > c.a[1]) return ret(-E.RANGE);
            p.name_buf[cwd.len] = 0;
            try p.writeMem(c.a[0], p.name_buf[0 .. cwd.len + 1]);
            return ret(@intCast(cwd.len + 1));
        },
        .chdir => {
            const path = try p.string(c.a[0], &p.name_buf);
            if (path.len == 0) return ret(-E.NOENT);
            kern.chdir(path) catch return ret(kerr());
            p.shareDot();
            return ret(0);
        },
        .fchdir => {
            kc.fchdir(c.int(0)) catch return ret(kerr());
            p.shareDot();
            return ret(0);
        },
        .readlinkat => return ret(try readlink(p, c.int(0), c.a[1], c.a[2], c.a[3])),
        .readlink => return ret(try readlink(p, AT_FDCWD, c.a[0], c.a[1], c.a[2])),
        .statfs, .fstatfs => {
            if (s == .statfs) _ = try p.string(c.a[0], &p.name_buf);
            var b: [120]u8 = @splat(0);
            std.mem.writeInt(u64, b[0..8], 0x01021994, .little); // TMPFS_MAGIC
            std.mem.writeInt(u64, b[8..16], 4096, .little); // f_bsize
            std.mem.writeInt(u64, b[16..24], 1 << 24, .little); // f_blocks
            std.mem.writeInt(u64, b[24..32], 1 << 23, .little); // f_bfree
            std.mem.writeInt(u64, b[32..40], 1 << 23, .little); // f_bavail
            std.mem.writeInt(u64, b[40..48], 1 << 20, .little); // f_files
            std.mem.writeInt(u64, b[48..56], 1 << 19, .little); // f_ffree
            std.mem.writeInt(u64, b[64..72], 255, .little); // f_namelen
            std.mem.writeInt(u64, b[72..80], 4096, .little); // f_frsize
            try p.writeMem(c.a[1], &b);
            return ret(0);
        },
        .close_range => {
            const lo = c.uint(0);
            const hi = @min(c.uint(1), @as(u32, @intCast(@max(kc.maxFd(), 0))));
            const flags = c.uint(2);
            const CLOSE_RANGE_CLOEXEC = 4;
            if (flags & ~@as(u32, CLOSE_RANGE_CLOEXEC) != 0) return ret(-E.INVAL);
            var fd = lo;
            while (fd <= hi) : (fd += 1) {
                if (flags & CLOSE_RANGE_CLOEXEC != 0) {
                    kc.setCloexec(@intCast(fd), true) catch {};
                } else {
                    p.fdClosed(@intCast(fd));
                    kern.close(@intCast(fd)) catch {};
                }
            }
            return ret(0);
        },
        .ioctl => return ret(try ioctl(p, c.int(0), c.uint(1), c.a[2])),
        .umask => {
            const old = p.umask;
            p.umask = c.uint(0) & 0o777;
            return ret(old);
        },

        // Processes.
        .exit, .exit_group => {
            // exit ends only the calling thread (design/epoch-0/linux-threads.md).
            p.thread_exit = s == .exit;
            return .{ .exits = exitString(p, c.uint(0) & 0xff) };
        },
        .getpid => return ret(p.tgid()),
        .gettid => return ret(p.pid),
        .getppid => return ret(kc.ppid()),
        .set_tid_address => {
            p.clear_tid = c.a[0];
            return ret(p.pid);
        },
        .fork => return .{ .clone = .{ .flags = 17 } },
        .vfork => return .{ .clone = .{ .flags = CLONE_VM | CLONE_VFORK | 17 } },
        .clone => {
            // arm64 and amd64 both take flags, stack, ptid, then ctid and tls
            // in the opposite order (CLONE_BACKWARDS on arm64).
            const flags = c.a[0];
            if (cloneCheck(flags)) |e| return ret(e);
            // i386 has arm64's order, and its tls is a struct user_desc.
            const tls, const ctid = if (p.arch != .amd64) .{ c.a[3], c.a[4] } else .{ c.a[4], c.a[3] };
            return .{ .clone = .{ .flags = flags, .stack = c.a[1], .ptid = c.a[2], .ctid = ctid, .tls = try cloneTls(p, flags, tls) } };
        },
        .clone3 => {
            // struct clone_args: flags, pidfd, child_tid, parent_tid,
            // exit_signal, stack, stack_size, tls, then set_tid and cgroup.
            if (c.a[1] < 64) return ret(-E.INVAL);
            var b: [64]u8 = undefined;
            try p.readMem(c.a[0], &b);
            const w = struct {
                fn at(bs: *const [64]u8, i: usize) u64 {
                    return std.mem.readInt(u64, bs[i * 8 ..][0..8], .little);
                }
            }.at;
            const CLONE_NEWTIME = 0x80;
            if (w(&b, 0) & CLONE_NEWTIME != 0) return ret(-E.PERM);
            const flags = w(&b, 0) | (w(&b, 4) & 0xff);
            if (cloneCheck(flags)) |e| return ret(e);
            const stack = w(&b, 5);
            const size = w(&b, 6);
            if ((stack == 0) != (size == 0)) return ret(-E.INVAL);
            return .{ .clone = .{ .flags = flags, .stack = if (stack != 0) stack + size else 0, .ptid = w(&b, 3), .ctid = w(&b, 2), .tls = try cloneTls(p, flags, w(&b, 7)) } };
        },
        .execve => return execve(p, AT_FDCWD, c.a[0], c.a[1], c.a[2], 0),
        .execveat => return execve(p, c.int(0), c.a[1], c.a[2], c.a[3], c.uint(4)),
        .wait4 => return ret(try wait4(p, c.int(0), c.a[1], c.uint(2), c.a[3])),
        .getrusage => return ret(try getrusage(p, c.int(0), c.a[1])),
        .setitimer => return ret(try setitimer(p, c.int(0), c.a[1], c.a[2])),
        .getitimer => return ret(try getitimer(p, c.int(0), c.a[1])),
        .alarm => {
            const old = itimer.set(@intFromPtr(p.g), .{ .left_ns = @as(i64, c.uint(0)) * std.time.ns_per_s }) catch return ret(-E.NOMEM);
            return ret(if (old.left_ns > 0) @divTrunc(old.left_ns + std.time.ns_per_s / 2, std.time.ns_per_s) else 0);
        },
        .waitid => return ret(try waitid(p, c.uint(0), c.uint(1), c.a[2], c.uint(3), c.a[4])),
        .kill => return ret(p.host.kill(p.host.ctx, p, c.int(0), @truncate(c.uint(1)), null)),
        .tkill => return ret(if (c.int(0) <= 0) -E.INVAL else p.host.kill(p.host.ctx, p, c.int(0), @truncate(c.uint(1)), .{})),
        .tgkill => return ret(if (c.int(0) <= 0 or c.int(1) <= 0) -E.INVAL else p.host.kill(p.host.ctx, p, c.int(1), @truncate(c.uint(2)), .{ .tgid = c.uint(0) })),
        .setsid => {
            if (p.pgid == p.pid) return ret(-E.PERM);
            p.sid = p.pid;
            p.pgid = p.pid;
            p.new_session = true;
            return ret(p.pid);
        },
        .getsid => return ret(if (c.int(0) == 0 or c.uint(0) == p.pid) p.sid else (p.host.pgidOf(p.host.ctx, c.uint(0)) orelse return ret(-E.SRCH))),
        .setpgid => {
            const pid = if (c.int(0) == 0) p.pid else c.uint(0);
            const pg = if (c.int(1) == 0) pid else c.uint(1);
            if (c.int(1) < 0) return ret(-E.INVAL);
            if (pid == p.pid) {
                p.pgid = pg;
                return ret(0);
            }
            // A child's group is set by the child itself as well (shells do
            // both), so the parent's call only checks it exists.
            return ret(if (p.host.pgidOf(p.host.ctx, pid) == null) -E.SRCH else 0);
        },
        .getpgid => return ret(if (c.int(0) == 0 or c.uint(0) == p.pid) p.pgid else (p.host.pgidOf(p.host.ctx, c.uint(0)) orelse return ret(-E.SRCH))),
        .getpgrp => return ret(p.pgid),

        // Memory. Other threads' layout changes wait (mm.Mm.op).
        .shmget => return ret(shmget(p, @truncate(c.int(0)), c.a[1], c.uint(2))),
        .shmctl => return ret(try shmctl(p, @truncate(c.int(0)), c.uint(1), c.a[2])),
        .brk, .mmap, .munmap, .mprotect, .madvise, .mremap, .mincore, .shmat, .shmdt => {
            p.mm.opLock(p.io);
            defer p.mm.opUnlock(p.io);
            return memCall(p, s, c);
        },
        .msync, .mlock, .munlock, .mlockall, .munlockall, .mlock2 => return ret(0),

        // Signals.
        .rt_sigaction => return ret(try sigaction(p, c.a[0], c.a[1], c.a[2], c.a[3])),
        .rt_sigprocmask => return ret(try sigprocmask(p, c.uint(0), c.a[1], c.a[2], c.a[3])),
        .rt_sigreturn => return .sigreturn,
        .rt_sigpending => {
            try p.writeU64(c.a[0], p.sig.pending & p.sig.mask);
            return ret(0);
        },
        .rt_sigsuspend => {
            var b: [8]u8 = undefined;
            try p.readMem(c.a[0], &b);
            p.sig.suspend_mask = p.sig.mask;
            p.sig.mask = std.mem.readInt(u64, &b, .little) & ~sig.unblockable;
            // Wait for a note; the delivery puts the old mask back.
            while (true) {
                kern.sleep(1 << 30) catch return ret(-E.INTR);
            }
        },
        .rt_sigtimedwait => return ret(try sigtimedwait(p, c.a[0], c.a[1], c.a[2])),
        .sigaltstack => return ret(try sigaltstack(p, c.a[0], c.a[1])),
        .pause => {
            while (true) kern.sleep(1 << 30) catch return ret(-E.INTR);
        },

        // Time.
        .clock_gettime => {
            const ns = clockNs(c.uint(0)) orelse return ret(-E.INVAL);
            try writeTimespec(p, c.a[1], ns);
            return ret(0);
        },
        .clock_getres => {
            if (clockNs(c.uint(0)) == null) return ret(-E.INVAL);
            if (c.a[1] != 0) try writeTimespec(p, c.a[1], 1);
            return ret(0);
        },
        .gettimeofday => {
            if (c.a[0] != 0) {
                const ns: u64 = @intCast(vclock.wallNs());
                const w = p.longSize();
                try p.writePtr(c.a[0], ns / std.time.ns_per_s);
                try p.writePtr(c.a[0] + w, ns % std.time.ns_per_s / 1000);
            }
            return ret(0);
        },
        .time => {
            const t: u64 = @intCast(@divTrunc(vclock.wallNs(), std.time.ns_per_s));
            if (c.a[0] != 0) try p.writePtr(c.a[0], t);
            return ret(@intCast(t));
        },
        .nanosleep => return ret(try nanosleep(p, c.a[0], c.a[1], false)),
        .clock_nanosleep => {
            const TIMER_ABSTIME = 1;
            if (clockNs(c.uint(0)) == null) return ret(-E.INVAL);
            return ret(try nanosleepClock(p, c.uint(0), c.uint(1) & TIMER_ABSTIME != 0, c.a[2], c.a[3]));
        },
        .times => {
            const ticks: u64 = @intCast(@divTrunc(kern.monoNs(), 10 * std.time.ns_per_ms));
            // struct tms: four clock_t longs.
            if (c.a[0] != 0) try p.writeMem(c.a[0], (&@as([32]u8, @splat(0)))[0 .. 4 * p.longSize()]);
            return ret(@intCast(ticks));
        },

        // Fixed answers.
        .uname => {
            var b: [6 * 65]u8 = @splat(0);
            const fields = [_][]const u8{ "Linux", nodename(), "6.1.0-h9", "#1 SMP h9", machineName(p.arch), "(none)" };
            for (fields, 0..) |f, i| @memcpy(b[i * 65 ..][0..f.len], f);
            try p.writeMem(c.a[0], &b);
            return ret(0);
        },
        .getrandom => {
            const n = @min(c.a[1], 1 << 20);
            var tmp: [256]u8 = undefined;
            var off: u64 = 0;
            while (off < n) {
                const k = @min(tmp.len, n - off);
                kern.random(p.io, tmp[0..k]);
                try p.writeMem(c.a[0] + off, tmp[0..k]);
                off += k;
            }
            return ret(@intCast(n));
        },
        .sysinfo => {
            if (p.is32()) return ret(try ia32.sysinfo(p, c.a[0]));
            var b: [112]u8 = @splat(0);
            const up_s: u64 = @intCast(@divTrunc(kern.monoNs(), std.time.ns_per_s));
            std.mem.writeInt(u64, b[0..8], up_s, .little);
            std.mem.writeInt(u64, b[32..40], p.mem_limit, .little); // totalram
            std.mem.writeInt(u64, b[40..48], p.mem_limit -| p.mm.bytes(), .little); // freeram
            std.mem.writeInt(u16, b[80..82], 1, .little); // procs
            std.mem.writeInt(u32, b[104..108], 1, .little); // mem_unit
            try p.writeMem(c.a[0], &b);
            return ret(0);
        },
        .getuid => return ret(p.cred.uid[0]),
        .geteuid => return ret(p.cred.uid[1]),
        .getgid => return ret(p.cred.gid[0]),
        .getegid => return ret(p.cred.gid[1]),
        .getresuid, .getresgid => {
            const ids = if (s == .getresuid) p.cred.uid else p.cred.gid;
            for (0..3) |i| try p.writeU32(c.a[i], ids[i]);
            return ret(0);
        },
        .getgroups => {
            const n = p.cred.ngroups;
            if (c.int(0) == 0) return ret(n);
            if (c.int(0) < n) return ret(-E.INVAL);
            for (p.cred.groups[0..n], 0..) |gid, i| try p.writeU32(c.a[1] + 4 * i, gid);
            return ret(n);
        },
        .setuid => return ret(p.cred.setOne(&p.cred.uid, c.int(0))),
        .setgid => return ret(p.cred.setOne(&p.cred.gid, c.int(0))),
        // The fs ids follow the effective ones; these return the old one.
        .setfsuid => return ret(p.cred.uid[1]),
        .setfsgid => return ret(p.cred.gid[1]),
        .setreuid => return ret(p.cred.setRe(&p.cred.uid, c.int(0), c.int(1))),
        .setregid => return ret(p.cred.setRe(&p.cred.gid, c.int(0), c.int(1))),
        .setresuid => return ret(p.cred.setRes(&p.cred.uid, c.int(0), c.int(1), c.int(2))),
        .setresgid => return ret(p.cred.setRes(&p.cred.gid, c.int(0), c.int(1), c.int(2))),
        .setgroups => {
            if (!p.cred.root()) return ret(-E.PERM);
            if (c.a[0] > p.cred.groups.len) return ret(-E.INVAL);
            const n: u8 = @intCast(c.a[0]);
            var raw: [32 * 4]u8 = undefined;
            try p.readMem(c.a[1], raw[0 .. 4 * @as(usize, n)]);
            for (0..n) |i| p.cred.groups[i] = std.mem.readInt(u32, raw[4 * i ..][0..4], .little);
            p.cred.ngroups = n;
            return ret(0);
        },
        .prctl => return ret(try prctl(p, c.int(0), c.a[1])),
        .capget => return ret(try capget(p, c.a[0], c.a[1])),
        // Every process holds what it asks for, as root does.
        .capset => {
            _ = try p.readU32(c.a[0]);
            return ret(0);
        },
        .arch_prctl => return ret(-E.INVAL), // ARCH_SET_FS is served by the process model
        .prlimit64 => return ret(try prlimit(p, c.int(0), c.uint(1), c.a[2], c.a[3])),
        .getrlimit => return ret(try prlimit(p, 0, c.uint(0), 0, c.a[1])),
        .setrlimit => {
            var b: [16]u8 = undefined;
            try p.readMem(c.a[1], &b);
            const new: [2]u64 = .{ std.mem.readInt(u64, b[0..8], .little), std.mem.readInt(u64, b[8..16], .little) };
            var old: [2]u64 = undefined;
            return ret(p.limit(c.uint(0), new, &old));
        },
        .sched_getaffinity => {
            if (c.a[1] < 8) return ret(-E.INVAL);
            const n = @min(p.ncpu, 64);
            const mask: u64 = if (n >= 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(n)) - 1;
            try p.writeU64(c.a[2], mask);
            return ret(8);
        },
        .sched_setaffinity, .setpriority, .sched_setscheduler, .sched_setparam => return ret(0),
        // The kernel's sleep(0), as 9front's: the executor goes to a
        // process waiting to run on it, if one does (a thread this one
        // just woke), and otherwise the host's sched_yield; on the web
        // host, where every vCPU is a task on one thread, a task switch.
        // Without one, a thread spinning on sched_yield keeps the one it
        // waits for from running.
        .sched_yield => {
            kern.sleep(0) catch {};
            return ret(0);
        },
        .getpriority => return ret(20),
        // Every thread is SCHED_OTHER at priority 0, whatever was set, as
        // an unprivileged Linux thread is. .NET reads a thread's parameters
        // back before it sets its priority, and throws if it can't.
        .sched_getscheduler => return ret(0),
        .sched_getparam => {
            try p.writeU32(c.a[1], 0);
            return ret(0);
        },
        .sched_get_priority_max, .sched_get_priority_min => return ret(switch (c.int(0)) {
            0, 3, 5 => 0, // SCHED_OTHER, SCHED_BATCH, SCHED_IDLE
            1, 2 => if (s == .sched_get_priority_max) 99 else 1, // SCHED_FIFO, SCHED_RR
            else => -E.INVAL,
        }),
        .getcpu => {
            if (c.a[0] != 0) try p.writeU32(c.a[0], 0);
            if (c.a[1] != 0) try p.writeU32(c.a[1], 0);
            return ret(0);
        },
        .membarrier => return ret(membarrier(p, c.uint(0), c.uint(1))),
        .rseq => return ret(-E.NOSYS),
        .set_robust_list => {
            // struct robust_list_head: three longs.
            if (c.a[1] != 3 * p.longSize()) return ret(-E.INVAL);
            p.robust_list = c.a[0];
            return ret(0);
        },
        .get_robust_list => {
            if (c.int(0) != 0 and c.uint(0) != p.pid) return ret(-E.PERM);
            try p.writePtr(c.a[1], p.robust_list);
            try p.writePtr(c.a[2], 3 * p.longSize());
            return ret(0);
        },
        .futex => return ret(try futex(p, c.a[0], c.uint(1), c.uint(2), c.a[3], c.a[4], c.uint(5))),
        .chroot => {
            // Narrows the process's view to a directory it can already
            // reach (design/epoch-0/linux-chroot.md); mount, pivot_root and new
            // namespaces stay refused.
            const path = try pathArg(p, c.a[0], &p.name_buf);
            if (path.len == 0) return ret(-E.NOENT);
            return okOr(kc.chroot(path.ptr));
        },
        .mount, .umount2, .pivot_root, .unshare, .setns => return ret(-E.PERM),
        .linkat => return ret(try link(p, c.int(0), c.a[1], c.int(2), c.a[3], c.uint(4))),
        .link => return ret(try link(p, AT_FDCWD, c.a[0], AT_FDCWD, c.a[1], 0)),
        .symlinkat => return ret(try symlink(p, c.a[0], c.int(1), c.a[2])),
        .symlink => return ret(try symlink(p, c.a[0], AT_FDCWD, c.a[1])),
        .mknodat => return ret(try mknod(p, c.int(0), c.a[1], c.uint(2))),
        .mknod => return ret(try mknod(p, AT_FDCWD, c.a[0], c.uint(1))),
        .flock => return ret(try flockCall(p, c.int(0), c.uint(1))),
        .fadvise64 => return ret(0),
        .getxattr, .lgetxattr, .fgetxattr, .listxattr, .llistxattr, .flistxattr, .setxattr, .lsetxattr, .fsetxattr, .removexattr, .lremovexattr, .fremovexattr => return ret(-E.NOTSUP),
        .personality => return ret(if (c.uint(0) == 0xffffffff or c.uint(0) == 0) 0 else -E.INVAL),
        .ptrace, .bpf, .perf_event_open => return ret(-E.PERM),
        .seccomp => return ret(-E.INVAL),
        .io_uring_setup => return ret(-E.NOSYS),
        // Readiness and sockets (design/epoch-0/linux-net.md).
        .ppoll, .poll => return ret(try pollCall(p, s, c)),
        .pselect6, .select => return ret(try selectCall(p, s, c)),
        .socket => return ret(try socketCall(p, c.uint(0), c.uint(1), c.uint(2))),
        .socketpair => return ret(try socketpair(p, c.uint(0), c.uint(1), c.a[3])),
        .connect => return ret(try connectCall(p, c.int(0), c.a[1], c.a[2])),
        .bind => return ret(try bindCall(p, c.int(0), c.a[1], c.a[2])),
        .listen => return ret(try listenCall(p, c.int(0))),
        .accept => return ret(try acceptCall(p, c.int(0), c.a[1], c.a[2], 0)),
        .accept4 => return ret(try acceptCall(p, c.int(0), c.a[1], c.a[2], c.uint(3))),
        .getsockname => return ret(try sockName(p, c.int(0), c.a[1], c.a[2], false)),
        .getpeername => return ret(try sockName(p, c.int(0), c.a[1], c.a[2], true)),
        .shutdown => return ret(try shutdownCall(p, c.int(0), c.uint(1))),
        .setsockopt => return ret(try setsockopt(p, c.int(0), c.uint(1), c.uint(2), c.a[3], c.a[4])),
        .getsockopt => return ret(try getsockopt(p, c.int(0), c.uint(1), c.uint(2), c.a[3], c.a[4])),
        .sendto => return ret(try sendCall(p, c.int(0), c.a[1], c.a[2], c.uint(3), c.a[4], c.a[5])),
        .recvfrom => return ret(try recvCall(p, c.int(0), c.a[1], c.a[2], c.uint(3), c.a[4], c.a[5])),
        .sendmsg => return ret(try sendmsg(p, c.int(0), c.a[1], c.uint(2))),
        .recvmsg => return ret(try recvmsg(p, c.int(0), c.a[1], c.uint(2))),
        .sendmmsg => return ret(try sendmmsg(p, c.int(0), c.a[1], c.uint(2), c.uint(3))),
        .recvmmsg => return ret(try recvmmsg(p, c.int(0), c.a[1], c.uint(2), c.uint(3))),
        .signalfd => return ret(try signalfd(p, c.int(0), c.a[1], c.a[2], 0)),
        .signalfd4 => return ret(try signalfd(p, c.int(0), c.a[1], c.a[2], c.uint(3))),
        .eventfd => return ret(try eventfd(p, c.uint(0), 0)),
        .eventfd2 => return ret(try eventfd(p, c.uint(0), c.uint(1))),
        .timerfd_create => return ret(try timerfdCreate(p, c.uint(0), c.uint(1))),
        .timerfd_settime => return ret(try timerfdSettime(p, c.int(0), c.uint(1), c.a[2], c.a[3])),
        .timerfd_gettime => return ret(try timerfdGettime(p, c.int(0), c.a[1])),
        .memfd_create => return ret(try memfdCreate(p, c.uint(1))),
        .epoll_create => return ret(if (c.int(0) <= 0) -E.INVAL else try epollCreate(p, 0)),
        .epoll_create1 => return ret(try epollCreate(p, c.uint(0))),
        .epoll_ctl => return ret(try epollCtl(p, c.int(0), c.uint(1), c.int(2), c.a[3])),
        .epoll_wait => return ret(try epollWait(p, c.int(0), c.a[1], c.int(2), c.int(3), 0)),
        .epoll_pwait => return ret(try epollWait(p, c.int(0), c.a[1], c.int(2), c.int(3), c.a[4])),
        else => return ret(-E.NOSYS),
    }
}

fn lseek(p: *Process, fd: i32, off: i64, whence: i32) i64 {
    if (fd < 0) return -E.BADF;
    if (whence < 0 or whence > 2) return -E.INVAL;
    const r = kern.seek(@intCast(fd), off, whence) catch return kerr();
    if (r != 0) return r;
    p.g.lockSpin();
    const b = p.g.dirbufs.get(fd) orelse {
        p.g.lock.unlock();
        return r;
    };
    b.refs += 1;
    p.g.lock.unlock();
    b.lock();
    b.len = 0;
    b.off = 0;
    b.eof = false;
    b.seen.clearRetainingCapacity();
    b.mu.unlock();
    p.g.lockSpin();
    unrefDirBuf(p.gpa, b);
    p.g.lock.unlock();
    return r;
}

/// i386's calls (design/epoch-0/linux-i386.md). Most are the generic calls with
/// 32-bit longs and pointers, which the helpers lay out by `Process.is32`;
/// these are the ones whose numbering or arguments differ.
const ia32 = struct {
    /// Serves one of i386's own calls, or rewrites the call in place into
    /// the generic form `serve` takes and returns null: a *_time64 call as
    /// its generic name with 64-bit timespecs, and 64-bit arguments that
    /// arrive split over two registers, low half first, joined.
    fn serve(p: *Process, s: *Sys, c: *Call) Err!?Outcome {
        const a = &c.a;
        switch (s.*) {
            .clock_gettime64, .clock_settime64, .clock_adjtime64, .clock_getres_time64, .clock_nanosleep_time64, .timer_gettime64, .timer_settime64, .timerfd_gettime64, .timerfd_settime64, .utimensat_time64, .pselect6_time64, .ppoll_time64, .io_pgetevents_time64, .recvmmsg_time64, .mq_timedsend_time64, .mq_timedreceive_time64, .semtimedop_time64, .rt_sigtimedwait_time64, .futex_time64, .sched_rr_get_interval_time64 => {
                p.time32 = false;
                s.* = time64Generic(s.*);
            },
            .pread64, .pwrite64, .preadv, .pwritev => a[3] = pair(a[3], a[4]),
            .truncate64, .ftruncate64 => {
                s.* = if (s.* == .truncate64) .truncate else .ftruncate;
                a[1] = pair(a[1], a[2]);
            },
            .fallocate => {
                a[2] = pair(a[2], a[3]);
                a[3] = pair(a[4], a[5]);
            },
            .fadvise64_64 => s.* = .fadvise64,
            .lseek => a[1] = signExtend(a[1]),
            ._llseek => {
                const r = lseek(p, c.int(0), @bitCast(pair(a[2], a[1])), c.int(4));
                if (r < 0) return ret(r);
                try p.writeU64(a[3], @bitCast(r));
                return ret(0);
            },
            .mmap2 => {
                s.* = .mmap;
                a[5] *= page;
            },
            // struct mmap_arg_struct: the six arguments, in memory.
            .old_mmap => {
                var w: [6]u32 = undefined;
                try p.readMem(a[0], std.mem.sliceAsBytes(&w));
                for (0..6) |i| a[i] = w[i];
                s.* = .mmap;
            },
            // struct sel_arg_struct: the five arguments, in memory.
            .old_select => {
                var w: [5]u32 = undefined;
                try p.readMem(a[0], std.mem.sliceAsBytes(&w));
                for (0..5) |i| a[i] = w[i];
                s.* = .select;
            },
            .fstat64 => return ret(try statFd(p, c.int(0), a[1], .stat64)),
            .stat64 => return ret(try statAt(p, AT_FDCWD, a[0], a[1], 0, .stat64)),
            .lstat64 => return ret(try statAt(p, AT_FDCWD, a[0], a[1], AT_SYMLINK_NOFOLLOW, .stat64)),
            .fstatat64 => return ret(try statAt(p, c.int(0), a[1], a[2], c.uint(3), .stat64)),
            .oldfstat32 => return ret(try statFd(p, c.int(0), a[1], .old32)),
            .oldstat32 => return ret(try statAt(p, AT_FDCWD, a[0], a[1], 0, .old32)),
            .oldlstat32 => return ret(try statAt(p, AT_FDCWD, a[0], a[1], AT_SYMLINK_NOFOLLOW, .old32)),
            .statfs64, .fstatfs64 => {
                if (s.* == .statfs64) _ = try p.string(a[0], &p.name_buf) else _ = kc.fdInfo(c.int(0)) catch return ret(-E.BADF);
                if (a[1] < 84) return ret(-E.INVAL);
                try p.writeMem(a[2], &statfs(true));
                return ret(0);
            },
            .statfs32, .fstatfs32 => {
                if (s.* == .statfs32) _ = try p.string(a[0], &p.name_buf) else _ = kc.fdInfo(c.int(0)) catch return ret(-E.BADF);
                try p.writeMem(a[1], statfs(false)[0..64]);
                return ret(0);
            },
            .fcntl64 => s.* = .fcntl,
            .sendfile64 => return ret(synced(p, c.int(0), try sendfile(p, c.int(0), c.int(1), a[2], a[3], false))),
            .waitpid => {
                s.* = .wait4;
                a[3] = 0;
            },
            .getrlimit, .old_getrlimit => {
                // Two unsigned longs; the old call caps them at 2^31 - 1.
                const lim = rlimit(p, c.uint(0)) orelse return ret(-E.INVAL);
                const max: u64 = if (s.* == .old_getrlimit) 0x7fffffff else 0xffffffff;
                try p.writeU32(a[1], @intCast(@min(lim[0], max)));
                try p.writeU32(a[1] + 4, @intCast(@min(lim[1], max)));
                return ret(0);
            },
            .setrlimit => {
                // Two unsigned longs; RLIM_INFINITY is all ones.
                const w = [2]u32{ try p.readU32(a[1]), try p.readU32(a[1] + 4) };
                var new: [2]u64 = undefined;
                for (w, 0..) |v, i| new[i] = if (v == 0xffffffff) std.math.maxInt(u64) else v;
                var old: [2]u64 = undefined;
                return ret(p.limit(c.uint(0), new, &old));
            },
            .getuid16 => s.* = .getuid,
            .geteuid16 => s.* = .geteuid,
            .getgid16 => s.* = .getgid,
            .getegid16 => s.* = .getegid,
            .setuid16 => s.* = .setuid,
            .setgid16 => s.* = .setgid,
            .chown16 => s.* = .chown,
            .lchown16 => s.* = .lchown,
            .fchown16 => s.* = .fchown,
            .nice => return ret(0),
            .sigreturn => return .sigreturn,
            .socketcall => return try socketcall(p, s, c),
            .ipc => return try ipc(p, c),
            else => {},
        }
        return null;
    }

    fn pair(lo: u64, hi: u64) u64 {
        return (hi << 32) | (lo & 0xffffffff);
    }

    fn signExtend(v: u64) u64 {
        return @bitCast(@as(i64, @as(i32, @bitCast(@as(u32, @truncate(v))))));
    }

    fn time64Generic(s: Sys) Sys {
        return switch (s) {
            .clock_gettime64 => .clock_gettime,
            .clock_settime64 => .clock_settime,
            .clock_adjtime64 => .clock_adjtime,
            .clock_getres_time64 => .clock_getres,
            .clock_nanosleep_time64 => .clock_nanosleep,
            .timer_gettime64 => .timer_gettime,
            .timer_settime64 => .timer_settime,
            .timerfd_gettime64 => .timerfd_gettime,
            .timerfd_settime64 => .timerfd_settime,
            .utimensat_time64 => .utimensat,
            .pselect6_time64 => .pselect6,
            .ppoll_time64 => .ppoll,
            .io_pgetevents_time64 => .io_pgetevents,
            .recvmmsg_time64 => .recvmmsg,
            .mq_timedsend_time64 => .mq_timedsend,
            .mq_timedreceive_time64 => .mq_timedreceive,
            .semtimedop_time64 => .semtimedop,
            .rt_sigtimedwait_time64 => .rt_sigtimedwait,
            .futex_time64 => .futex,
            .sched_rr_get_interval_time64 => .sched_rr_get_interval,
            else => s,
        };
    }

    /// statfs64's struct (84 bytes, 64-bit counts at 4-byte alignment),
    /// or with `wide` false the old one's first 64 bytes, all 32-bit:
    /// the same answers as the other architectures' statfs.
    fn statfs(wide: bool) [84]u8 {
        var b: [84]u8 = @splat(0);
        const w = struct {
            fn u32_(x: *[84]u8, o: usize, v: u32) void {
                std.mem.writeInt(u32, x[o..][0..4], v, .little);
            }
            fn u64_(x: *[84]u8, o: usize, v: u64) void {
                std.mem.writeInt(u64, x[o..][0..8], v, .little);
            }
        };
        w.u32_(&b, 0, 0x01021994); // TMPFS_MAGIC
        w.u32_(&b, 4, 4096); // f_bsize
        const counts = [_]u64{ 1 << 24, 1 << 23, 1 << 23, 1 << 20, 1 << 19 }; // blocks, bfree, bavail, files, ffree
        if (wide) {
            for (counts, 0..) |v, i| w.u64_(&b, 8 + 8 * i, v);
            w.u32_(&b, 56, 255); // f_namelen
            w.u32_(&b, 60, 4096); // f_frsize
        } else {
            for (counts, 0..) |v, i| w.u32_(&b, 8 + 4 * i, @intCast(v));
            w.u32_(&b, 36, 255);
            w.u32_(&b, 40, 4096);
        }
        return b;
    }

    /// struct sysinfo with 32-bit longs: memory in pages of mem_unit
    /// bytes when it doesn't fit in bytes.
    fn sysinfo(p: *Process, va: u64) Err!i64 {
        var b: [64]u8 = @splat(0);
        const up_s: u64 = @intCast(@divTrunc(kern.monoNs(), std.time.ns_per_s));
        const unit: u64 = if (p.mem_limit > std.math.maxInt(u32)) page else 1;
        std.mem.writeInt(u32, b[0..4], @truncate(up_s), .little);
        std.mem.writeInt(u32, b[16..20], @intCast(p.mem_limit / unit), .little); // totalram
        std.mem.writeInt(u32, b[20..24], @intCast((p.mem_limit -| p.mm.bytes()) / unit), .little); // freeram
        std.mem.writeInt(u16, b[40..42], 1, .little); // procs
        std.mem.writeInt(u32, b[52..56], @intCast(unit), .little); // mem_unit
        try p.writeMem(va, &b);
        return 0;
    }

    /// struct sigaction as i386's kernel takes it: handler, flags and
    /// restorer (32-bit), then the 64-bit mask, unaligned.
    fn sigaction(p: *Process, signo: u32, act_va: u64, old_va: u64) Err!i64 {
        if (old_va != 0) {
            const a = p.sig.actions[signo];
            var b: [20]u8 = undefined;
            std.mem.writeInt(u32, b[0..4], @truncate(a.handler), .little);
            std.mem.writeInt(u32, b[4..8], @truncate(a.flags), .little);
            std.mem.writeInt(u32, b[8..12], @truncate(a.restorer), .little);
            std.mem.writeInt(u64, b[12..20], a.mask, .little);
            try p.writeMem(old_va, &b);
        }
        if (act_va != 0) {
            if (signo == sig.SIGKILL or signo == sig.SIGSTOP) return -E.INVAL;
            var b: [20]u8 = undefined;
            try p.readMem(act_va, &b);
            p.g.setAction(signo, .{
                .handler = std.mem.readInt(u32, b[0..4], .little),
                .flags = std.mem.readInt(u32, b[4..8], .little),
                .restorer = std.mem.readInt(u32, b[8..12], .little),
                .mask = std.mem.readInt(u64, b[12..20], .little),
            });
            if (p.sig.actions[signo].handler == sig.SIG_IGN) p.sig.pending &= ~sig.bit(signo);
        }
        return 0;
    }

    /// stack_t: ss_sp, ss_flags and ss_size, 32 bits each.
    fn sigaltstack(p: *Process, ss_va: u64, old_va: u64) Err!i64 {
        if (old_va != 0) {
            const w = [3]u32{ @truncate(p.sig.altstack.sp), if (p.sig.altstack.size == 0) sig.SS_DISABLE else 0, @truncate(p.sig.altstack.size) };
            try p.writeMem(old_va, std.mem.sliceAsBytes(&w));
        }
        if (ss_va != 0) {
            var w: [3]u32 = undefined;
            try p.readMem(ss_va, std.mem.sliceAsBytes(&w));
            if (w[1] & sig.SS_DISABLE != 0) {
                p.sig.altstack = .{};
            } else {
                if (w[2] < 2048) return -E.NOMEM;
                p.sig.altstack = .{ .sp = w[0], .size = w[2] };
            }
        }
        return 0;
    }

    /// socketcall(call, args): the socket calls through one number, with
    /// their arguments in memory. Rewritten into the direct calls, which
    /// i386 has had since Linux 4.3 and which serve the same way.
    fn socketcall(p: *Process, s: *Sys, c: *Call) Err!?Outcome {
        const Entry = struct { s: Sys, n: u8 };
        const calls = [_]Entry{
            .{ .s = .socket, .n = 3 },      .{ .s = .bind, .n = 3 },        .{ .s = .connect, .n = 3 },
            .{ .s = .listen, .n = 2 },      .{ .s = .accept, .n = 3 },      .{ .s = .getsockname, .n = 3 },
            .{ .s = .getpeername, .n = 3 }, .{ .s = .socketpair, .n = 4 },  .{ .s = .sendto, .n = 4 }, // send
            .{ .s = .recvfrom, .n = 4 }, // recv
            .{ .s = .sendto, .n = 6 },      .{ .s = .recvfrom, .n = 6 },    .{ .s = .shutdown, .n = 2 },
            .{ .s = .setsockopt, .n = 5 },  .{ .s = .getsockopt, .n = 5 },  .{ .s = .sendmsg, .n = 3 },
            .{ .s = .recvmsg, .n = 3 },     .{ .s = .accept4, .n = 4 },     .{ .s = .recvmmsg, .n = 5 },
            .{ .s = .sendmmsg, .n = 4 },
        };
        const call = c.uint(0);
        if (call == 0 or call > calls.len) return ret(-E.INVAL);
        const e = calls[call - 1];
        var w: [6]u32 = @splat(0);
        try p.readMem(c.a[1], std.mem.sliceAsBytes(w[0..e.n]));
        for (0..6) |i| c.a[i] = w[i];
        s.* = e.s;
        return null;
    }

    /// ipc(call, first, second, third, ptr, fifth): System V IPC through
    /// one number. Shared memory is served, as its own calls are; the
    /// semaphore and message queue calls aren't, on any architecture.
    fn ipc(p: *Process, c: *Call) Err!?Outcome {
        const SHMAT = 21;
        const SHMDT = 22;
        const SHMGET = 23;
        const SHMCTL = 24;
        switch (c.uint(0) & 0xffff) {
            SHMAT => {
                p.mm.opLock(p.io);
                defer p.mm.opUnlock(p.io);
                const r = shmat(p, @truncate(c.int(1)), c.a[4], c.uint(2));
                if (r < 0) return ret(r);
                // The address goes through `third`.
                try p.writeU32(c.a[3], @intCast(r));
                return ret(0);
            },
            SHMDT => {
                p.mm.opLock(p.io);
                defer p.mm.opUnlock(p.io);
                return try memCall(p, .shmdt, .{ .nr = c.nr, .a = .{ c.a[4], 0, 0, 0, 0, 0 } });
            },
            SHMGET => return ret(shmget(p, @truncate(c.int(1)), c.a[2], c.uint(3))),
            SHMCTL => return ret(try shmctl32(p, @truncate(c.int(1)), c.uint(2), c.a[4])),
            else => return ret(-E.NOSYS),
        }
    }

    /// shmctl with i386's structs: struct shmid64_ds is 84 bytes, its
    /// times and sizes 32-bit, after the same ipc64_perm; the info structs
    /// are unsigned longs.
    fn shmctl32(p: *Process, id: i32, cmd_in: u32, buf: u64) Err!i64 {
        const IPC_STAT = 2;
        const IPC_INFO = 3;
        const SHM_STAT = 13;
        const SHM_INFO = 14;
        const SHM_STAT_ANY = 15;
        const cmd = cmd_in & 0xff;
        switch (cmd) {
            IPC_INFO => {
                const v = [9]u32{ 0xffffffff, 1, 4096, 4096, 1 << 28, 0, 0, 0, 0 }; // shmmax, shmmin, shmmni, shmseg, shmall
                if (buf != 0) try p.writeMem(buf, std.mem.sliceAsBytes(&v));
                return 0;
            },
            SHM_INFO => {
                if (buf != 0) try p.writeMem(buf, &@as([24]u8, @splat(0)));
                return 0;
            },
            IPC_STAT, SHM_STAT, SHM_STAT_ANY => {
                var w: [112]u8 = undefined;
                sysvshm.lock();
                const sg = sysvshm.find(p.mm.engine, id) orelse {
                    sysvshm.unlock();
                    return -E.INVAL;
                };
                sysvshm.stat(sg, &w);
                sysvshm.unlock();
                var b: [84]u8 = @splat(0);
                @memcpy(b[0..24], w[0..24]);
                for ([_][2]usize{ .{ 36, 48 }, .{ 40, 56 }, .{ 48, 64 }, .{ 56, 72 }, .{ 64, 80 }, .{ 68, 84 }, .{ 72, 88 } }) |m| {
                    @memcpy(b[m[0]..][0..4], w[m[1]..][0..4]);
                }
                try p.writeMem(buf, &b);
                return if (cmd == IPC_STAT) 0 else id;
            },
            else => return shmctl(p, id, cmd_in, buf),
        }
    }
};

// Files.

fn pathArg(p: *Process, va: u64, buf: []u8) Err![:0]u8 {
    const path = try p.string(va, buf);
    // Linux's NAME_MAX: a longer name is ENAMETOOLONG wherever it is.
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |name| if (name.len > 255) return error.NameTooLong;
    return throughProcLink(p, path, buf) orelse path;
}

/// `path` with a leading /proc link that has more after it
/// (/proc/self/fd/N/name, /proc/self/cwd/name) replaced by the link's
/// target, so the rest is walked from the directory it names, as Linux
/// follows such a link. Claude Code makes its temp directories with
/// mkdir("/proc/self/fd/N/name") on a directory it opened O_PATH. Null
/// if `path` doesn't go through one. The target is the file's path now,
/// not the open file itself, so a directory renamed since it was opened
/// isn't followed.
fn throughProcLink(p: *Process, path: [:0]u8, buf: []u8) ?[:0]u8 {
    if (!std.mem.startsWith(u8, path, "/proc/")) return null;
    var i: usize = "/proc/".len;
    // The link is at most four elements deep: /proc/self/fd/N.
    var depth: usize = 0;
    while (depth < 4) : (depth += 1) {
        i = std.mem.indexOfScalarPos(u8, path, i, '/') orelse return null;
        if (procLink(p, path[0..i])) |target| {
            if (target.len == 0 or target[0] != '/') return null;
            // procLink's target is in name2_buf, which may be `buf`.
            var rest_buf: [4096]u8 = undefined;
            const rest = path[i..];
            if (rest.len > rest_buf.len) return null;
            @memcpy(rest_buf[0..rest.len], rest);
            const t = if (std.mem.eql(u8, target, "/")) "" else target;
            if (t.len + rest.len + 1 > buf.len) return null;
            std.mem.copyForwards(u8, buf[0..t.len], t);
            @memcpy(buf[t.len..][0..rest.len], rest_buf[0..rest.len]);
            buf[t.len + rest.len] = 0;
            return buf[0 .. t.len + rest.len :0];
        }
        i += 1;
    }
    return null;
}

/// Runs `f(path)` with relative paths walked from dirfd's directory.
fn at(dirfd: i32, path: [:0]const u8, comptime T: type, f: anytype, args: anytype) kern.Error!T {
    if (dirfd == AT_FDCWD or (path.len > 0 and path[0] == '/')) return @call(.auto, f, args);
    return kc.atDir(dirfd, T, f, args);
}

/// `at`, acting on a link in the path's last name instead of following
/// it (design/epoch-0/linux-symlinks.md).
fn atNoFollow(dirfd: i32, path: [:0]const u8, comptime T: type, f: anytype, args: anytype) kern.Error!T {
    if (dirfd == AT_FDCWD or (path.len > 0 and path[0] == '/')) return kc.noFollow(T, f, args);
    return kc.atDir(dirfd, T, kc.noFollow, .{ T, f, args });
}

fn setFlags(p: *Process, fd: i32, f: FdFlags) void {
    p.g.lockSpin();
    defer p.g.lock.unlock();
    p.g.fdflags.put(p.gpa, fd, f) catch {};
}

/// Whether any program has opened an O_PATH fd, so reads and writes look
/// for one (pathOnly) only once there's been one.
var path_opened: std.atomic.Value(bool) = .init(false);

/// Whether fd was opened O_PATH: it names its file for fstat, fchdir, and
/// the *at calls, and reads, writes, and lists nothing (EBADF), as on
/// Linux. It's open OREAD underneath (openAt).
/// Whether any program has opened a directory without O_DIRECTORY, so
/// reads look for one (`dirRead`).
var dir_opened: std.atomic.Value(bool) = .init(false);

/// Whether fd is a directory a read of is EISDIR (FdFlags.dir).
fn dirRead(p: *Process, fd: i32) bool {
    return fd >= 0 and dir_opened.load(.monotonic) and flagsOf(p, fd).dir;
}

fn pathOnly(p: *Process, fd: i32) bool {
    return fd >= 0 and path_opened.load(.monotonic) and flagsOf(p, fd).path;
}

fn flagsOf(p: *Process, fd: i32) FdFlags {
    p.g.lockSpin();
    defer p.g.lock.unlock();
    return p.g.fdflags.get(fd) orelse .{};
}

fn copyFlags(p: *Process, from: i32, to: i32) void {
    p.g.lockSpin();
    defer p.g.lock.unlock();
    if (p.g.fdflags.get(from)) |f| p.g.fdflags.put(p.gpa, to, f) catch {} else _ = p.g.fdflags.remove(to);
}

fn openAt(p: *Process, dirfd: i32, path_va: u64, flags: u32, mode: u32) Err!i64 {
    return openAtPath(p, dirfd, try pathArg(p, path_va, &p.name_buf), flags, mode);
}

/// openat2(2): `struct open_how` {flags, mode, resolve}, read as Linux's
/// copy_struct_from_user does (smaller than the first version is EINVAL,
/// and a larger one's extra bytes must be zero, or it's E2BIG). With no
/// resolve flags it's openat. RESOLVE_IN_ROOT, RESOLVE_BENEATH, and
/// RESOLVE_NO_SYMLINKS are served by `resolveAt`, which walks the path a
/// name at a time and opens what's left, a path with no links in it,
/// relative to dirfd: the kernel's own walk follows links from the
/// process's root and stops `..` only at a chroot's, and can't refuse a
/// link or an escape. FEX-Emu opens its x86 guest's files in the
/// guest's root this way, so that root's absolute links stay inside it.
fn openAt2(p: *Process, dirfd: i32, path_va: u64, how_va: u64, size: u64) Err!i64 {
    const ver0 = 24;
    if (size < ver0) return -E.INVAL;
    if (size > page) return -E.@"2BIG";
    var how: [ver0]u8 = undefined;
    try p.readMem(how_va, &how);
    if (size > ver0) {
        var rest: [64]u8 = undefined;
        var off: u64 = ver0;
        while (off < size) {
            const n: usize = @intCast(@min(size - off, rest.len));
            try p.readMem(how_va + off, rest[0..n]);
            if (std.mem.indexOfNone(u8, rest[0..n], &.{0}) != null) return -E.@"2BIG";
            off += n;
        }
    }
    const flags = std.mem.readInt(u64, how[0..8], .little);
    const mode = std.mem.readInt(u64, how[8..16], .little);
    const resolve = std.mem.readInt(u64, how[16..24], .little);
    if (flags >> 32 != 0 or resolve & ~resolve_known != 0) return -E.INVAL;
    // A mode only with O_CREAT or O_TMPFILE, and only permission bits.
    if (mode & ~@as(u64, 0o7777) != 0) return -E.INVAL;
    if (mode != 0 and flags & (O_CREAT | O_TMPFILE_BIT) == 0) return -E.INVAL;
    if (resolve & RESOLVE_BENEATH != 0 and resolve & RESOLVE_IN_ROOT != 0) return -E.INVAL;
    // Lookups served from the dentry cache alone: h9 has none, so the
    // caller retries without, as Linux tells it to when the cache misses.
    if (resolve & RESOLVE_CACHED != 0) return -E.AGAIN;
    // Whether a walk crosses a mount isn't something the namespace
    // tells a name at a time.
    if (resolve & RESOLVE_NO_XDEV != 0) return -E.INVAL;
    const raw = try p.string(path_va, &p.name_buf);
    if (raw.len == 0) return -E.NOENT;
    // /proc/self/fd/N, exe, cwd, and root are Linux's magic links, which
    // h9 serves here rather than as links: refused by name. Under
    // RESOLVE_IN_ROOT an absolute path names the root's own /proc.
    if (resolve & (RESOLVE_NO_MAGICLINKS | RESOLVE_BENEATH) != 0 and resolve & RESOLVE_IN_ROOT == 0 and magicLink(p, raw)) return -E.LOOP;
    if (resolve & (RESOLVE_IN_ROOT | RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS) == 0)
        return openAtPath(p, dirfd, try pathArg(p, path_va, &p.name_buf), @truncate(flags), @truncate(mode));
    var out: [4096 + 1]u8 = undefined;
    var e: i64 = 0;
    const rel = try resolveAt(p, dirfd, raw, resolve, flags & oNofollow(p.arch) != 0, &out, &e) orelse return e;
    return openAtPath(p, dirfd, rel, @truncate(flags), @truncate(mode));
}

const RESOLVE_NO_XDEV = 0x01;
const RESOLVE_NO_MAGICLINKS = 0x02;
const RESOLVE_NO_SYMLINKS = 0x04;
const RESOLVE_BENEATH = 0x08;
const RESOLVE_IN_ROOT = 0x10;
const RESOLVE_CACHED = 0x20;
const resolve_known: u64 = 0x3f;
/// O_TMPFILE without O_DIRECTORY, which is the same on every arch.
const O_TMPFILE_BIT: u64 = 0o20000000;

/// Whether path goes through one of the calling process's /proc magic
/// links: /proc/self/fd/N, exe, cwd, or root, by any of its names.
fn magicLink(p: *Process, path: []const u8) bool {
    const r = procSelf(p, path) orelse return false;
    const first = r[0 .. std.mem.indexOfScalar(u8, r, '/') orelse r.len];
    if (std.mem.eql(u8, first, "exe") or std.mem.eql(u8, first, "cwd") or std.mem.eql(u8, first, "root")) return true;
    return std.mem.eql(u8, first, "fd") and r.len > "fd/".len;
}

/// path resolved against dirfd for openat2's RESOLVE_ flags, a name at a
/// time, into `out`: each name is checked for a link with the kernel's
/// readlink, and a link's target replaces it. `..` pops a name, and
/// never goes above dirfd: with RESOLVE_IN_ROOT it stays there, as at a
/// chroot's root, and with RESOLVE_BENEATH it's EXDEV, as are an absolute
/// path and an absolute link. An absolute link under RESOLVE_IN_ROOT
/// starts again from dirfd. RESOLVE_NO_SYMLINKS makes any link ELOOP, and
/// more than 40 links is ELOOP, as on Linux. A last name that's a link is
/// left for the open when `nofollow` (O_NOFOLLOW), which is then ELOOP.
/// The result names no links, so the kernel's walk from dirfd follows
/// none; it's "." for dirfd itself. Null, with the errno in `e`, for a
/// path the flags refuse.
fn resolveAt(p: *Process, dirfd: i32, path: []const u8, resolve: u64, nofollow: bool, out: *[4096 + 1]u8, e: *i64) Err!?[:0]const u8 {
    const beneath = resolve & RESOLVE_BENEATH != 0;
    if (beneath and path[0] == '/') {
        e.* = -E.XDEV;
        return null;
    }
    // What's left to walk, which a link's target goes in front of.
    var pend_buf: [4096]u8 = undefined;
    @memcpy(pend_buf[0..path.len], path);
    var pend: []u8 = pend_buf[0..path.len];
    var len: usize = 0;
    var links: usize = 0;
    while (pend.len > 0) {
        const slash = std.mem.indexOfScalar(u8, pend, '/');
        const name = if (slash) |i| pend[0..i] else pend;
        const rest = if (slash) |i| pend[i + 1 ..] else pend[pend.len..];
        if (name.len == 0 or std.mem.eql(u8, name, ".")) {
            pend = rest;
            continue;
        }
        if (std.mem.eql(u8, name, "..")) {
            if (len == 0) {
                if (beneath) {
                    e.* = -E.XDEV;
                    return null;
                }
            } else len = std.mem.lastIndexOfScalar(u8, out[0..len], '/') orelse 0;
            pend = rest;
            continue;
        }
        const prev = len;
        if (len > 0) {
            out[len] = '/';
            len += 1;
        }
        if (len + name.len >= out.len) return error.NameTooLong;
        @memcpy(out[len..][0..name.len], name);
        len += name.len;
        out[len] = 0;
        const last = std.mem.indexOfNone(u8, rest, "/") == null;
        if (last and nofollow) {
            pend = rest;
            continue;
        }
        const cur: [:0]const u8 = out[0..len :0];
        const target = at(dirfd, cur, []u8, kern.readlink, .{ cur, &p.name2_buf }) catch {
            pend = rest;
            continue;
        };
        if (resolve & RESOLVE_NO_SYMLINKS != 0) {
            e.* = -E.LOOP;
            return null;
        }
        links += 1;
        if (links > 40) {
            e.* = -E.LOOP;
            return null;
        }
        if (target.len > 0 and target[0] == '/') {
            if (beneath) {
                e.* = -E.XDEV;
                return null;
            }
            len = 0;
        } else len = prev;
        // pend becomes target/rest: rest moves to its place in pend_buf
        // (it's in pend_buf itself), then the target goes in front.
        const n = target.len + 1 + rest.len;
        if (n > pend_buf.len) return error.NameTooLong;
        const from = @intFromPtr(rest.ptr) - @intFromPtr(&pend_buf);
        const to = target.len + 1;
        if (to > from) std.mem.copyBackwards(u8, pend_buf[to..n], rest) else std.mem.copyForwards(u8, pend_buf[to..n], rest);
        @memcpy(pend_buf[0..target.len], target);
        pend_buf[target.len] = '/';
        pend = pend_buf[0..n];
    }
    if (len == 0) {
        out[0] = '.';
        len = 1;
    }
    out[len] = 0;
    return out[0..len :0];
}

fn openAtPath(p: *Process, dirfd: i32, path_in: [:0]const u8, flags: u32, mode: u32) Err!i64 {
    var path: [:0]const u8 = path_in;
    if (path.len == 0) return -E.NOENT;
    // /dev/tty is the session's pty when it has one, and the console
    // otherwise (design/epoch-0/linux-pty.md).
    var tty_buf: [32]u8 = undefined;
    if (std.mem.eql(u8, path, "/dev/tty")) {
        if (kc.ptyBySid(p.sid)) |n| {
            path = std.fmt.bufPrintSentinel(&tty_buf, pty_dev ++ "/{d}", .{n}, 0) catch unreachable;
        } else if (!p.console_tty) {
            // No controlling terminal: the console isn't one either.
            return -E.NXIO;
        }
    }
    // /proc/self/fd/N is the file fd N has, which may be gone from its
    // directory or a pipe: it opens as fd N's dup (#d), as /dev/fd/N
    // does, not by walking its target's name (design/epoch-0/linux-symlinks.md).
    if (dirfd == AT_FDCWD or path[0] == '/') if (procFd(p, path)) |n| {
        path = std.fmt.bufPrintSentinel(&tty_buf, "#d/{d}", .{n}, 0) catch unreachable;
    };
    var exe_buf: [256 + 1]u8 = undefined;
    if (dirfd == AT_FDCWD or path[0] == '/') if (procExe(p, path, &exe_buf)) |exe| {
        path = exe;
    };
    var omode: c_int = switch (flags & O_ACCMODE) {
        0 => kern.OREAD,
        1 => kern.OWRITE,
        else => kern.ORDWR,
    };
    if (flags & O_PATH != 0) omode = kern.OREAD;
    if (flags & O_TRUNC != 0 and flags & O_ACCMODE != 0) omode |= OTRUNC;
    if (flags & O_CLOEXEC != 0) omode |= OCEXEC;
    const want_dir = flags & oDirectory(p.arch) != 0;
    // A running program's file opened for writing is ETXTBSY (`busy`):
    // opened without OTRUNC first, so a refused open truncates nothing.
    const guard = flags & O_ACCMODE != 0 and flags & O_PATH == 0 and busy.any();
    const trunc = guard and omode & OTRUNC != 0;
    const fd: u31 = blk: {
        // O_NOFOLLOW opens a link as itself, which is ELOOP; with O_PATH
        // it's followed, as before.
        const nofollow = flags & oNofollow(p.arch) != 0 and flags & O_PATH == 0;
        const opened = if (nofollow)
            atNoFollow(dirfd, path, u31, kern.open, .{ path, if (trunc) omode & ~@as(c_int, OTRUNC) else omode })
        else
            at(dirfd, path, u31, kern.open, .{ path, if (trunc) omode & ~@as(c_int, OTRUNC) else omode });
        if (opened) |fd| {
            if (flags & O_CREAT != 0 and flags & O_EXCL != 0) {
                kern.close(fd) catch {};
                return -E.EXIST;
            }
            if (guard and busy.has(fd)) {
                kern.close(fd) catch {};
                return -E.TXTBSY;
            }
            if (trunc) {
                if (fileKey(fd)) |k| if (kern.fsetattr(fd, kern.Attr.size_bit, &.{ .size = 0 })) |_| {
                    _ = file_writes.fetchAdd(1, .monotonic);
                    shmfile.truncated(k, 0);
                    pagecache.changed(k);
                    break :blk fd;
                } else |_| {};
                // Not a regular file, or one whose server won't take a
                // length: open it again with OTRUNC, as without the guard.
                kern.close(fd) catch {};
                break :blk at(dirfd, path, u31, kern.open, .{ path, omode }) catch return kerr();
            }
            break :blk fd;
        } else |_| {
            const e = kerr();
            if (flags & O_CREAT == 0 or e != -E.NOENT) {
                // A directory opened for writing is EISDIR.
                if (e == -E.ACCES or e == -E.PERM) if (flags & O_ACCMODE != 0) if (isDir(p, dirfd, path)) return -E.ISDIR;
                return e;
            }
            const perm = mode & 0o777 & ~p.umask;
            // A dangling link is followed: the create makes its target,
            // as on Linux, unless O_EXCL or O_NOFOLLOW asks for the name
            // itself (which is EEXIST).
            var cpath = path;
            var lbufs: [2][4096]u8 = undefined;
            var hops: usize = 0;
            if (flags & O_EXCL == 0 and !nofollow) while (hops < 8) : (hops += 1) {
                var tb: [4096]u8 = undefined;
                const t = at(dirfd, cpath, []u8, kern.readlink, .{ cpath, &tb }) catch break;
                const out = &lbufs[hops % 2];
                cpath = if (t.len > 0 and t[0] == '/')
                    std.fmt.bufPrintSentinel(out, "{s}", .{t}, 0) catch return -E.NAMETOOLONG
                else if (std.mem.lastIndexOfScalar(u8, cpath, '/')) |i|
                    std.fmt.bufPrintSentinel(out, "{s}/{s}", .{ cpath[0..i], t }, 0) catch return -E.NAMETOOLONG
                else
                    std.fmt.bufPrintSentinel(out, "{s}", .{t}, 0) catch return -E.NAMETOOLONG;
            };
            if (hops == 8) return -E.LOOP;
            break :blk at(dirfd, cpath, u31, kern.create, .{ cpath, omode & ~@as(c_int, OTRUNC), perm }) catch return kerr();
        }
    };
    // A directory opened to read, as os.ReadFile opens anything, reads
    // as EISDIR (`dirRead`); opendir's O_DIRECTORY ones list with getdents.
    var read_dir = false;
    if (want_dir or flags & (O_ACCMODE | O_PATH) == 0 or flags & O_ACCMODE != 0) {
        const info = kc.fdInfo(fd) catch {
            kern.close(fd) catch {};
            return -E.BADF;
        };
        read_dir = info.dir and !want_dir and flags & (O_ACCMODE | O_PATH) == 0;
        if (want_dir and !info.dir) {
            kern.close(fd) catch {};
            return -E.NOTDIR;
        }
    }
    // A FIFO's file is never kept open: the fd joins the FIFO's pipe
    // instead, waiting for the other end (design/epoch-0/linux-fifo.md).
    if (flags & O_PATH == 0 and kc.isFifo(fd)) {
        const m: c_int = switch (flags & O_ACCMODE) {
            0 => kern.OREAD,
            1 => kern.OWRITE,
            else => kern.ORDWR,
        };
        kc.fifoJoin(fd, m, flags & O_NONBLOCK != 0) catch {
            const e = if (std.mem.eql(u8, kern.errstr(), "no reader")) -E.NXIO else kerr();
            kern.close(fd) catch {};
            return e;
        };
    }
    p.fdClosed(fd);
    const dsync = flags & O_PATH == 0 and flags & O_DSYNC != 0;
    if (dsync) sync_opened.store(true, .monotonic);
    if (flags & O_PATH != 0) path_opened.store(true, .monotonic);
    if (read_dir) dir_opened.store(true, .monotonic);
    if (flags & (O_APPEND | O_NONBLOCK | O_PATH) != 0 or dsync or read_dir) setFlags(p, fd, .{
        .dir = read_dir,
        .append = flags & O_APPEND != 0,
        .nonblock = flags & O_NONBLOCK != 0,
        .path = flags & O_PATH != 0,
        .dsync = dsync,
        .sync = dsync and flags & O_SYNC == O_SYNC,
    });
    if (flags & (O_NOCTTY | O_PATH) == 0) ptyOpened(p, fd);
    return fd;
}

var memfd_seq: std.atomic.Value(u32) = .init(0);

/// memfd_create: a file in the machine's private /dev/shm (or /tmp
/// without one), opened and then removed, so it lives in memory until
/// its last close, as Linux's does. WebKit makes its shared memory with
/// it, and GTK and Mesa their buffers. Seals are accepted and not kept.
fn memfdCreate(p: *Process, flags: u32) Err!i64 {
    const MFD_CLOEXEC = 1;
    const MFD_ALLOW_SEALING = 2;
    const MFD_NOEXEC_SEAL = 8;
    const MFD_EXEC = 0x10;
    const OEXCL = 0x1000;
    if (flags & ~@as(u32, MFD_CLOEXEC | MFD_ALLOW_SEALING | MFD_NOEXEC_SEAL | MFD_EXEC) != 0) return -E.INVAL;
    var omode: c_int = kern.ORDWR;
    if (flags & MFD_CLOEXEC != 0) omode |= OCEXEC;
    const dirs = [_][]const u8{ "/dev/shm", "/tmp" };
    for (dirs) |d| {
        var b: [96]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&b, "{s}/.memfd.{d}.{d}", .{ d, p.tgid(), memfd_seq.fetchAdd(1, .monotonic) }, 0) catch unreachable;
        const fd = kern.create(path, omode | OEXCL, 0o600) catch continue;
        kern.remove(path) catch {};
        p.fdClosed(fd);
        return fd;
    }
    return kerr();
}

fn isDir(p: *Process, dirfd: i32, path: [:0]const u8) bool {
    var b: [512]u8 = undefined;
    const n = at(dirfd, path, usize, kern.stat, .{ path, &b }) catch return false;
    _ = p;
    const d, _ = attr.Dir.parse(b[0..n]) orelse return false;
    return d.mode & DMDIR != 0;
}

const Dir = enum { read, write };

fn rw(p: *Process, fd: i32, buf: u64, len_in: u64, off: i64, comptime dir: Dir) Err!i64 {
    if (pathOnly(p, fd)) return -E.BADF;
    if (dir == .read and dirRead(p, fd)) return -E.ISDIR;
    // A read of a stream socket stops at a message that passes fds, and
    // the read that starts at it takes them (SCM_RIGHTS).
    // A read that was already waiting when the fds were sent still takes
    // them, so the count is kept whenever a batch is waiting at the end.
    if (dir == .read and off == -1 and fd >= 0) if (scmReadKey(fd)) |key| {
        const len = if (scm_live.load(.monotonic) > 0) scmClamp(key, fd, len_in) else len_in;
        const r = try rwOne(p, fd, buf, len, off, dir);
        if (r > 0 and scm_live.load(.monotonic) > 0) scmConsumed(p, key, fd, @intCast(r));
        if (r > 0 and nlq_live.load(.monotonic) > 0) nlqConsumed(key, @intCast(r));
        return r;
    };
    return rwOne(p, fd, buf, len_in, off, dir);
}

fn rwOne(p: *Process, fd: i32, buf: u64, len_in: u64, off: i64, comptime dir: Dir) Err!i64 {
    if (fd < 0) return -E.BADF;
    const len = @min(len_in, 0x7ffff000);
    p.mm.touch(buf, len, dir == .read) catch return -E.FAULT;
    // O_NONBLOCK, and reads and writes on sockets that a signal can
    // interrupt (design/epoch-0/linux-net.md): ask first, for the devices
    // that can block. A file is always ready.
    var is_pipe = false;
    var pipe_nb = false;
    var is_pty = false;
    if (off == -1) if (kc.fdInfo(fd) catch null) |info| {
        // A socket from a mounted /net is read as recv reads it, once its
        // server says it won't wait, and written as send writes.
        if (info.dc == 'M' and !info.dir) if (sockOf(p, fd)) |so| if (so.conv & conv_remote != 0) return remoteRw(p, fd, so.s, buf, len, dir);
        if (dir == .read and info.dc == ev_dc) {
            if (sigfdOf(p, info.qpath) != null) return sigfdRead(p, fd, info.qpath, buf, len);
        }
        // A Unix socket's fd is a pipe end only once it's connected.
        if (info.dc == '|') if (unixOf(p, fd)) |u| {
            if (u.state != .connected) return -E.NOTCONN;
            // A netlink write is a request (busybox ip writes them).
            if (dir == .write and u.netlink) {
                const tmp = p.gpa.alloc(u8, @min(len, 1 << 16)) catch return -E.NOMEM;
                defer p.gpa.free(tmp);
                try p.readMem(buf, tmp);
                return netlinkSend(p, fd, tmp);
            }
        };
        // A Plan 9 pipe keeps write boundaries, so an empty write would
        // reach the reader as an end of file. On Linux it does nothing.
        if (dir == .write and len == 0 and info.dc == '|') return 0;
    };
    var pty_master = false;
    if (off == -1 and len > 0) if (kc.fdInfo(fd) catch null) |info| switch (info.dc) {
        '|', 'I', 'y', ev_dc, pty_dc => {
            if (info.dc == pty_dc and !info.dir) {
                is_pty = true;
                pty_master = info.qpath & 0xf == pty_qmaster;
            }
            const want: u32 = if (dir == .read) kc.POLLIN else kc.POLLOUT;
            is_pipe = info.dc == '|' and !info.dir;
            const vmin0 = if (dir == .read and info.dc == 'y') consoleReadWait(p) else if (dir == .read and is_pty and !pty_master) ptyReadWait(fd) else null;
            if (vmin0) |ms| {
                // VMIN 0: no input within VTIME is a read of 0 bytes.
                if (ms == 0) {
                    const r = kc.fdReady(fd, want) orelse return -E.BADF;
                    if (r & (want | kc.POLLHUP | kc.POLLERR) == 0) return 0;
                } else {
                    var pf = [1]kc.PollFd{.{ .fd = fd, .events = @intCast(want), .revents = 0 }};
                    const n = kc.poll(&pf, ms, null) catch return -E.INTR;
                    if (n == 0) return 0;
                }
            } else if (flagsOf(p, fd).nonblock) {
                // A pipe's read takes what's there in one step below: asking
                // first and then reading races another reader (#276).
                if (is_pipe and dir == .read) pipe_nb = true else {
                    const r = kc.fdReady(fd, want) orelse return -E.BADF;
                    if (r & (want | kc.POLLHUP | kc.POLLERR) == 0) return -E.AGAIN;
                }
            } else if (info.dc == 'I' and !info.dir and info.qpath & 0xf == ip_qdata) {
                const w = waitReady(fd, want);
                if (w < 0) return w;
            }
        },
        else => {},
    };
    if (dir == .write and off == -1 and flagsOf(p, fd).append) _ = kern.seek(@intCast(fd), 0, 2) catch {};
    if (len == 0) {
        // A real address: `&.{}` isn't one, and a host file's write(2)
        // can fail an empty write with EFAULT for it (Go's os.WriteFile
        // of nothing, which `go mod download` makes).
        var none: [1]u8 = undefined;
        const n = switch (dir) {
            .read => kern.pread(@intCast(fd), none[0..0], off),
            .write => kern.pwrite(@intCast(fd), none[0..0], off),
        } catch return kerr();
        return @intCast(n);
    }
    const file = if (is_pipe) null else fileKey(fd);
    if (dir == .read and off >= 0 and len <= read_cache_max) if (file) |k| {
        if (cachedRead(p, fd, k, buf, len, @intCast(off))) |r| return r;
    };
    // A pin resolves the buffer to one contiguous host slice and holds the
    // pages behind it across the kernel call, so another thread's munmap,
    // mremap, or exit can't free the memory under a blocking read or write
    // into it (a use-after-free).
    if (p.mm.pin(buf, len, dir == .read)) |pinned| {
        var pn = pinned;
        defer p.mm.unpin(&pn);
        const s = pn.s;
        if (dir == .write and (is_pipe or is_pty)) return pipeWrite(p, fd, s);
        if (dir == .read and pipe_nb) {
            const r = pipeReadNow(p, fd, s);
            if (r > 0) p.mm.as.hostWrote(s[0..@intCast(r)]);
            return r;
        }
        var n = switch (dir) {
            .read => kern.pread(@intCast(fd), s, off),
            .write => kern.pwrite(@intCast(fd), s, off),
        } catch return kerr();
        // A master reads EIO once its slave has closed (design/epoch-0/linux-pty.md).
        if (dir == .read and n == 0 and pty_master) return -E.IO;
        if (dir == .read and is_pipe) n = pipeMore(p, fd, s, n);
        // The kernel wrote guest memory: what was decoded from it goes.
        if (dir == .read) p.mm.as.hostWrote(s[0..n]);
        if (dir == .read and is_pipe) return @intCast(n);
        if (file) |k| fileIo(fd, k, off, s[0..n], dir);
        return @intCast(n);
    }
    // Through a bounce buffer from the host heap, which --memory doesn't
    // count, so it's at most `bounce_max` (#384). A read or write up to
    // that is one kernel call, as message boundaries on pipes and
    // directory reads need. A longer one goes in pieces: a file's until
    // one comes up short, a pipe's or a device's as Linux would write
    // it, and a read of anything but a file takes one piece, a short
    // read. A message socket's write is one message, and one longer than
    // the bounce is EMSGSIZE, as Linux's is past its send buffer.
    const msg = if (unixOf(p, fd)) |u| u.stype != SOCK_STREAM else false;
    if (dir == .write and msg and len > bounce_max) return -E.MSGSIZE;
    const tmp = p.gpa.alloc(u8, @min(len, bounce_max)) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    var done: u64 = 0;
    while (done < len) {
        const dst = buf + done;
        const piece = tmp[0..@intCast(@min(len - done, tmp.len))];
        const pos: i64 = if (off >= 0) off + @as(i64, @intCast(done)) else off;
        const r: i64 = switch (dir) {
            .read => r: {
                if (pipe_nb) {
                    const r = pipeReadNow(p, fd, piece);
                    if (r > 0) p.mm.copy(dst, piece[0..@intCast(r)], true) catch return -E.FAULT;
                    break :r r;
                }
                var n = kern.pread(@intCast(fd), piece, pos) catch break :r kerr();
                if (n == 0 and pty_master and done == 0) return -E.IO;
                if (is_pipe) n = pipeMore(p, fd, piece, n);
                if (file) |k| fileIo(fd, k, pos, piece[0..n], .read);
                p.mm.copy(dst, piece[0..n], true) catch return -E.FAULT;
                break :r @intCast(n);
            },
            .write => r: {
                p.mm.copy(dst, piece, false) catch return -E.FAULT;
                if (is_pipe or is_pty) break :r pipeWrite(p, fd, piece);
                const n = kern.pwrite(@intCast(fd), piece, pos) catch break :r kerr();
                if (file) |k| fileIo(fd, k, pos, piece[0..n], .write);
                break :r @intCast(n);
            },
        };
        if (r < 0) return if (done > 0) @intCast(done) else r;
        done += @intCast(r);
        if (r < piece.len) break;
        if (dir == .read and file == null) break;
    }
    return @intCast(done);
}

/// The most a read or write takes through a host bounce buffer at a
/// time, when its guest buffer can't be pinned (`rwOne`).
const bounce_max = 1 << 20;

/// A write to a pipe, as Linux counts it. A Plan 9 pipe queues a block
/// of up to 64 KB and only then waits for room (qbwrite), so a note
/// that interrupts the wait, such as Go's SIGURG preemption, fails a
/// write whose data is already in the pipe, and a program that retries
/// on EINTR writes it twice. Here each block is written on its own, and
/// one that's interrupted counts as written: Linux returns the bytes
/// written so far, and EINTR only when there were none, and there
/// always are. A message socket's write stays one kernel write, to keep
/// its boundary.
fn pipeWrite(p: *Process, fd: i32, s: []const u8) i64 {
    const atomic = 64 << 10;
    const msg = if (unixOf(p, fd)) |u| u.stype != SOCK_STREAM else false;
    // O_NONBLOCK: what fits now. The ordinary write below queues a whole
    // chunk and then waits for the reader to take it down to the limit,
    // where nothing wakes it if the reader never comes, not even another
    // thread's close of the fd: Go's poller parks on EAGAIN and counts on
    // that close to wake it (TestClosedPipeRaceWrite).
    if (!msg and flagsOf(p, fd).nonblock) switch (kc.pipeTryWrite(fd, s) catch return kerr()) {
        .n => |n| return @intCast(n),
        .again => return -E.AGAIN,
        .not_pipe => {},
    };
    var done: usize = 0;
    while (done < s.len) {
        const chunk = s[done..if (msg) s.len else @min(s.len, done + atomic)];
        const n = kern.pwrite(@intCast(fd), chunk, -1) catch {
            if (std.mem.eql(u8, kern.errstr(), "interrupted")) return @intCast(done + chunk.len);
            return if (done > 0) @intCast(done) else kerr();
        };
        done += n;
        if (msg or n < chunk.len) break;
    }
    return @intCast(done);
}

/// Bumped by every write and truncate through the Linux layer, which
/// invalidates every read cache (`cachedRead`).
var file_writes: @import("../../web.zig").Atomic(u64) = .init(0);

/// A regular file's lock and mapping key, or null for anything else.
fn fileKey(fd: i32) ?locks.Key {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dir) return null;
    return switch (info.dc) {
        'U', 'M', 'O' => lockKey(info),
        else => null,
    };
}

/// After a read or write of `data` on a file: shared mappings of it see
/// the write, or are what the read returns (shmfile.zig).
fn fileIo(fd: i32, key: locks.Key, off: i64, data: []u8, dir: Dir) void {
    if (dir == .write) {
        _ = file_writes.fetchAdd(1, .monotonic);
        pagecache.changed(key);
    }
    if (data.len == 0 or !shmfile.mapped(key)) return;
    const pos: u64 = if (off >= 0) @intCast(off) else blk: {
        const cur = kern.seek(@intCast(fd), 0, 1) catch return;
        break :blk @intCast(@max(cur - @as(i64, @intCast(data.len)), 0));
    };
    switch (dir) {
        .read => shmfile.read(key, pos, data),
        .write => shmfile.wrote(key, pos, data),
    }
}

/// pread64s this small read ahead, through a per-fd cache: a database
/// reading page by page (SQLite) makes one kernel read per `read_cache`
/// bytes instead of one per page.
const read_cache_max = 16 << 10;
const read_cache = 128 << 10;
/// How long cached bytes are trusted with nothing in the Linux layer
/// changing (a write, a truncate, a lock taken or dropped): writers it
/// doesn't see, 9front programs or the host, show within this.
const read_cache_ns = std.time.ns_per_s;

pub const ReadCache = struct {
    mu: std.Io.Mutex,
    key: locks.Key = undefined,
    /// file_writes and the lock table's generation when filled.
    writes: u64,
    locks: u64,
    filled_ns: i64,
    off: u64,
    len: usize,
    /// The read stopped short: the file ends at off+len.
    eof: bool,
    buf: [read_cache]u8,
};

/// Serves a pread64 from fd's read cache, filling it if it doesn't hold
/// [off, off+len). Null to read the usual way. A cache stays with its fd
/// number for the group's life: one opened on another file there fails
/// the key check.
fn cachedRead(p: *Process, fd: i32, key: locks.Key, buf: u64, len: u64, off: u64) ?i64 {
    if (shmfile.mapped(key)) return null;
    const g = p.g;
    g.lockSpin();
    const rc = g.rcaches.get(fd) orelse blk: {
        const c = p.gpa.create(ReadCache) catch {
            g.lock.unlock();
            return null;
        };
        c.mu = .init;
        c.len = 0;
        g.rcaches.put(p.gpa, fd, c) catch {
            p.gpa.destroy(c);
            g.lock.unlock();
            return null;
        };
        break :blk c;
    };
    g.lock.unlock();
    rc.mu.lockUncancelable(p.io);
    defer rc.mu.unlock(p.io);
    const writes = file_writes.load(.monotonic);
    const lgen = locks.gen();
    const now = kern.monoNs();
    const fresh = rc.len > 0 and std.meta.eql(rc.key, key) and rc.writes == writes and rc.locks == lgen and now - rc.filled_ns < read_cache_ns;
    if (!(fresh and off >= rc.off and (off + len <= rc.off + rc.len or (rc.eof and off <= rc.off + rc.len)))) {
        // Refill from the page holding off.
        const base = off - off % 4096;
        rc.len = 0;
        const n = kern.pread(@intCast(fd), &rc.buf, @intCast(base)) catch return null;
        rc.key = key;
        rc.writes = writes;
        rc.locks = lgen;
        rc.filled_ns = now;
        rc.off = base;
        rc.len = n;
        rc.eof = n < rc.buf.len;
        if (off >= base + n) return 0;
    }
    const lo: usize = @intCast(off - rc.off);
    const n: usize = @intCast(@min(len, rc.len - lo));
    p.mm.copy(buf, rc.buf[lo..][0..n], true) catch return -E.FAULT;
    return @intCast(n);
}

/// A Linux pipe read takes everything queued, where a 9front one stops
/// at a write's boundary: read on while more is queued and there's room.
/// A datagram or seqpacket socket's read takes one message, as on Linux:
/// WebKit's IPC reads two messages run together as one and drops the
/// second.
fn pipeMore(p: *Process, fd: i32, buf: []u8, n_in: usize) usize {
    var n = n_in;
    if (n > 0 and n < buf.len) if (unixOf(p, fd)) |u| if (u.stype != SOCK_STREAM) return n;
    // Taken without waiting: another thread reading the same pipe can
    // empty it between a check and a read, which then waits (#276).
    while (n > 0 and n < buf.len) {
        const m = switch (kc.pipeTryRead(fd, buf[n..]) catch break) {
            .n => |m| m,
            .again, .not_pipe => break,
        };
        if (m == 0) break;
        n += m;
    }
    return n;
}

/// An O_NONBLOCK read of pipe end fd into `buf`: what's there now, with
/// more gathered as `pipeMore` does, 0 at end of file, or -EAGAIN.
fn pipeReadNow(p: *Process, fd: i32, buf: []u8) i64 {
    const n = switch (kc.pipeTryRead(fd, buf) catch return kerr()) {
        .n => |m| m,
        .again => return -E.AGAIN,
        .not_pipe => kern.pread(@intCast(fd), buf, -1) catch return kerr(),
    };
    return @intCast(pipeMore(p, fd, buf, n));
}

fn rwv(p: *Process, fd: i32, iov: u64, cnt: u64, off_in: i64, comptime dir: Dir) Err!i64 {
    if (pathOnly(p, fd)) return -E.BADF;
    if (cnt > 1024) return -E.INVAL;
    if (off_in == -1 and cnt > 1) if (try msgSockRwv(p, fd, iov, cnt, dir)) |r| return r;
    var total: i64 = 0;
    var off = off_in;
    // A read goes on to the next buffer only from a file: from a pipe,
    // the console or a socket it would wait for more after filling one,
    // and Linux's readv returns what's there. Zig's test runner reads its
    // 8-byte request into the first of two buffers, and waited forever.
    var stream: ?bool = null;
    var i: u64 = 0;
    while (i < cnt) : (i += 1) {
        const base, const len = try p.iovec(iov, i);
        if (len == 0) continue;
        if (dir == .read and total > 0) {
            if (stream == null) stream = if (kc.fdInfo(fd)) |info| switch (info.dc) {
                'U', 'O' => false,
                // A file, unless it's a socket from a mounted /net.
                'M' => kc.rconvId(fd) != null,
                else => true,
            } else |_| true;
            if (stream.?) break;
        }
        const n = try rw(p, fd, base, len, off, dir);
        if (n < 0) return if (total > 0) total else n;
        total += n;
        if (off != -1) off += n;
        if (@as(u64, @intCast(n)) < len) break;
    }
    return total;
}

/// readv, writev, sendmsg, and recvmsg with several buffers on a
/// datagram or seqpacket Unix socket: one message, gathered into one
/// pipe write or scattered from one pipe read, since a pipe write per
/// buffer would send each as its own message (WebKit's IPC sends a
/// header and a body as two buffers of one message). Null for any other
/// fd, to go buffer by buffer.
fn msgSockRwv(p: *Process, fd: i32, iov: u64, cnt: u64, comptime dir: Dir) Err!?i64 {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dc != '|' or info.dir) return null;
    const u = unixOf(p, fd) orelse return null;
    if (u.stype == SOCK_STREAM or u.netlink) return null;
    if (u.state != .connected) return -E.NOTCONN;
    const total = try p.iovTotal(iov, cnt);
    const max = 4 << 20;
    if (total > max) return -E.MSGSIZE;
    if (total == 0) return null;
    const tmp = p.gpa.alloc(u8, @intCast(total)) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    const want: u32 = if (dir == .read) kc.POLLIN else kc.POLLOUT;
    if (flagsOf(p, fd).nonblock) {
        const r = kc.fdReady(fd, want) orelse return -E.BADF;
        if (r & (want | kc.POLLHUP | kc.POLLERR) == 0) return -E.AGAIN;
    }
    switch (dir) {
        .write => {
            // The iovecs are read again: another thread may have changed
            // them since the sum, so each is clamped to what's left.
            var o: usize = 0;
            var i: u64 = 0;
            while (i < cnt and o < tmp.len) : (i += 1) {
                const base, const len = try p.iovec(iov, i);
                const l: usize = @intCast(@min(len, tmp.len - o));
                if (l == 0) continue;
                p.mm.copy(base, tmp[o..][0..l], false) catch return -E.FAULT;
                o += l;
            }
            return pipeWrite(p, fd, tmp[0..o]);
        },
        .read => {
            const key = scmKey(info.qpath, false);
            const len = if (scm_live.load(.monotonic) > 0) scmClamp(key, fd, total) else total;
            const n = kern.pread(@intCast(fd), tmp[0..@intCast(len)], -1) catch return kerr();
            if (n > 0 and scm_live.load(.monotonic) > 0) scmConsumed(p, key, fd, n);
            var o: usize = 0;
            var i: u64 = 0;
            while (i < cnt and o < n) : (i += 1) {
                const base, const l0 = try p.iovec(iov, i);
                const l = @min(@as(usize, @intCast(l0)), n - o);
                if (l == 0) continue;
                p.mm.copy(base, tmp[o..][0..l], true) catch return -E.FAULT;
                o += l;
            }
            return @intCast(n);
        },
    }
}

/// sendfile; on i386 its offset is a 32-bit off_t unless it's sendfile64.
fn sendfile(p: *Process, out: i32, in: i32, offp: u64, count: u64, off32: bool) Err!i64 {
    if (out < 0 or in < 0) return -E.BADF;
    // Linux refuses an O_APPEND destination (do_splice_direct), and
    // callers fall back to read and write; xfer would write at the fd's
    // offset, over the start of the file. busybox's cat sendfiles, so
    // `cat a >> b` overwrote b's first bytes, and configure scripts'
    // `cat >>confdefs.h <<EOF` corrupted their headers.
    if (flagsOf(p, out).append) return -E.INVAL;
    var off: i64 = -1;
    if (offp != 0) off = if (off32) @as(i32, @bitCast(try p.readU32(offp))) else @bitCast(try p.readU64(offp));
    if (off < -1 or (offp != 0 and off < 0)) return -E.INVAL;
    const r = xfer(p, .{ .fd = in, .off = if (offp != 0) &off else null }, .{ .fd = out, .nonblock = flagsOf(p, out).nonblock }, count);
    if (offp != 0) {
        if (off32) try p.writeU32(offp, @truncate(@as(u64, @bitCast(off)))) else try p.writeU64(offp, @bitCast(off));
    }
    return r;
}

/// A Linux pipe's capacity, and the most F_SETPIPE_SZ gives
/// (/proc/sys/fs/pipe-max-size's default).
const pipe_size = 64 << 10;
const pipe_max_size = 1 << 20;

const SPLICE_F_NONBLOCK = 2;

/// splice: one end a pipe, the other a pipe, a socket, or a file, which
/// an offset pointer may name a position in. The bytes go through a
/// buffer in h9 (xfer); SPLICE_F_NONBLOCK makes the pipe and a socket
/// not wait, as Linux's socket splice reads with MSG_DONTWAIT, and
/// either side's O_NONBLOCK does too. Go's os.File.ReadFrom
/// and net's copies splice a socket into a pipe and the pipe on into a
/// file or a socket.
fn splice(p: *Process, in: i32, offin_p: u64, out: i32, offout_p: u64, count: u64, flags: u32) Err!i64 {
    if (in < 0 or out < 0) return -E.BADF;
    if (flags & ~@as(u32, 0xf) != 0) return -E.INVAL;
    const in_pipe = isPipe(p, in) orelse return -E.BADF;
    const out_pipe = isPipe(p, out) orelse return -E.BADF;
    if (!in_pipe and !out_pipe) return -E.INVAL;
    if ((in_pipe and offin_p != 0) or (out_pipe and offout_p != 0)) return -E.SPIPE;
    if (in_pipe and out_pipe and samePipe(in, out)) return -E.INVAL;
    // As sendfile: Linux refuses a file opened O_APPEND (do_splice).
    if (!out_pipe and flagsOf(p, out).append) return -E.INVAL;
    if (count == 0) return 0;
    const nb = flags & SPLICE_F_NONBLOCK != 0;
    var offin: i64 = -1;
    var offout: i64 = -1;
    if (offin_p != 0) offin = @bitCast(try p.readU64(offin_p));
    if (offout_p != 0) offout = @bitCast(try p.readU64(offout_p));
    if ((offin_p != 0 and offin < 0) or (offout_p != 0 and offout < 0)) return -E.INVAL;
    const r = xfer(p, .{
        .fd = in,
        .off = if (offin_p != 0) &offin else null,
        .nonblock = (nb and spliceStream(in)) or flagsOf(p, in).nonblock,
    }, .{
        .fd = out,
        .off = if (offout_p != 0) &offout else null,
        .nonblock = (nb and spliceStream(out)) or flagsOf(p, out).nonblock,
    }, count);
    if (offin_p != 0) try p.writeU64(offin_p, @bitCast(offin));
    if (offout_p != 0) try p.writeU64(offout_p, @bitCast(offout));
    return r;
}

/// Whether fd is a pipe end (a Unix socket is a pipe end in h9, but not
/// a pipe to splice), or null if it isn't open.
fn isPipe(p: *Process, fd: i32) ?bool {
    const info = kc.fdInfo(fd) catch return null;
    return info.dc == '|' and !info.dir and unixOf(p, fd) == null;
}

/// Whether fd is a pipe or a socket, which SPLICE_F_NONBLOCK covers,
/// rather than a file.
fn spliceStream(fd: i32) bool {
    const info = kc.fdInfo(fd) catch return false;
    return switch (info.dc) {
        'U', 'M', 'O' => kc.rconvId(fd) != null,
        else => true,
    };
}

/// Whether pipe ends a and b are ends of one pipe.
fn samePipe(a: i32, b: i32) bool {
    const ia = kc.fdInfo(a) catch return false;
    const ib = kc.fdInfo(b) catch return false;
    return ia.qpath >> 5 == ib.qpath >> 5 and ia.dc == ib.dc;
}

const XferEnd = struct {
    fd: i32,
    /// A position to read or write at, which moves with the bytes; null
    /// for the fd's own offset.
    off: ?*i64 = null,
    nonblock: bool = false,
};

/// Copies up to `count` bytes from `in` to `out` through a buffer, for
/// sendfile and splice: the bytes copied, or -errno if none were. It
/// stops short instead of waiting once some are copied, as Linux's do,
/// when `in` is a stream with nothing more queued or `out` a pipe with
/// no room. Into a pipe, it reads only what the pipe has room for when
/// it mustn't wait, so nothing read is left unwritten.
fn xfer(p: *Process, in: XferEnd, out: XferEnd, count: u64) i64 {
    const in_info = kc.fdInfo(in.fd) catch return -E.BADF;
    const out_info = kc.fdInfo(out.fd) catch return -E.BADF;
    if (in_info.dir or out_info.dir) return -E.ISDIR;
    if (in_info.mode & 3 == 1) return -E.BADF;
    if (out_info.mode & 3 == 0) return -E.BADF;
    // A pipe, a Unix socket, a TCP or UDP socket, or a device: a stream
    // whose read takes what's there.
    const in_stream = in.off == null and switch (in_info.dc) {
        'U', 'M', 'O' => false,
        else => true,
    };
    const out_pipe = out_info.dc == '|';
    var buf: [65536]u8 = undefined;
    var total: u64 = 0;
    // Stopped where a side mustn't wait, rather than at an end of file.
    var blocked = false;
    while (total < count) {
        var want: usize = @intCast(@min(buf.len, count - total));
        // Waiting is allowed only for the first bytes.
        const out_nb = out.nonblock or total > 0;
        if (out_pipe) if (kc.pipeRoom(out.fd)) |room| {
            if (room == 0 and out_nb) {
                // A pipe whose reader has gone fails the write, below.
                const r = kc.fdReady(out.fd, kc.POLLOUT) orelse return -E.BADF;
                if (r & (kc.POLLERR | kc.POLLHUP) == 0) {
                    blocked = true;
                    break;
                }
            } else if (out_nb) want = @min(want, room);
        };
        if (!out_pipe and out_nb) {
            const r = kc.fdReady(out.fd, kc.POLLOUT) orelse return -E.BADF;
            if (r & (kc.POLLOUT | kc.POLLERR | kc.POLLHUP) == 0) {
                blocked = true;
                break;
            }
        }
        const s = buf[0..@max(want, 1)];
        const n: usize = if (in_stream and in_info.dc == '|' and (in.nonblock or total > 0)) switch (kc.pipeTryRead(in.fd, s) catch return xferDone(total, kerr())) {
            .n => |m| m,
            .again => {
                blocked = true;
                break;
            },
            .not_pipe => kern.pread(@intCast(in.fd), s, -1) catch return xferDone(total, kerr()),
        } else blk: {
            if (in_stream and (in.nonblock or total > 0)) {
                const r = kc.fdReady(in.fd, kc.POLLIN) orelse return -E.BADF;
                if (r & (kc.POLLIN | kc.POLLERR | kc.POLLHUP) == 0) {
                    blocked = true;
                    break;
                }
            }
            break :blk kern.pread(@intCast(in.fd), s, if (in.off) |o| o.* else -1) catch return xferDone(total, kerr());
        };
        if (n == 0) break;
        if (in.off) |o| o.* += @intCast(n);
        if (in_stream and scm_live.load(.monotonic) + nlq_live.load(.monotonic) > 0) if (scmReadKey(in.fd)) |key| {
            if (scm_live.load(.monotonic) > 0) scmConsumed(p, key, in.fd, n);
            if (nlq_live.load(.monotonic) > 0) nlqConsumed(key, n);
        };
        // What was read is written in full: a pipe has room for it, and
        // anything else may wait for its reader.
        var w: usize = 0;
        const out_at: i64 = if (out.off) |o| o.* else -1;
        if (out_pipe and out.off == null) {
            const r = pipeWriteAll(p, out.fd, s[0..n]);
            if (r < 0) return xferDone(total, r);
            w = @intCast(r);
        } else while (w < n) {
            const m = kern.pwrite(@intCast(out.fd), s[w..n], if (out.off) |o| o.* else -1) catch return xferDone(total + w, kerr());
            if (m == 0) break;
            w += m;
            if (out.off) |o| o.* += @intCast(m);
        }
        if (!out_pipe) if (fileKey(out.fd)) |k| fileIo(out.fd, k, out_at, s[0..w], .write);
        total += w;
        if (w < n) break;
        if (in_stream and n < want) break;
    }
    // Nothing moved: a side that mustn't wait wasn't ready.
    if (total == 0 and blocked) return -E.AGAIN;
    return @intCast(total);
}

fn xferDone(total: u64, err: i64) i64 {
    return if (total > 0) @intCast(total) else err;
}

/// Writes all of s to pipe end fd, waiting for the reader if it has to:
/// splice and sendfile write only what they read.
fn pipeWriteAll(p: *Process, fd: i32, s: []const u8) i64 {
    var w: usize = 0;
    if (unixOf(p, fd) == null) if (kc.pipeTryWrite(fd, s) catch null) |r| switch (r) {
        .n => |m| w = m,
        else => {},
    };
    while (w < s.len) {
        const m = kern.pwrite(@intCast(fd), s[w..], -1) catch return if (w > 0) @intCast(w) else kerr();
        if (m == 0) break;
        w += m;
    }
    return @intCast(w);
}

fn fcntl(p: *Process, fd: i32, cmd: i32, arg: u64) Err!i64 {
    if (fd < 0) return -E.BADF;
    const F_DUPFD = 0;
    const F_GETFD = 1;
    const F_SETFD = 2;
    const F_GETFL = 3;
    const F_SETFL = 4;
    const F_GETLK = 5;
    const F_SETLK = 6;
    const F_SETLKW = 7;
    const F_DUPFD_CLOEXEC = 1030;
    const F_OFD_GETLK = 36;
    const F_OFD_SETLK = 37;
    const F_OFD_SETLKW = 38;
    switch (cmd) {
        F_DUPFD, F_DUPFD_CLOEXEC => {
            _ = kc.fdInfo(fd) catch return -E.BADF;
            if (arg & 0xffffffff >= 1 << 20) return -E.INVAL;
            // Found and taken in one step: probing for a free fd and then
            // dup'ing onto it replaced whatever another thread opened
            // there first, an epoll or eventfd tokio was building a runtime
            // with, or a pipe, which then lost its O_NONBLOCK (#276).
            const r = kern.dupFrom(@intCast(fd), @intCast(arg & 0xffffffff), cmd == F_DUPFD_CLOEXEC) catch return kerr();
            copyFlags(p, fd, r);
            return r;
        },
        F_GETFD => {
            const info = kc.fdInfo(fd) catch return -E.BADF;
            return @intFromBool(info.cexec);
        },
        F_SETFD => {
            kc.setCloexec(fd, arg & 1 != 0) catch return -E.BADF;
            return 0;
        },
        F_GETFL => {
            const info = kc.fdInfo(fd) catch return -E.BADF;
            const f = flagsOf(p, fd);
            var r: i64 = switch (info.mode) {
                0, 3 => 0,
                1 => 1,
                2 => 2,
            };
            if (f.append) r |= O_APPEND;
            if (f.nonblock) r |= O_NONBLOCK;
            if (f.path) r |= O_PATH;
            if (f.dsync) r |= if (f.sync) O_SYNC else O_DSYNC;
            return r;
        },
        F_SETFL => {
            _ = kc.fdInfo(fd) catch return -E.BADF;
            var f = flagsOf(p, fd);
            f.append = arg & O_APPEND != 0;
            f.nonblock = arg & O_NONBLOCK != 0;
            // As on Linux, F_SETFL leaves O_DSYNC and O_SYNC as open set them.
            setFlags(p, fd, f);
            return 0;
        },
        F_SETLK, F_SETLKW, F_OFD_SETLK, F_OFD_SETLKW, F_GETLK, F_OFD_GETLK => {
            const ofd = cmd == F_OFD_SETLK or cmd == F_OFD_SETLKW or cmd == F_OFD_GETLK;
            // i386's F_GETLK, F_SETLK and F_SETLKW take a 32-bit struct
            // flock; its OFD locks take a flock64.
            const lay: FlockLayout = if (!p.is32()) .wide else if (ofd) .i386_64 else .i386_32;
            return recordLock(p, fd, arg, ofd, cmd == F_GETLK or cmd == F_OFD_GETLK, cmd == F_SETLKW or cmd == F_OFD_SETLKW, lay);
        },
        // i386's F_GETLK64, F_SETLK64 and F_SETLKW64.
        12, 13, 14 => {
            if (!p.is32()) return -E.INVAL;
            return recordLock(p, fd, arg, false, cmd == 12, cmd == 14, .i386_64);
        },
        // F_SETPIPE_SZ, rounded up to a power-of-two count of pages as
        // Linux's is, up to /proc/sys/fs/pipe-max-size's default, and
        // F_GETPIPE_SZ. Go's splice sizes its pipes so.
        1031 => {
            if (isPipe(p, fd) != true) return -E.BADF;
            const want = arg & 0xffffffff;
            if (want > pipe_max_size) return -E.PERM;
            const n = std.math.ceilPowerOfTwo(u32, @max(@as(u32, @intCast(want)), 4096)) catch unreachable;
            return kc.pipeSize(fd, n) orelse -E.BADF;
        },
        1032 => {
            if (isPipe(p, fd) != true) return -E.BADF;
            return kc.pipeSize(fd, null) orelse -E.BADF;
        },
        // F_ADD_SEALS and F_GET_SEALS, for memfd_create's files: seals
        // are accepted and not enforced.
        1033 => return if (kc.fdInfo(fd)) |_| 0 else |_| -E.BADF,
        1034 => return if (kc.fdInfo(fd)) |_| 0 else |_| -E.BADF,
        else => return -E.INVAL,
    }
}

/// A file's identity in the lock table.
fn lockKey(info: kc.FdInfo) locks.Key {
    return .{ .dc = info.dc, .dev = info.dev, .qpath = info.qpath };
}

/// This process's POSIX lock owner: its tgid within its machine.
fn posixOwner(p: *Process) locks.Owner {
    const m: u64 = @intFromPtr(p.host.ctx);
    return .{ .id = m *% 0x9e3779b97f4a7c15 ^ p.g.tgid, .posix = true, .pid = @intCast(p.g.tgid) };
}

/// Where struct flock keeps l_start, l_len and l_pid, and its size: the
/// 64-bit one, and i386's flock64 (packed) and 32-bit flock.
const FlockLayout = enum {
    wide,
    i386_64,
    i386_32,

    fn size(l: FlockLayout) usize {
        return switch (l) {
            .wide => 32,
            .i386_64 => 24,
            .i386_32 => 16,
        };
    }
    fn start(l: FlockLayout, b: []const u8) i64 {
        return switch (l) {
            .wide => std.mem.readInt(i64, b[8..16], .little),
            .i386_64 => std.mem.readInt(i64, b[4..12], .little),
            .i386_32 => std.mem.readInt(i32, b[4..8], .little),
        };
    }
    fn len(l: FlockLayout, b: []const u8) i64 {
        return switch (l) {
            .wide => std.mem.readInt(i64, b[16..24], .little),
            .i386_64 => std.mem.readInt(i64, b[12..20], .little),
            .i386_32 => std.mem.readInt(i32, b[8..12], .little),
        };
    }
    fn pidOff(l: FlockLayout) usize {
        return switch (l) {
            .wide => 24,
            .i386_64 => 20,
            .i386_32 => 12,
        };
    }
    fn put(l: FlockLayout, b: []u8, st: i64, ln: i64) void {
        switch (l) {
            .wide => {
                std.mem.writeInt(i64, b[8..16], st, .little);
                std.mem.writeInt(i64, b[16..24], ln, .little);
            },
            .i386_64 => {
                std.mem.writeInt(i64, b[4..12], st, .little);
                std.mem.writeInt(i64, b[12..20], ln, .little);
            },
            .i386_32 => {
                std.mem.writeInt(i32, b[4..8], std.math.cast(i32, st) orelse std.math.maxInt(i32), .little);
                std.mem.writeInt(i32, b[8..12], std.math.cast(i32, ln) orelse 0, .little);
            },
        }
    }
};

/// fcntl's record locks (locks.zig), from a struct flock: l_type and
/// l_whence (shorts), then l_start, l_len and l_pid, laid out as `lay`.
fn recordLock(p: *Process, fd: i32, arg: u64, ofd: bool, get: bool, wait: bool, lay: FlockLayout) Err!i64 {
    const info = kc.fdInfo(fd) catch return -E.BADF;
    var buf: [32]u8 = @splat(0);
    const b = buf[0..lay.size()];
    try p.readMem(arg, b);
    const t = std.enums.fromInt(locks.Type, std.mem.readInt(u16, b[0..2], .little)) orelse return -E.INVAL;
    const whence = std.mem.readInt(u16, b[2..4], .little);
    const l_start = lay.start(b);
    const l_len = lay.len(b);
    // OFD locks need l_pid 0.
    if (ofd and std.mem.readInt(i32, b[lay.pidOff()..][0..4], .little) != 0) return -E.INVAL;
    const base: i64 = switch (whence) {
        0 => 0,
        1 => kern.seek(@intCast(fd), 0, 1) catch return kerr(),
        2 => blk: {
            var st: [512]u8 = undefined;
            _ = kern.fstat(@intCast(fd), &st) catch return kerr();
            break :blk @intCast(std.mem.readInt(u64, st[33..41], .little));
        },
        else => return -E.INVAL,
    };
    // l_len < 0 locks the bytes before l_start; 0 locks to the end.
    var lo = std.math.add(i64, base, l_start) catch return -E.OVERFLOW;
    var hi: i64 = std.math.maxInt(i64);
    if (l_len > 0) {
        hi = std.math.add(i64, lo, l_len) catch std.math.maxInt(i64);
    } else if (l_len < 0) {
        hi = lo;
        lo = std.math.add(i64, lo, l_len) catch return -E.INVAL;
    }
    if (lo < 0) return -E.INVAL;
    const start: u64 = @intCast(lo);
    const end: u64 = if (l_len == 0) std.math.maxInt(u64) else @intCast(hi);
    const owner: locks.Owner = if (ofd) blk: {
        const ch = kc.fdChan(fd) orelse return -E.BADF;
        break :blk .{ .id = ch.id, .posix = false, .pid = -1 };
    } else posixOwner(p);
    const key = lockKey(info);
    if (get) {
        if (t == .unlock) return -E.INVAL;
        const r = locks.conflicting(key, .{ .owner = owner, .type = t, .start = start, .end = end });
        var outb: [32]u8 = buf;
        const out = outb[0..lay.size()];
        if (r) |c| {
            std.mem.writeInt(u16, out[0..2], @backingInt(c.type), .little);
            std.mem.writeInt(u16, out[2..4], 0, .little);
            lay.put(out, @intCast(c.start), if (c.end == std.math.maxInt(u64)) 0 else @intCast(c.end - c.start));
            std.mem.writeInt(i32, out[lay.pidOff()..][0..4], c.owner.pid, .little);
        } else std.mem.writeInt(u16, out[0..2], @backingInt(locks.Type.unlock), .little);
        try p.writeMem(arg, out);
        return 0;
    }
    if (t == .read and info.mode == kern.OWRITE) return -E.BADF;
    if (t == .write and info.mode != kern.OWRITE and info.mode != kern.ORDWR) return -E.BADF;
    while (true) {
        // Read before trying, so a change after the try ends the wait.
        const g = kc.lockGen();
        locks.set(key, owner, t, start, end) catch |e| switch (e) {
            error.OutOfMemory => return -E.NOLCK,
            error.WouldBlock => {
                if (!wait) return -E.AGAIN;
                // Wait for the table to change, or a signal.
                if (p.sig.deliverable()) return -E.INTR;
                kc.lockWait(g) catch return -E.INTR;
                continue;
            },
        };
        kc.lockWake();
        return 0;
    }
}

/// flock(2): LOCK_SH 1, LOCK_EX 2, LOCK_UN 8, with LOCK_NB 4.
fn flockCall(p: *Process, fd: i32, op: u32) Err!i64 {
    const info = kc.fdInfo(fd) catch return -E.BADF;
    const ch = kc.fdChan(fd) orelse return -E.BADF;
    const t: locks.Type = switch (op & ~@as(u32, 4)) {
        1 => .read,
        2 => .write,
        8 => .unlock,
        else => return -E.INVAL,
    };
    while (true) {
        const g = kc.lockGen();
        locks.flock(lockKey(info), ch.id, t) catch |e| switch (e) {
            error.OutOfMemory => return -E.NOLCK,
            error.WouldBlock => {
                if (op & 4 != 0) return -E.AGAIN;
                if (p.sig.deliverable()) return -E.INTR;
                kc.lockWait(g) catch return -E.INTR;
                continue;
            },
        };
        kc.lockWake();
        return 0;
    }
}

/// Before fd closes: its POSIX locks on the file go (any close does
/// that), and its OFD and flock locks if this is the description's last
/// fd.
fn releaseLocks(p: *Process, fd: i32) void {
    if (fd < 0) return;
    const info = kc.fdInfo(fd) catch return;
    if (info.dir) return;
    const key = lockKey(info);
    locks.closedPosix(key, posixOwner(p).id);
    if (kc.fdChan(fd)) |ch| if (ch.refs <= 1) locks.closedOfd(key, ch.id);
    kc.lockWake();
}

/// At the group's end, before the kernel closes its fds: what closing
/// each would release.
pub fn releaseAllLocks(p: *Process) void {
    var buf: [1024]c_int = undefined;
    for (buf[0..@min(buf.len, kc.fds(&buf))]) |fd| releaseLocks(p, fd);
    locks.endedPosix(posixOwner(p).id);
    kc.lockWake();
    itimer.cancel(@intFromPtr(p.g));
    for (buf[0..@min(buf.len, kc.fds(&buf))]) |fd| {
        unixClosed(p, fd);
        kc.rclose(fd);
    }
}

fn getdents(p: *Process, fd: i32, buf: u64, count: u32) Err!i64 {
    if (fd < 0 or pathOnly(p, fd)) return -E.BADF;
    const info = kc.fdInfo(fd) catch return -E.BADF;
    if (!info.dir) return -E.NOTDIR;
    p.g.lockSpin();
    const db = p.g.dirbufs.get(fd) orelse blk: {
        const b = p.gpa.create(DirBuf) catch {
            p.g.lock.unlock();
            return -E.NOMEM;
        };
        b.* = .{};
        p.g.dirbufs.put(p.gpa, fd, b) catch {
            p.g.lock.unlock();
            p.gpa.destroy(b);
            return -E.NOMEM;
        };
        break :blk b;
    };
    // Another thread may use or close the fd meanwhile: keep the buffer,
    // and take turns with the others using it.
    db.refs += 1;
    p.g.lock.unlock();
    db.lock();
    defer {
        db.mu.unlock();
        p.g.lockSpin();
        unrefDirBuf(p.gpa, db);
        p.g.lock.unlock();
    }
    var out: [8192]u8 = undefined;
    const cap = @min(out.len, count);
    var n: usize = 0;
    while (true) {
        if (db.off >= db.len) {
            if (db.eof) break;
            db.off = 0;
            db.len = kern.pread(@intCast(fd), &db.buf, -1) catch {
                if (n > 0) break;
                return kerr();
            };
            if (db.len == 0) {
                db.eof = true;
                break;
            }
        }
        const d, const size = attr.Dir.parse(db.buf[db.off..db.len]) orelse {
            db.off = db.len;
            continue;
        };
        const reclen = std.mem.alignForward(usize, 19 + d.name.len + 1, 8);
        if (n + reclen > cap) {
            if (n == 0) return -E.INVAL;
            break;
        }
        const h = std.hash.Wyhash.hash(0, d.name);
        if (db.seen.contains(h)) {
            db.off += size;
            continue;
        }
        db.seen.put(p.gpa, h, {}) catch {};
        const e = out[n..][0..reclen];
        @memset(e, 0);
        std.mem.writeInt(u64, e[0..8], if (d.qid_path == 0) 1 else d.qid_path, .little);
        std.mem.writeInt(u64, e[8..16], 0, .little); // d_off: positions aren't seekable
        std.mem.writeInt(u16, e[16..18], @intCast(reclen), .little);
        e[18] = attr.dtype(&d, kindOfDir(&d));
        @memcpy(e[19..][0..d.name.len], d.name);
        n += reclen;
        db.off += size;
    }
    if (n > 0) try p.writeMem(buf, out[0..n]);
    return @intCast(n);
}

/// A file's kind from its Dir: devices under /dev are character devices,
/// pipes are FIFOs (Plan 9 has no file types to say so).
fn kindOfDir(d: *const attr.Dir) attr.Kind {
    return switch (d.type) {
        '|' => .fifo,
        'c', 'y', pty_dc => if (d.type == pty_dc and d.qid_type & 0x80 != 0) .auto else .chr,
        // A conversation's data file is a socket's (design/epoch-0/linux-net.md).
        'I' => if (d.qid_type & 0x80 == 0 and d.qid_path & 0xf == ip_qdata) .sock else .auto,
        else => if (d.mode & DMSYMLINK != 0 and d.mode & DMDIR == 0) .link else if (d.mode & DMFIFO != 0 and d.mode & DMDIR == 0) .fifo else if (d.type == devlinux_dc and d.qid_type & 0x80 == 0 and d.qid_path & devlinux_chr_bit != 0) .chr else if (isListeningUnix(d)) .sock else .auto,
    };
}

/// An empty file that a listening AF_UNIX socket was bound to: its post
/// (`lx.DC.DEV.QPATH`, see unixKey) is in #s. Wine's client checks
/// S_ISSOCK on wineserver's socket before connecting.
fn isListeningUnix(d: *const attr.Dir) bool {
    if (d.qid_type & 0x80 != 0 or d.length != 0) return false;
    var b: [80]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&b, "#s/lx.{d}.{d}.{d}", .{ d.type, d.dev, d.qid_path }, 0) catch return false;
    const fd = kern.open(z, kern.OREAD) catch return false;
    kern.close(fd) catch {};
    return true;
}

/// devlinux's device character and the qid bit it sets on its devices
/// (src/kern/dev/linux.zig).
pub const devlinux_dc: u16 = 'L';
pub const devlinux_chr_bit: u64 = 1 << 40;

/// `sud` is the architecture's struct stat; `stat64` and `old32` are
/// i386's struct stat64 and its old 32-bit struct stat.
const StatFmt = enum { native, statx, stat64, old32 };

fn putStat(p: *Process, buf: u64, st_in: *const attr.Stat, fmt: StatFmt) Err!void {
    // Every file is the caller's (`Cred`).
    var st = st_in.*;
    st.uid = p.cred.uid[1];
    st.gid = p.cred.gid[1];
    switch (fmt) {
        .statx => try p.writeMem(buf, &st.statx()),
        .stat64 => try p.writeMem(buf, &st.i386Stat64()),
        // Its fields are 32-bit (16 for the ids and mode), truncated.
        .old32 => try p.writeMem(buf, &st.i386Old()),
        .native => switch (p.arch) {
            .amd64 => try p.writeMem(buf, &st.x86()),
            else => try p.writeMem(buf, &st.generic()),
        },
    }
}

/// What a device's getattr adds to a Stat built from a Dir: the link
/// count, the change time, and nanoseconds (design/file-interface.md).
fn withAttr(st: *attr.Stat, a: *const kern.Attr) void {
    const A = kern.Attr;
    if (a.valid & A.nlink_bit != 0) st.nlink = @truncate(a.nlink);
    if (a.valid & A.atime_bit != 0 and a.atime == st.atime) st.atime_ns = nanos(a.atimens);
    if (a.valid & A.mtime_bit != 0 and a.mtime == st.mtime) st.mtime_ns = nanos(a.mtimens);
    if (a.valid & A.ctime_bit != 0) {
        st.ctime = @intCast(std.math.clamp(a.ctime, 0, std.math.maxInt(u32)));
        st.ctime_ns = nanos(a.ctimens);
    }
}

fn nanos(ns: i64) u32 {
    return @intCast(std.math.clamp(ns, 0, std.time.ns_per_s - 1));
}

/// path's Dir into b, and its attributes into a, acting on a link in its
/// last name if nofollow, as lstat does.
fn getattrAt(dirfd: i32, path: [:0]const u8, nofollow: bool, a: *kern.Attr, b: []u8) kern.Error!usize {
    return at(dirfd, path, usize, kern.getattr, .{ path, nofollow, a, b });
}

/// path's Dir, acting on a link in its last name.
fn lstatAt(dirfd: i32, path: [:0]const u8, b: []u8) kern.Error!usize {
    var a: kern.Attr = .{};
    return getattrAt(dirfd, path, true, &a, b);
}

fn statFd(p: *Process, fd: i32, buf: u64, fmt: StatFmt) Err!i64 {
    if (fd < 0) return -E.BADF;
    var b: [1024]u8 = undefined;
    var a: kern.Attr = .{};
    const n = kern.fgetattr(@intCast(fd), &a, &b) catch return kerr();
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    var st = attr.Stat.fromDir(&d, kindOfDir(&d), 0, 0);
    withAttr(&st, &a);
    if (d.type == pty_dc and d.qid_type & 0x80 == 0) st.rdev = ptyRdev(d.qid_path);
    // A pipe end's Dir is its directory's in some kernels; trust the fd.
    if (kc.fdInfo(fd)) |info| {
        if (info.dc == '|' and !info.dir) st = attr.Stat.fromDir(&d, if (unixOf(p, fd) != null) .sock else .fifo, 0, 0);
    } else |_| {}
    try putStat(p, buf, &st, fmt);
    return 0;
}

fn statAt(p: *Process, dirfd: i32, path_va: u64, buf: u64, flags: u32, fmt: StatFmt) Err!i64 {
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) {
        if (flags & AT_EMPTY_PATH != 0) return statFd(p, if (dirfd == AT_FDCWD) -1 else dirfd, buf, fmt);
        return -E.NOENT;
    }
    // A link is its own Dir when the walk stops at it (DMSYMLINK,
    // design/epoch-0/linux-symlinks.md), which kindOfDir makes S_IFLNK. /proc's
    // links are the Linux layer's (procLink), so they're made here.
    var b: [1024]u8 = undefined;
    var a: kern.Attr = .{};
    if (flags & AT_SYMLINK_NOFOLLOW != 0 and path[0] == '/') if (procLink(p, path)) |target| {
        const n = at(dirfd, path, usize, kern.stat, .{ path, &b }) catch return kerr();
        const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
        var st = attr.Stat.fromDir(&d, .link, 0, 0);
        st.size = target.len;
        try putStat(p, buf, &st, fmt);
        return 0;
    };
    var exe_buf: [256 + 1]u8 = undefined;
    const fpath = if (flags & AT_SYMLINK_NOFOLLOW == 0 and path[0] == '/') procExe(p, path, &exe_buf) orelse path else path;
    // A trailing slash follows a link even for lstat, as on Linux, and
    // the name has to be a directory then.
    const slash = wantsDir(path);
    const n = (if (flags & AT_SYMLINK_NOFOLLOW != 0 and !slash)
        getattrAt(dirfd, path, true, &a, &b)
    else
        getattrAt(dirfd, fpath, false, &a, &b)) catch return kerr();
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    if (slash and d.mode & DMDIR == 0) return -E.NOTDIR;
    var st = attr.Stat.fromDir(&d, kindOfDir(&d), 0, 0);
    withAttr(&st, &a);
    if (d.type == pty_dc and d.qid_type & 0x80 == 0) st.rdev = ptyRdev(d.qid_path);
    try putStat(p, buf, &st, fmt);
    return 0;
}

fn access(p: *Process, dirfd: i32, path_va: u64, mode: u32) Err!i64 {
    if (mode & ~@as(u32, 7) != 0) return -E.INVAL;
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) return -E.NOENT;
    var b: [1024]u8 = undefined;
    const n = at(dirfd, path, usize, kern.stat, .{ path, &b }) catch return kerr();
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    // uid 0 may read and write anything the namespace lets it; execute
    // needs an execute bit, as for root.
    if (mode & 1 != 0 and d.mode & DMDIR == 0 and d.mode & 0o111 == 0) return -E.ACCES;
    return 0;
}

fn mkdir(p: *Process, dirfd: i32, path_va: u64, mode: u32) Err!i64 {
    var path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) return -E.NOENT;
    // mkdir("a/") makes a, as on Linux; an exclusive create of a name
    // with a trailing slash doesn't.
    var n = path.len;
    while (n > 1 and path[n - 1] == '/') n -= 1;
    path[n] = 0;
    path = path[0..n :0];
    // Anything already at the path is EEXIST, as on Linux: a link, even
    // a dangling one, and a file, which a create without OEXCL would open
    // and truncate. OEXCL makes the create itself fail with EEXIST when
    // another thread or process makes the directory after the check; a
    // create without it opens the directory it finds with OTRUNC and
    // fails with EISDIR, which Node's recursive mkdir takes as done
    // before it has made the rest of the path. One walk that stops at a
    // link answers both.
    if (lexists(dirfd, path)) return -E.EXIST;
    const OEXCL = 0x1000;
    const perm = DMDIR | (mode & 0o777 & ~p.umask);
    const fd = at(dirfd, path, u31, kern.create, .{ path, kern.OREAD | OEXCL, perm }) catch return kerr();
    kern.close(fd) catch {};
    return 0;
}

fn unlink(p: *Process, dirfd: i32, path_va: u64, flags: u32) Err!i64 {
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) return -E.NOENT;
    // As Linux's: rmdir of a . is EINVAL and of a .. ENOTEMPTY, and
    // unlink of either EISDIR.
    if (dotName(path)) |dd| return if (flags & AT_REMOVEDIR == 0) -E.ISDIR else if (dd) -E.NOTEMPTY else -E.INVAL;
    // A link is removed itself, whatever it points at: one walk that
    // stops at a link says what's there, or that nothing is.
    var b: [512]u8 = undefined;
    const n = lstatAt(dirfd, path, &b) catch {
        const e = kerr();
        return if (flags & AT_REMOVEDIR != 0 and e != -E.NOTDIR) -E.NOENT else e;
    };
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    const is_link = d.mode & DMSYMLINK != 0 and d.mode & DMDIR == 0;
    const dir = !is_link and d.mode & DMDIR != 0;
    if (flags & AT_REMOVEDIR != 0 and !dir) return -E.NOTDIR;
    if (flags & AT_REMOVEDIR == 0 and dir) return -E.ISDIR;
    at(dirfd, path, void, kern.remove, .{path}) catch return kerr();
    return 0;
}

/// Whether path ends in a slash or a ., so that it names a directory and
/// a link at its end is followed, even by the calls that otherwise don't
/// (lstat, lchown), as on Linux.
fn wantsDir(path: []const u8) bool {
    return path[path.len - 1] == '/' or std.mem.endsWith(u8, path, "/.") or std.mem.eql(u8, path, ".");
}

/// Whether path's last name is . (false) or .. (true), or null if it's
/// neither: a name rename and unlink can't take.
fn dotName(path: []const u8) ?bool {
    const t = std.mem.trimEnd(u8, path, "/");
    const i = if (std.mem.lastIndexOfScalar(u8, t, '/')) |k| k + 1 else 0;
    const last = t[i..];
    if (std.mem.eql(u8, last, ".")) return false;
    if (std.mem.eql(u8, last, "..")) return true;
    return null;
}

fn statExists(dirfd: i32, path: [:0]const u8) bool {
    var b: [512]u8 = undefined;
    _ = at(dirfd, path, usize, kern.stat, .{ path, &b }) catch return false;
    return true;
}

/// Whether anything is at path, a link (even a dangling one) included.
fn lexists(dirfd: i32, path: [:0]const u8) bool {
    var b: [512]u8 = undefined;
    _ = lstatAt(dirfd, path, &b) catch return false;
    return true;
}

/// Whether path is a directory itself, not a link to one.
fn isLdir(dirfd: i32, path: [:0]const u8) bool {
    var b: [512]u8 = undefined;
    const n = lstatAt(dirfd, path, &b) catch return false;
    const d, _ = attr.Dir.parse(b[0..n]) orelse return false;
    return d.mode & DMDIR != 0;
}

/// fsync and fdatasync: the device's fsync (design/file-interface.md,
/// Part 3), a Tfsync on a .L mount, and elsewhere a wstat that changes
/// nothing, which a host file system serves with the host's fsync of
/// the file or directory (third_party/drawterm/kern/devfs-*.c).
/// Databases fsync a directory to make a rename or a create in it
/// durable. Devices that don't keep data, and 9P servers that refuse
/// it, have nothing to sync.
fn fsync(fd: i32, datasync: bool) i64 {
    if (fd < 0) return -E.BADF;
    const info = kc.fdInfo(fd) catch return -E.BADF;
    kern.fsync(@intCast(fd), datasync) catch {
        // devfs raises the host's error; anything else means no sync.
        return if (info.dc == 'U') -E.IO else 0;
    };
    return 0;
}

/// Set once any fd is opened with O_DSYNC or O_SYNC, so a write checks
/// the fd's flags for them only after that.
var sync_opened: std.atomic.Value(bool) = .init(false);

/// After a write of `n` bytes to fd: an fd opened with O_DSYNC or O_SYNC
/// syncs the file before the write returns, as Linux does, so what a
/// database writes through one (PostgreSQL's wal_sync_method
/// open_datasync or open_sync) survives the host losing power. The
/// host's fsync covers both. A failed sync fails the write.
fn synced(p: *Process, fd: i32, n: i64) i64 {
    if (n <= 0 or !sync_opened.load(.monotonic)) return n;
    if (!flagsOf(p, fd).dsync) return n;
    const r = fsync(fd, !flagsOf(p, fd).sync);
    return if (r < 0) r else n;
}

/// syncfs: the host file system behind fd's channel (src/kern/linux.zig).
fn syncfs(fd: i32) i64 {
    if (fd < 0) return -E.BADF;
    const info = kc.fdInfo(fd) catch return -E.BADF;
    kc.syncfs(fd) catch return if (info.dc == 'U') -E.IO else 0;
    return 0;
}

fn rename(p: *Process, olddir: i32, old_va: u64, newdir: i32, new_va: u64, flags: u32) Err!i64 {
    const RENAME_NOREPLACE = 1;
    if (flags & ~@as(u32, RENAME_NOREPLACE) != 0) return -E.INVAL;
    const old = try pathArg(p, old_va, &p.name_buf);
    const new = try pathArg(p, new_va, &p.name2_buf);
    if (old.len == 0 or new.len == 0) return -E.NOENT;
    if (dotName(old) != null or dotName(new) != null) return -E.BUSY;
    // The kernel's rename (design/file-interface.md): the device's own,
    // which replaces the target at once, as Linux's does (a host tree's
    // rename(2), a .L server's Trenameat, or an overlay's move in
    // memory), and otherwise a wstat of the name within one directory,
    // or EXDEV across directories, where mv copies instead. Redis's AOF
    // and other databases need the replace to be atomic, and Zig's cache
    // makes its entries in tmp/ and renames them into place.
    const old_abs = old[0] == '/';
    var new_abs = new[0] == '/';
    // Both names must resolve from one place: a relative new name in
    // another directory (Zig's cache renames from its tmp/ fd into o/'s)
    // is joined to that directory's path.
    var newbuf: [4096]u8 = undefined;
    var new_full = new;
    if (!new_abs and newdir != olddir) {
        var db: [4096]u8 = undefined;
        const d = if (newdir == AT_FDCWD) kc.getcwd(&db) catch return kerr() else blk: {
            kern.fd2path(@intCast(@max(newdir, 0)), &db) catch return -E.BADF;
            break :blk std.mem.sliceTo(&db, 0);
        };
        new_full = std.fmt.bufPrintSentinel(&newbuf, "{s}/{s}", .{ d, new }, 0) catch return -E.NAMETOOLONG;
        new_abs = true;
    }
    const base: i32 = if (old_abs and new_abs) AT_FDCWD else if (!old_abs and new_abs) olddir else if (olddir == newdir) olddir else return -E.XDEV;
    if (!lexists(olddir, old)) return -E.NOENT;
    if (olddir == newdir and std.mem.eql(u8, old, new)) return 0;
    if (lexists(newdir, new_full)) {
        if (flags & RENAME_NOREPLACE != 0) return -E.EXIST;
        const new_dir = isLdir(newdir, new_full);
        const old_dir = isLdir(olddir, old);
        if (new_dir and !old_dir) return -E.ISDIR;
        if (!new_dir and old_dir) return -E.NOTDIR;
    }
    if (basename(new_full).len > 512) return -E.NAMETOOLONG;
    at(base, old, void, kern.rename, .{ old, new_full }) catch return kerr();
    return 0;
}

/// The kernel's link (design/file-interface.md): a second name for the
/// file where its device has links (a host tree, or a .L server), and
/// otherwise a copy made with an exclusive create, so the "create if
/// absent" that programs use `link` for (object_store's
/// put-if-not-exists, lock files) holds, though the two names don't
/// share later writes.
fn link(p: *Process, olddir: i32, old_va: u64, newdir: i32, new_va: u64, flags: u32) Err!i64 {
    const AT_SYMLINK_FOLLOW = 0x400;
    if (flags & ~@as(u32, AT_SYMLINK_FOLLOW) != 0) return -E.INVAL;
    const old = try pathArg(p, old_va, &p.name_buf);
    const new = try pathArg(p, new_va, &p.name2_buf);
    if (old.len == 0 or new.len == 0) return -E.NOENT;
    if (!lexists(olddir, old)) return -E.NOENT;
    if (isLdir(olddir, old)) return -E.PERM;
    if (lexists(newdir, new)) return -E.EXIST;
    // A link to a symbolic link without AT_SYMLINK_FOLLOW names the link
    // itself: a new link with its target, which a device that copies
    // instead of linking would otherwise copy the link's target for.
    if (flags & AT_SYMLINK_FOLLOW == 0) {
        var tb: [4096]u8 = undefined;
        if (at(olddir, old, []u8, kern.readlink, .{ old, &tb })) |t| {
            if (t.len >= tb.len) return -E.NAMETOOLONG;
            tb[t.len] = 0;
            at(newdir, new, void, kern.symlink, .{ new, tb[0..t.len :0] }) catch return kerr();
            return 0;
        } else |_| {}
    }
    // Both names from one place, as rename's.
    var newbuf: [4096]u8 = undefined;
    var new_full = new;
    if (new[0] != '/' and newdir != olddir) {
        var db: [4096]u8 = undefined;
        const d = if (newdir == AT_FDCWD) kc.getcwd(&db) catch return kerr() else blk: {
            kern.fd2path(@intCast(@max(newdir, 0)), &db) catch return -E.BADF;
            break :blk std.mem.sliceTo(&db, 0);
        };
        new_full = std.fmt.bufPrintSentinel(&newbuf, "{s}/{s}", .{ d, new }, 0) catch return -E.NAMETOOLONG;
    }
    const base: i32 = if (old[0] == '/' and new_full[0] == '/') AT_FDCWD else if (new_full[0] == '/' or olddir == newdir) olddir else return -E.XDEV;
    at(base, old, void, kern.link, .{ old, new_full, flags & AT_SYMLINK_FOLLOW != 0 }) catch {
        return if (lexists(newdir, new)) -E.EXIST else kerr();
    };
    return 0;
}

/// mknod and mknodat (design/epoch-0/linux-fifo.md): S_IFIFO makes a FIFO, a
/// node in an overlay or a host FIFO in a host tree, and S_IFREG (or no
/// type) an empty file, as on Linux. Devices and sockets can't be made.
fn mknod(p: *Process, dirfd: i32, path_va: u64, mode: u32) Err!i64 {
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) return -E.NOENT;
    const perm = mode & 0o777 & ~p.umask;
    const kind = mode & attr.S_IFMT;
    switch (kind) {
        attr.S_IFIFO, 0, attr.S_IFREG, attr.S_IFCHR, attr.S_IFBLK, attr.S_IFSOCK => {},
        else => return -E.INVAL,
    }
    if (statExists(dirfd, path)) return -E.EXIST;
    var lb: [16]u8 = undefined;
    if (at(dirfd, path, []u8, kern.readlink, .{ path, &lb })) |_| return -E.EXIST else |_| {}
    if (kind == attr.S_IFCHR or kind == attr.S_IFBLK or kind == attr.S_IFSOCK) return -E.PERM;
    if (kind != attr.S_IFIFO) {
        const OEXCL = 0x1000;
        const fd = at(dirfd, path, u31, kern.create, .{ path, kern.OREAD | OEXCL, perm }) catch return kerr();
        kern.close(fd) catch {};
        return 0;
    }
    at(dirfd, path, void, kern.mkfifo, .{ path, perm }) catch return kerr();
    return 0;
}

/// The kernel's symlink, by the new name's directory's device
/// (design/file-interface.md): in memory in an overlay, a host symlink
/// in a host tree, the new name checked like a create, and a Tsymlink on
/// a 9P2000.L server.
fn symlink(p: *Process, target_va: u64, newdir: i32, new_va: u64) Err!i64 {
    const target = try p.string(target_va, &p.name2_buf);
    if (target.len == 0) return -E.NOENT;
    var nb: [4096]u8 = undefined;
    const new = try pathArg(p, new_va, &nb);
    if (new.len == 0) return -E.NOENT;
    if (statExists(newdir, new)) return -E.EXIST;
    var lb: [16]u8 = undefined;
    if (at(newdir, new, []u8, kern.readlink, .{ new, &lb })) |_| return -E.EXIST else |_| {}
    at(newdir, new, void, kern.symlink, .{ new, target }) catch return kerr();
    return 0;
}

fn basename(path: []const u8) []const u8 {
    const t = std.mem.trimEnd(u8, path, "/");
    const i = std.mem.lastIndexOfScalar(u8, t, '/') orelse return t;
    return t[i + 1 ..];
}

fn chmodFd(p: *Process, fd: i32, mode: u32) Err!i64 {
    _ = p;
    if (fd < 0) return -E.BADF;
    var b: [1024]u8 = undefined;
    const n = kern.fstat(@intCast(fd), &b) catch return kerr();
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    kern.fsetattr(@intCast(fd), kern.Attr.mode_bit, &.{ .mode = (d.mode & ~@as(u32, 0o777)) | (mode & 0o777) }) catch return kerr();
    return 0;
}

/// chown, lchown and fchownat: the name has to be there, and nothing
/// changes (Cred).
fn chownAt(p: *Process, dirfd: i32, path_va: u64, flags: u32) Err!i64 {
    if (flags & ~@as(u32, AT_SYMLINK_NOFOLLOW | AT_EMPTY_PATH) != 0) return -E.INVAL;
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) {
        if (flags & AT_EMPTY_PATH == 0) return -E.NOENT;
        if (dirfd == AT_FDCWD) return 0;
        return if (kc.fdInfo(dirfd)) |_| 0 else |_| -E.BADF;
    }
    var b: [1024]u8 = undefined;
    const slash = wantsDir(path);
    const n = (if (flags & AT_SYMLINK_NOFOLLOW != 0 and !slash)
        lstatAt(dirfd, path, &b)
    else
        at(dirfd, path, usize, kern.stat, .{ path, &b })) catch return kerr();
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    if (slash and d.mode & DMDIR == 0) return -E.NOTDIR;
    return 0;
}

/// fchmodat2: fchmodat with flags. A link's own mode can't change, as
/// on Linux, where AT_SYMLINK_NOFOLLOW on one is EOPNOTSUPP.
fn fchmodat2(p: *Process, dirfd: i32, path_va: u64, mode: u32, flags: u32) Err!i64 {
    if (flags & ~@as(u32, AT_SYMLINK_NOFOLLOW | AT_EMPTY_PATH) != 0) return -E.INVAL;
    if (flags & AT_EMPTY_PATH != 0) {
        var b: [1]u8 = undefined;
        try p.readMem(path_va, &b);
        if (b[0] == 0) return if (dirfd == AT_FDCWD) chmodPath(dirfd, ".", mode) else chmodFd(p, dirfd, mode);
    }
    if (flags & AT_SYMLINK_NOFOLLOW != 0) {
        const path = try pathArg(p, path_va, &p.name_buf);
        var lb: [16]u8 = undefined;
        if (path.len > 0) if (at(dirfd, path, []u8, kern.readlink, .{ path, &lb })) |_| return -E.OPNOTSUPP else |_| {};
    }
    return chmodAt(p, dirfd, path_va, mode);
}

fn chmodAt(p: *Process, dirfd: i32, path_va: u64, mode: u32) Err!i64 {
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) return -E.NOENT;
    return chmodPath(dirfd, path, mode);
}

fn chmodPath(dirfd: i32, path: [:0]const u8, mode: u32) Err!i64 {
    var b: [1024]u8 = undefined;
    const n = at(dirfd, path, usize, kern.stat, .{ path, &b }) catch return kerr();
    const d, _ = attr.Dir.parse(b[0..n]) orelse return -E.IO;
    const a: kern.Attr = .{ .mode = (d.mode & ~@as(u32, 0o777)) | (mode & 0o777) };
    at(dirfd, path, void, kern.setattr, .{ path, kern.Attr.mode_bit, &a }) catch return kerr();
    return 0;
}

fn utimens(p: *Process, dirfd: i32, path_va: u64, times: u64) Err!i64 {
    const UTIME_NOW = (1 << 30) - 1;
    const UTIME_OMIT = (1 << 30) - 2;
    // The device's setattr: a .L mount takes the nanoseconds, and the
    // default wstat whole seconds.
    var a: kern.Attr = .{ .atimens = kern.now_ns, .mtimens = kern.now_ns };
    var mask: u64 = kern.Attr.atime_bit | kern.Attr.mtime_bit;
    if (times != 0) {
        var b: [32]u8 = undefined;
        // Two timespecs, 32-bit for i386's utimensat (not _time64).
        const t32 = p.is32() and p.time32;
        try p.readMem(times, if (t32) b[0..16] else &b);
        const fields = [2]struct { *i64, *i64, u64 }{ .{ &a.atime, &a.atimens, kern.Attr.atime_bit }, .{ &a.mtime, &a.mtimens, kern.Attr.mtime_bit } };
        for (fields, 0..) |f, i| {
            const sec: i64 = if (t32) std.mem.readInt(i32, b[i * 8 ..][0..4], .little) else std.mem.readInt(i64, b[i * 16 ..][0..8], .little);
            const nsec: i64 = if (t32) std.mem.readInt(i32, b[i * 8 + 4 ..][0..4], .little) else std.mem.readInt(i64, b[i * 16 + 8 ..][0..8], .little);
            if (nsec == UTIME_OMIT) {
                mask &= ~f[2];
            } else if (nsec != UTIME_NOW) {
                f[0].* = std.math.clamp(sec, 0, std.math.maxInt(u32) - 1);
                f[1].* = std.math.clamp(nsec, 0, std.time.ns_per_s - 1);
            }
        }
    }
    if (mask == 0) return 0;
    if (path_va == 0) {
        if (dirfd < 0) return -E.BADF;
        kern.fsetattr(@intCast(dirfd), mask, &a) catch return kerr();
        return 0;
    }
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) {
        if (dirfd < 0) return -E.NOENT;
        kern.fsetattr(@intCast(dirfd), mask, &a) catch return kerr();
        return 0;
    }
    at(dirfd, path, void, kern.setattr, .{ path, mask, &a }) catch return kerr();
    return 0;
}

fn truncateFd(p: *Process, fd: i32, len: u64) Err!i64 {
    _ = p;
    if (fd < 0) return -E.BADF;
    kern.fsetattr(@intCast(fd), kern.Attr.size_bit, &.{ .size = len }) catch return kerr();
    _ = file_writes.fetchAdd(1, .monotonic);
    if (fileKey(fd)) |k| {
        shmfile.truncated(k, len);
        pagecache.changed(k);
    }
    return 0;
}

/// fallocate: mode 0 grows the file to cover [off, off+len), as a
/// truncate up does (the host may leave it sparse); KEEP_SIZE has
/// nothing to do. Punching and zeroing holes are EOPNOTSUPP, which
/// PostgreSQL and others take as "write zeros instead".
fn fallocate(p: *Process, fd: i32, mode: u32, off: u64, len: u64) Err!i64 {
    const FALLOC_FL_KEEP_SIZE = 1;
    if (fd < 0) return -E.BADF;
    const info = kc.fdInfo(fd) catch return -E.BADF;
    if (@as(i64, @bitCast(off)) < 0 or @as(i64, @bitCast(len)) <= 0) return -E.INVAL;
    if (mode & ~@as(u32, FALLOC_FL_KEEP_SIZE) != 0) return -E.OPNOTSUPP;
    if (info.dir) return -E.ISDIR;
    if (info.mode == kern.OREAD) return -E.BADF;
    if (mode & FALLOC_FL_KEEP_SIZE != 0) return 0;
    var st: [512]u8 = undefined;
    _ = kern.fstat(@intCast(fd), &st) catch return kerr();
    const size = std.mem.readInt(u64, st[33..41], .little);
    if (off + len <= size) return 0;
    return truncateFd(p, fd, off + len);
}

fn truncatePath(p: *Process, path_va: u64, len: u64) Err!i64 {
    const path = try pathArg(p, path_va, &p.name_buf);
    // A running program's file is ETXTBSY (`busy`), as on Linux.
    if (busy.any()) if (kern.open(path, kern.OREAD)) |fd| {
        defer kern.close(fd) catch {};
        if (busy.has(fd)) return -E.TXTBSY;
    } else |_| {};
    kern.setattr(path, kern.Attr.size_bit, &.{ .size = len }) catch return kerr();
    _ = file_writes.fetchAdd(1, .monotonic);
    return 0;
}

fn readlink(p: *Process, dirfd: i32, path_va: u64, buf: u64, len: u64) Err!i64 {
    const path = try pathArg(p, path_va, &p.name_buf);
    if (path.len == 0) return -E.NOENT;
    if (@as(i64, @bitCast(len)) <= 0) return -E.INVAL;
    // /proc's links are served here: devlinux has no links of its own.
    if (procLink(p, path)) |target| {
        const n = @min(target.len, len);
        try p.writeMem(buf, target[0..n]);
        return @intCast(n);
    }
    const target = at(dirfd, path, []u8, kern.readlink, .{ path, &p.name2_buf }) catch {
        // EINVAL for a file that isn't a link; ENOENT if it's missing.
        return if (statExists(dirfd, path)) -E.INVAL else kerr();
    };
    const n = @min(target.len, len);
    try p.writeMem(buf, target[0..n]);
    return @intCast(n);
}

/// The target of a /proc link: /proc/self/exe, /proc/self/cwd and
/// /proc/self/fd/N for the calling process.
fn procLink(p: *Process, path: []const u8) ?[]const u8 {
    const r = procSelf(p, path) orelse return null;
    if (std.mem.eql(u8, r, "exe")) return p.exe[0..p.exe_len];
    if (std.mem.eql(u8, r, "cwd")) return kc.getcwd(&p.name2_buf) catch null;
    if (std.mem.startsWith(u8, r, "fd/")) {
        const fd = std.fmt.parseInt(i32, r[3..], 10) catch return null;
        if (fd < 0) return null;
        const info = kc.fdInfo(fd) catch return null;
        if (info.dc == '|') return std.fmt.bufPrint(&p.name2_buf, "pipe:[{d}]", .{info.qpath}) catch null;
        // A pty's side by its Linux name, however it was opened
        // (TIOCGPTPEER, /dev/tty), for ttyname.
        if (info.dc == pty_dc and !info.dir) return if (info.qpath & 0xf == pty_qslave)
            std.fmt.bufPrint(&p.name2_buf, "/dev/pts/{d}", .{info.qpath >> 4}) catch null
        else
            "/dev/ptmx";
        kern.fd2path(@intCast(fd), &p.name2_buf) catch return null;
        return std.mem.sliceTo(&p.name2_buf, 0);
    }
    return null;
}

/// What follows /proc/self/, /proc/thread-self/, or /proc/<own pid>/ in
/// path, or null.
fn procSelf(p: *Process, path: []const u8) ?[]const u8 {
    const self_prefixes = [_][]const u8{ "/proc/self/", "/proc/thread-self/" };
    for (self_prefixes) |pre| if (std.mem.startsWith(u8, path, pre)) return path[pre.len..];
    if (!std.mem.startsWith(u8, path, "/proc/")) return null;
    const r = path["/proc/".len..];
    const slash = std.mem.indexOfScalar(u8, r, '/') orelse return null;
    const pid = std.fmt.parseInt(u32, r[0..slash], 10) catch return null;
    if (pid != p.pid) return null;
    return r[slash + 1 ..];
}

/// The exe's path in buf, if path is the calling process's
/// /proc/self/exe: an open or a stat that follows the link reaches the
/// program's file, as on Linux, where devlinux's /proc has only an empty
/// entry. rustup-init.sh reads the first bytes of /proc/self/exe to tell
/// a 64-bit system from a 32-bit one.
fn procExe(p: *Process, path: []const u8, buf: *[256 + 1]u8) ?[:0]const u8 {
    const r = procSelf(p, path) orelse return null;
    if (!std.mem.eql(u8, r, "exe") or p.exe_len == 0 or p.exe[0] != '/') return null;
    @memcpy(buf[0..p.exe_len], p.exe[0..p.exe_len]);
    buf[p.exe_len] = 0;
    return buf[0..p.exe_len :0];
}

/// N, if path is the calling process's /proc/self/fd/N.
fn procFd(p: *Process, path: []const u8) ?u31 {
    const r = procSelf(p, path) orelse return null;
    if (!std.mem.startsWith(u8, r, "fd/")) return null;
    return std.fmt.parseInt(u31, r[3..], 10) catch null;
}

// Terminal.

const TCGETS = 0x5401;
const TCSETS = 0x5402;
const TCSETSW = 0x5403;
const TCSETSF = 0x5404;
const TIOCGPGRP = 0x540f;
const TIOCSPGRP = 0x5410;
const TIOCGWINSZ = 0x5413;
const TIOCSWINSZ = 0x5414;
const FIONREAD = 0x541b;
const FIONBIO = 0x5421;
const FIOCLEX = 0x5451;
const FIONCLEX = 0x5450;
const TIOCSCTTY = 0x540e;
const TIOCGSID = 0x5429;

const ICANON = 0o2;
const ECHO = 0o10;
const VTIME = 5;
const VMIN = 6;

/// How long a read on the console waits for input when the termios is
/// non-canonical with VMIN 0, in ms (VTIME's tenths of a second; 0 is a
/// poll, as btop's input loop needs), or null for an ordinary read.
fn consoleReadWait(p: *const Process) ?i32 {
    if (!p.console_tty) return null;
    const t = &console_term.bytes;
    const lflag = std.mem.readInt(u32, t[12..16], .little);
    if (lflag & ICANON != 0 or t[17 + VMIN] != 0) return null;
    return @as(i32, t[17 + VTIME]) * 100;
}

fn isConsole(fd: i32) bool {
    const info = kc.fdInfo(fd) catch return false;
    return info.dc == 'y' or (info.dc == 'c' and !info.dir);
}

fn ioctl(p: *Process, fd: i32, req: u32, arg: u64) Err!i64 {
    if (fd < 0) return -E.BADF;
    switch (req) {
        FIOCLEX, FIONCLEX => {
            kc.setCloexec(fd, req == FIOCLEX) catch return -E.BADF;
            return 0;
        },
        FIONBIO => {
            var b: [4]u8 = undefined;
            try p.readMem(arg, &b);
            var f = flagsOf(p, fd);
            f.nonblock = std.mem.readInt(u32, &b, .little) != 0;
            setFlags(p, fd, f);
            return 0;
        },
        FIONREAD => {
            _ = kc.fdInfo(fd) catch return -E.BADF;
            if (sockOf(p, fd) != null) {
                const n = kc.sockNread(fd);
                if (n < 0) return n;
                try p.writeU32(arg, @intCast(@min(n, std.math.maxInt(u32))));
                return 0;
            }
            try p.writeU32(arg, kc.ptyQueued(fd, .read) orelse 0);
            return 0;
        },
        else => {},
    }
    _ = kc.fdInfo(fd) catch return -E.BADF;
    if (req >= SIOCGIFNAME and req <= SIOCGIFINDEX and (sockOf(p, fd) != null or unixOf(p, fd) != null)) return ifIoctl(p, req, arg);
    if (kc.ptyGet(fd)) |st| return ptyIoctl(p, fd, st, req, arg);
    // A window's cons gets a terminal on its first terminal call
    // (design/linux-window-tty.md): fd is the pair's slave from then on.
    if (connectsWindow(req)) if (windowConsole(fd)) |w| {
        if (connectWindow(p, w.key, w.path_buf[0..w.path_len])) if (kc.ptyGet(fd)) |st| return ptyIoctl(p, fd, st, req, arg);
        return -E.NOTTY;
    };
    if (!isConsole(fd) or !p.console_tty) return -E.NOTTY;
    const con = &console_term;
    switch (req) {
        TCGETS => {
            // The kernel's struct termios is 36 bytes. C libraries keep a
            // larger one, but Go's is 44, so more would clobber its stack.
            try p.writeMem(arg, con.bytes[0..36]);
            return 0;
        },
        TCSETS, TCSETSW, TCSETSF => {
            var b: [60]u8 = undefined;
            try p.readMem(arg, b[0..36]);
            @memcpy(con.bytes[0..36], b[0..36]);
            // The host terminal follows ICANON, ECHO and ICRNL: off,
            // ICANON is raw mode, ECHO alone keeps the line discipline,
            // for password prompts (`read -s`, Go's term.ReadPassword),
            // and ICRNL off in raw mode passes Enter as CR, which fzf
            // and readline-style editors tell from Ctrl-J.
            const iflag = std.mem.readInt(u32, con.bytes[0..4], .little);
            const lflag = std.mem.readInt(u32, con.bytes[12..16], .little);
            const ICRNL = 0o400;
            const info = kc.fdInfo(fd) catch return -E.BADF;
            if (info.dc == 'y') kern.setConsoleMode(info.dev, lflag & ICANON == 0, lflag & ECHO != 0, iflag & ICRNL != 0);
            return 0;
        },
        TIOCGWINSZ => {
            // The host terminal's size, or 80x24 if it can't say.
            const info = kc.fdInfo(fd) catch return -E.BADF;
            const rc: [2]u16 = (if (info.dc == 'y') kern.consoleSize(info.dev) else null) orelse .{ 24, 80 };
            var b: [8]u8 = @splat(0);
            std.mem.writeInt(u16, b[0..2], rc[0], .little);
            std.mem.writeInt(u16, b[2..4], rc[1], .little);
            try p.writeMem(arg, &b);
            return 0;
        },
        TIOCSWINSZ, TIOCSCTTY => return 0,
        TIOCGPGRP => {
            try p.writeU32(arg, if (con.fg != 0) con.fg else p.pgid);
            return 0;
        },
        TIOCSPGRP => {
            var b: [4]u8 = undefined;
            try p.readMem(arg, &b);
            con.fg = std.mem.readInt(u32, &b, .little);
            return 0;
        },
        TIOCGSID => {
            try p.writeU32(arg, p.sid);
            return 0;
        },
        else => return -E.NOTTY,
    }
}

// Window consoles (design/linux-window-tty.md): a 9front terminal's
// `cons`, such as a rio, vt, or Run Command window's, that a Linux
// program asks a terminal question of. The machine's bridge for it
// (src/machine.zig) holds the window raw and copies bytes between it and
// a pty pair's master; the program's fds for the window move to the
// slave, whose line discipline then serves it as any pty's does.

/// The terminal calls that connect a window console.
fn connectsWindow(req: u32) bool {
    return switch (req) {
        TCGETS, TCSETS, TCSETSW, TCSETSF, TCGETS2, TCSETS2, TCSETSW2, TCSETSF2, TIOCGWINSZ, TIOCGPGRP, TIOCSPGRP, TIOCSCTTY => true,
        else => false,
    };
}

const WindowCons = struct {
    key: ConsKey,
    path_buf: [256]u8 = undefined,
    path_len: usize = 0,
};

/// Whether fd is a window console: its path ends in /cons, a consctl is
/// beside it in the 9front namespace, and it isn't h9's own console.
fn windowConsole(fd: i32) ?WindowCons {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dir or info.dc == 'c' or info.dc == 'y' or info.dc == pty_dc) return null;
    var w: WindowCons = .{ .key = .of(info) };
    kern.fd2path(@intCast(fd), &w.path_buf) catch return null;
    const path = std.mem.sliceTo(&w.path_buf, 0);
    if (!std.mem.endsWith(u8, path, "/cons")) return null;
    w.path_len = path.len;
    // The path is the 9front namespace's, where the window's terminal
    // bound it.
    var cb: [264]u8 = undefined;
    const ctl = std.fmt.bufPrintSentinel(&cb, "{s}ctl", .{path}, 0) catch return null;
    const swap = kc.inView();
    if (swap) kc.setSlash(false) catch return null;
    defer if (swap) kc.setSlash(true) catch {};
    var sb: [512]u8 = undefined;
    _ = kern.stat(ctl, &sb) catch return null;
    return w;
}

/// Connects window console `key`, open as `path`, to its bridge's pair:
/// every fd of the process open on the window becomes a dup of the
/// slave, keeping its close-on-exec, and the slave becomes the caller's
/// controlling terminal if it has none. False leaves everything as it
/// was.
fn connectWindow(p: *Process, key: ConsKey, path: []const u8) bool {
    const f = p.host.bridge orelse return false;
    const r = f(p.host.ctx, p, key, path);
    if (r < 0) return false;
    var nb: [32]u8 = undefined;
    const spath = std.fmt.bufPrintSentinel(&nb, pty_dev ++ "/{d}", .{r}, 0) catch return false;
    const sfd = kern.open(spath, kern.ORDWR) catch return false;
    p.fdClosed(sfd);
    defer {
        p.fdClosed(sfd);
        kern.close(sfd) catch {};
    }
    // The table may change under a thread sharing it: what's looked at
    // is each fd as it is when its turn comes.
    const hi = kc.maxFd();
    var i: i32 = 0;
    while (i <= hi) : (i += 1) {
        if (i == sfd) continue;
        const info = kc.fdInfo(i) catch continue;
        if (!ConsKey.of(info).eql(key)) continue;
        _ = kern.dup(sfd, i) catch continue;
        kc.setCloexec(i, info.cexec) catch {};
    }
    if (kc.ptyBySid(p.sid) == null) {
        const st: kc.PtyState = .{ .sid = p.sid, .fg = p.pgid };
        _ = kc.ptySet(sfd, &st, kc.PtyState.sid_bit | kc.PtyState.fg_bit, .if_free) catch {};
    }
    // Resizes from before now aren't this process's to consume.
    const w = envU32("WINCH") orelse 0;
    p.g.lockSpin();
    for (p.g.members.items) |q| @atomicStore(u32, &q.winch_seen, w, .release);
    p.g.lock.unlock();
    return true;
}

/// Environment variable `name` of the caller's environment group, as a
/// decimal number, or null if it isn't set or isn't one.
pub fn envU32(name: []const u8) ?u32 {
    var pb: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&pb, "#e/{s}", .{name}, 0) catch return null;
    const efd = kern.open(path, kern.OREAD) catch return null;
    defer kern.close(efd) catch {};
    var b: [32]u8 = undefined;
    const n = kern.pread(efd, &b, 0) catch return null;
    const t = std.mem.trim(u8, std.mem.sliceTo(b[0..n], 0), " \t\n");
    return std.fmt.parseUnsigned(u32, t, 10) catch null;
}

/// Whether an `interrupt` note reaching p stands for a window resize it
/// hasn't consumed yet (design/linux-window-tty.md, "Resizes and notes"):
/// its controlling terminal is a bridged pair, and its window's WINCH is
/// ahead of the resize notes it has seen. If so, it consumes one, and
/// the note is dropped instead of becoming SIGINT; the bridge sends the
/// pair's foreground group SIGWINCH.
pub fn resizeNote(p: *Process) bool {
    const b = kc.ptySidBridge(p.sid) orelse return false;
    if (b & kc.PtyState.bridged == 0) return false;
    const w = envU32("WINCH") orelse return false;
    const seen = @atomicLoad(u32, &p.winch_seen, .acquire);
    if (w <= seen) return false;
    @atomicStore(u32, &p.winch_seen, seen + 1, .release);
    return true;
}

/// Whether a program exec'd with these fds should get TERM=dumb: one of
/// fds 0, 1, and 2 is a bridged slave whose window has no TERM.
fn wantsDumbTerm() bool {
    for (0..3) |i| {
        const st = kc.ptyGet(@intCast(i)) orelse continue;
        if (st.master == 0 and st.bridge & kc.PtyState.dumb != 0) return true;
    }
    return false;
}

/// envp, with TERM=dumb added if it has no TERM and the program runs on a
/// window that needs it (wantsDumbTerm).
fn dumbTerm(p: *Process, envp: [][:0]u8) Err![][:0]u8 {
    for (envp) |e| if (std.mem.startsWith(u8, e, "TERM=")) return envp;
    if (!wantsDumbTerm()) return envp;
    const t = p.gpa.dupeSentinel(u8, "TERM=dumb", 0) catch return error.NoMem;
    const out = p.gpa.realloc(envp, envp.len + 1) catch {
        p.gpa.free(t);
        return error.NoMem;
    };
    out[out.len - 1] = t;
    return out;
}

// The interface ioctls on a socket (linux/sockios.h), which Java's
// NetworkInterface makes: SIOCGIFCONF lists the IPv4 addresses, and the
// rest read one interface, by the name in a struct ifreq: a 16-byte name,
// then a union as big as struct ifmap, which holds two longs (24 bytes, 40
// in all, or 16 and 32 on i386).
const SIOCGIFNAME = 0x8910;
const SIOCGIFCONF = 0x8912;
const SIOCGIFFLAGS = 0x8913;
const SIOCGIFADDR = 0x8915;
const SIOCGIFBRDADDR = 0x8919;
const SIOCGIFNETMASK = 0x891b;
const SIOCGIFMTU = 0x8921;
const SIOCGIFHWADDR = 0x8927;
const SIOCGIFINDEX = 0x8933;
const IFREQ = 40;

fn ifIoctl(p: *Process, req: u32, arg: u64) Err!i64 {
    var ab: [32]netlink.Addr = undefined;
    var lb: [2]netlink.Addr = undefined;
    var hb: [32]kc.IfAddr = undefined;
    const addrs = ifAddrs(&ab, &lb, &hb);
    // The guest's struct ifreq: 32 bytes on i386, whose ifmap's longs are
    // 4 bytes each. Reading or writing 40 there runs past the struct.
    const size: usize = if (p.is32()) 32 else IFREQ;
    if (req == SIOCGIFCONF) {
        // struct ifconf: int ifc_len, then (aligned to a pointer, at 4 on
        // i386 and 8 elsewhere) the buffer, or null to ask how much room
        // the list needs.
        const room: usize = @intCast(@max(0, @as(i32, @bitCast(try p.readU32(arg)))));
        const buf = try p.readPtr(arg + p.longSize());
        var n: usize = 0;
        for (addrs) |a| {
            if (!netlink.isV4(&a.ip)) continue;
            if (buf != 0) {
                if ((n + 1) * size > room) break;
                var r: [IFREQ]u8 = @splat(0);
                ifrName(&r, a.name);
                sockaddrIn(r[16..32], a.ip[12..16].*);
                try p.writeMem(buf + n * size, r[0..size]);
            }
            n += 1;
        }
        try p.writeU32(arg, @intCast(n * size));
        return 0;
    }
    var r: [IFREQ]u8 = @splat(0);
    try p.readMem(arg, r[0..size]);
    if (req == SIOCGIFNAME) {
        // By index, at 16.
        const want = std.mem.readInt(i32, r[16..20], .little);
        for (addrs) |a| if (a.index == want) {
            ifrName(&r, a.name);
            try p.writeMem(arg, r[0..16]);
            return 0;
        };
        return -E.NODEV;
    }
    const name = std.mem.sliceTo(r[0..16], 0);
    // The interface's first IPv4 address, or its first if it has none.
    var found: ?netlink.Addr = null;
    for (addrs) |a| if (std.mem.eql(u8, a.name, name)) {
        if (found == null or (!netlink.isV4(&found.?.ip) and netlink.isV4(&a.ip))) found = a;
    };
    const a = found orelse return -E.NODEV;
    const v4 = netlink.isV4(&a.ip);
    const mask: u32 = if (a.prefix == 0) 0 else ~@as(u32, 0) << @intCast(32 - @min(a.prefix, 32));
    const ip = std.mem.readInt(u32, a.ip[12..16], .big);
    var u: [24]u8 = @splat(0);
    switch (req) {
        SIOCGIFFLAGS => {
            var f: u16 = 0;
            if (a.up) f |= 0x1 | 0x40; // IFF_UP, IFF_RUNNING
            f |= if (a.loopback) 0x8 else 0x2 | 0x1000; // IFF_LOOPBACK, or IFF_BROADCAST and IFF_MULTICAST
            std.mem.writeInt(u16, u[0..2], f, .little);
        },
        SIOCGIFINDEX => std.mem.writeInt(i32, u[0..4], @intCast(a.index), .little),
        SIOCGIFMTU => std.mem.writeInt(i32, u[0..4], @intCast(a.mtu), .little),
        SIOCGIFADDR, SIOCGIFNETMASK, SIOCGIFBRDADDR => {
            if (!v4) return -E.ADDRNOTAVAIL;
            if (req == SIOCGIFBRDADDR and a.loopback) return -E.ADDRNOTAVAIL;
            var b: [4]u8 = undefined;
            std.mem.writeInt(u32, &b, switch (req) {
                SIOCGIFADDR => ip,
                SIOCGIFNETMASK => mask,
                else => ip | ~mask,
            }, .big);
            sockaddrIn(u[0..16], b);
        },
        SIOCGIFHWADDR => {
            // No hardware address: zeros, as a tunnel's.
            std.mem.writeInt(u16, u[0..2], if (a.loopback) 772 else 1, .little); // ARPHRD_LOOPBACK, ARPHRD_ETHER
        },
        else => return -E.INVAL,
    }
    try p.writeMem(arg + 16, u[0 .. size - 16]);
    return 0;
}

fn ifrName(r: *[IFREQ]u8, name: []const u8) void {
    @memset(r[0..16], 0);
    @memcpy(r[0..@min(name.len, 15)], name[0..@min(name.len, 15)]);
}

fn sockaddrIn(dst: []u8, ip: [4]u8) void {
    @memset(dst[0..16], 0);
    std.mem.writeInt(u16, dst[0..2], 2, .little); // AF_INET
    @memcpy(dst[4..8], &ip);
}

/// The console's termios and foreground group. One machine's console at a
/// time uses it today; the termios is kept here rather than per machine.
pub const Termios = struct {
    bytes: [60]u8,
    fg: u32 = 0,
};

pub var console_term: Termios = .{ .bytes = defaultTermios() };

fn defaultTermios() [60]u8 {
    var b: [60]u8 = @splat(0);
    // c_iflag ICRNL|IXON, c_oflag OPOST|ONLCR, c_cflag CS8|CREAD|B38400,
    // c_lflag ISIG|ICANON|ECHO|ECHOE|ECHOK|IEXTEN|ECHOCTL|ECHOKE.
    std.mem.writeInt(u32, b[0..4], 0o400 | 0o2000, .little);
    std.mem.writeInt(u32, b[4..8], 0o1 | 0o4, .little);
    std.mem.writeInt(u32, b[8..12], 0o60 | 0o200 | 0o17, .little);
    std.mem.writeInt(u32, b[12..16], 0o1 | 0o2 | 0o10 | 0o20 | 0o40 | 0o100000 | 0o1000 | 0o4000, .little);
    // c_cc from offset 17: VINTR ^C, VQUIT ^\, VERASE DEL, VKILL ^U, VEOF ^D,
    // VTIME 0, VMIN 1, VSTART ^Q, VSTOP ^S, VSUSP ^Z.
    const cc = [_]u8{ 3, 0x1c, 0x7f, 0x15, 4, 0, 1, 0, 0x11, 0x13, 0x1a };
    @memcpy(b[17..][0..cc.len], &cc);
    return b;
}

// Pseudoterminals (design/epoch-0/linux-pty.md): #τ, src/kern/dev/pty.zig, keeps
// each pair's queues and state, and applies its termios as a line
// discipline; the ioctls are served here from it, and VMIN 0 reads.

pub const pty_dc: u16 = 0x3c4; // 'τ'
const pty_dev = "#τ";
/// devpty's qid types, in a qid path's low four bits; the pair's number
/// is above them.
const pty_qptmx = 1;
const pty_qmaster = 2;
const pty_qslave = 3;

const TCSBRK = 0x5409;
const TCXONC = 0x540a;
const TCFLSH = 0x540b;
const TIOCOUTQ = 0x5411;
const TIOCNOTTY = 0x5422;
const TCSBRKP = 0x5425;
const TCGETS2 = 0x802c542a;
const TCSETS2 = 0x402c542b;
const TCSETSW2 = 0x402c542c;
const TCSETSF2 = 0x402c542d;
const TIOCGPTN = 0x80045430;
const TIOCSPTLCK = 0x40045431;
const TIOCGPTPEER = 0x5441;

/// Linux's device numbers for a pty, which glibc's grantpt and ttyname
/// check: ptmx (and every master) is 5,2, slave N is 136+N/256,N%256.
fn ptyRdev(qpath: u64) u64 {
    const n = qpath >> 4;
    return switch (qpath & 0xf) {
        pty_qslave => makedev(136 + @as(u32, @intCast(n >> 8)), @intCast(n & 0xff)),
        else => makedev(5, 2),
    };
}

fn makedev(major: u32, minor: u32) u64 {
    return (@as(u64, major & 0xfff) << 8) | (minor & 0xff) | (@as(u64, minor & ~@as(u32, 0xff)) << 12) | (@as(u64, major & ~@as(u32, 0xfff)) << 32);
}

/// A slave opened without O_NOCTTY by a session leader that setsid made
/// and that has no terminal becomes its controlling terminal, with the
/// leader's group in the foreground.
fn ptyOpened(p: *Process, fd: i32) void {
    if (!p.new_session or p.sid != p.pid) return;
    const info = kc.fdInfo(fd) catch return;
    if (info.dc != pty_dc or info.qpath & 0xf != pty_qslave) return;
    if (kc.ptyBySid(p.sid) != null) return;
    const st: kc.PtyState = .{ .sid = p.sid, .fg = p.pgid };
    _ = kc.ptySet(fd, &st, kc.PtyState.sid_bit | kc.PtyState.fg_bit, .if_free) catch {};
}

fn ptyIoctl(p: *Process, fd: i32, st_in: kc.PtyState, req: u32, arg: u64) Err!i64 {
    const S = kc.PtyState;
    var st = st_in;
    const master = st.master != 0;
    // Whether the pair is the caller's controlling terminal; a master
    // answers for its slave, as on Linux.
    const ours = st.sid != 0 and st.sid == p.sid;
    switch (req) {
        TIOCGPTN => {
            if (!master) return -E.NOTTY;
            try p.writeU32(arg, @intCast(st.n));
            return 0;
        },
        TIOCSPTLCK => {
            if (!master) return -E.NOTTY;
            st.locked = @intFromBool(try p.readU32(arg) != 0);
            _ = kc.ptySet(fd, &st, S.lock_bit, .set) catch return -E.BADF;
            return 0;
        },
        TIOCGPTPEER => {
            if (!master) return -E.NOTTY;
            return ptyPeer(p, st, @truncate(arg));
        },
        TCGETS => {
            // The kernel's struct termios is 36 bytes (see the console's).
            try p.writeMem(arg, st.termios[0..36]);
            return 0;
        },
        TCGETS2 => {
            // struct termios2: the same, and the input and output speeds.
            var b: [44]u8 = undefined;
            @memcpy(b[0..36], st.termios[0..36]);
            @memcpy(b[36..44], st.termios[36..44]);
            if (std.mem.allEqual(u8, b[36..44], 0)) {
                std.mem.writeInt(u32, b[36..40], 38400, .little);
                std.mem.writeInt(u32, b[40..44], 38400, .little);
            }
            try p.writeMem(arg, &b);
            return 0;
        },
        TCSETS, TCSETSW, TCSETSF, TCSETS2, TCSETSW2, TCSETSF2 => {
            const two = req == TCSETS2 or req == TCSETSW2 or req == TCSETSF2;
            try p.readMem(arg, st.termios[0..if (two) 44 else 36]);
            if (req == TCSETSF or req == TCSETSF2) kc.ptyFlush(fd, .read);
            _ = kc.ptySet(fd, &st, S.termios_bit, .set) catch return -E.BADF;
            return 0;
        },
        TIOCGWINSZ => {
            var b: [8]u8 = undefined;
            for (st.winsz, 0..) |v, i| std.mem.writeInt(u16, b[2 * i ..][0..2], v, .little);
            try p.writeMem(arg, &b);
            return 0;
        },
        TIOCSWINSZ => {
            var b: [8]u8 = undefined;
            try p.readMem(arg, &b);
            const old = st.winsz;
            for (&st.winsz, 0..) |*v, i| v.* = std.mem.readInt(u16, b[2 * i ..][0..2], .little);
            if (std.mem.eql(u16, &old, &st.winsz)) return 0;
            _ = kc.ptySet(fd, &st, S.winsz_bit, .set) catch return -E.BADF;
            // A new size is news to the foreground group.
            if (st.fg != 0) _ = p.host.kill(p.host.ctx, p, -@as(i64, st.fg), sig.SIGWINCH, null);
            return 0;
        },
        TIOCSCTTY => {
            if (p.sid != p.pid) return -E.PERM;
            if (ours) return 0;
            // Another session's terminal, unless root steals it (arg 1).
            if (st.sid != 0 and arg != 1) return -E.PERM;
            if (kc.ptyBySid(p.sid) != null) return -E.PERM;
            st.sid = p.sid;
            st.fg = p.pgid;
            _ = kc.ptySet(fd, &st, S.sid_bit | S.fg_bit, .set) catch return -E.BADF;
            return 0;
        },
        TIOCNOTTY => {
            if (!ours) return -E.NOTTY;
            // The session leader gives the terminal up for its session.
            if (p.sid == p.pid) {
                st.sid = 0;
                st.fg = 0;
                _ = kc.ptySet(fd, &st, S.sid_bit | S.fg_bit, .set) catch return -E.BADF;
            }
            return 0;
        },
        TIOCGPGRP => {
            if (!master and !ours) return -E.NOTTY;
            try p.writeU32(arg, st.fg);
            return 0;
        },
        TIOCSPGRP => {
            if (!ours) return -E.NOTTY;
            const pg = try p.readU32(arg);
            if (@as(i32, @bitCast(pg)) < 0) return -E.INVAL;
            st.fg = pg;
            _ = kc.ptySet(fd, &st, S.fg_bit, .set) catch return -E.BADF;
            return 0;
        },
        TIOCGSID => {
            if (st.sid == 0 or (!master and !ours)) return -E.NOTTY;
            try p.writeU32(arg, st.sid);
            return 0;
        },
        TIOCOUTQ => {
            try p.writeU32(arg, kc.ptyQueued(fd, .write) orelse 0);
            return 0;
        },
        TCFLSH => {
            // TCIFLUSH, TCOFLUSH, or TCIOFLUSH.
            switch (arg) {
                0 => kc.ptyFlush(fd, .read),
                1 => kc.ptyFlush(fd, .write),
                2 => {
                    kc.ptyFlush(fd, .read);
                    kc.ptyFlush(fd, .write);
                },
                else => return -E.INVAL,
            }
            return 0;
        },
        // There's no line to break or flow to stop.
        TCSBRK, TCSBRKP, TCXONC => return 0,
        else => return -E.NOTTY,
    }
}

/// A slave read's wait when its pair's termios is non-canonical with
/// VMIN 0, as consoleReadWait's for the console.
fn ptyReadWait(fd: i32) ?i32 {
    const st = kc.ptyGet(fd) orelse return null;
    const t = &st.termios;
    const lflag = std.mem.readInt(u32, t[12..16], .little);
    if (lflag & ICANON != 0 or t[17 + VMIN] != 0) return null;
    return @as(i32, t[17 + VTIME]) * 100;
}

/// TIOCGPTPEER: the master's slave, opened with `flags` (O_ACCMODE,
/// O_NONBLOCK, and O_CLOEXEC), without the path to it.
fn ptyPeer(p: *Process, st: kc.PtyState, flags: u32) Err!i64 {
    var omode: c_int = switch (flags & O_ACCMODE) {
        0 => kern.OREAD,
        1 => kern.OWRITE,
        else => kern.ORDWR,
    };
    if (flags & O_CLOEXEC != 0) omode |= OCEXEC;
    var b: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b, pty_dev ++ "/{d}", .{st.n}, 0) catch unreachable;
    const fd = kern.open(path, omode) catch return kerr();
    p.fdClosed(fd);
    if (flags & O_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
    if (flags & O_NOCTTY == 0) ptyOpened(p, fd);
    return fd;
}

// Processes.

/// The exits string for a Linux exit status: "" for 0, else the number
/// in decimal, as APE's _exit writes it.
/// -errno for clone flags h9 doesn't serve, or null. Threads need
/// CLONE_THREAD, CLONE_SIGHAND and CLONE_VM together, as Linux does; memory
/// is shared only with threads and vfork (design/epoch-0/linux-threads.md).
/// clone's thread pointer: the value itself, or on i386 the base of the
/// struct user_desc it points at (design/epoch-0/linux-i386.md, "TLS").
fn cloneTls(p: *Process, flags: u64, tls: u64) Err!u64 {
    if (!p.is32() or flags & CLONE_SETTLS == 0) return tls;
    return try p.readU32(tls + 4);
}

fn cloneCheck(flags: u64) ?i64 {
    if (flags & CLONE_NEW_ANY != 0) return -E.PERM;
    if (flags & CLONE_THREAD != 0 and flags & CLONE_SIGHAND == 0) return -E.INVAL;
    if (flags & CLONE_SIGHAND != 0 and flags & CLONE_VM == 0) return -E.INVAL;
    if (flags & CLONE_VM != 0 and flags & (CLONE_VFORK | CLONE_THREAD) == 0) return -E.NOSYS;
    return null;
}

fn exitString(p: *Process, code: u32) []const u8 {
    if (code == 0) return "";
    return std.fmt.bufPrint(&p.msg, "{d}", .{code}) catch "1";
}

fn execve(p: *Process, dirfd: i32, path_va: u64, argv_va: u64, envp_va: u64, flags: u32) Err!Outcome {
    _ = flags;
    const raw = try pathArg(p, path_va, &p.name_buf);
    if (raw.len == 0) return ret(-E.NOENT);
    // A relative path with a dirfd: its directory's path, joined.
    var pathbuf: [4096]u8 = undefined;
    const path: []const u8 = if (dirfd != AT_FDCWD and raw[0] != '/') blk: {
        kern.fd2path(@intCast(@max(dirfd, 0)), &pathbuf) catch return ret(-E.BADF);
        const d = std.mem.sliceTo(&pathbuf, 0);
        break :blk std.fmt.bufPrint(&p.name2_buf, "{s}/{s}", .{ d, raw }) catch return ret(-E.NAMETOOLONG);
    } else raw;
    // /proc/self/exe is a link to the program: exec it, not the entry
    // (os/exec of os.Executable, re-exec through /proc/self/exe).
    var exe_buf: [256 + 1]u8 = undefined;
    const target: []const u8 = if (path[0] == '/') procExe(p, path, &exe_buf) orelse path else path;
    const owned = p.gpa.dupeSentinel(u8, target, 0) catch return error.NoMem;
    errdefer p.gpa.free(owned);
    const argv = try strings(p, argv_va);
    errdefer freeStrings(p.gpa, argv);
    const envp0 = try strings(p, envp_va);
    const envp = dumbTerm(p, envp0) catch |e| {
        freeStrings(p.gpa, envp0);
        return e;
    };
    return .{ .exec = .{ .path = owned, .argv = argv, .envp = envp } };
}

fn strings(p: *Process, va: u64) Err![][:0]u8 {
    var list: std.ArrayList([:0]u8) = .empty;
    errdefer {
        for (list.items) |s| p.gpa.free(s);
        list.deinit(p.gpa);
    }
    if (va == 0) return list.toOwnedSlice(p.gpa) catch error.NoMem;
    var total: usize = 0;
    var i: u64 = 0;
    while (true) : (i += 1) {
        const ptr = try p.readPtr(va + p.longSize() * i);
        if (ptr == 0) break;
        const s = try p.stringAlloc(ptr, 128 << 10);
        total += s.len + 1;
        list.append(p.gpa, s) catch {
            p.gpa.free(s);
            return error.NoMem;
        };
        if (total > 2 << 20 or list.items.len > 1 << 16) return error.TooBig;
    }
    return list.toOwnedSlice(p.gpa) catch error.NoMem;
}

fn freeStrings(gpa: std.mem.Allocator, s: [][:0]u8) void {
    for (s) |x| gpa.free(x);
    gpa.free(s);
}

const WNOHANG = 1;
const WUNTRACED = 2;

/// The Linux wait status for a Plan 9 exit string (design/0018,
/// "Processes"): "" is 0, a decimal number is that exit code, "linux:
/// signal N" is killed by N, a fault is killed by SIGSEGV, and anything
/// else is exit status 1.
pub fn waitStatus(msg: []const u8) u32 {
    if (msg.len == 0) return 0;
    if (std.fmt.parseInt(u32, msg, 10)) |n| return (n & 0xff) << 8 else |_| {}
    // 9front's wait message prefixes the exits string with "name pid: ".
    var m = msg;
    if (std.mem.indexOf(u8, m, ": ")) |i| {
        const head = m[0..i];
        if (std.mem.lastIndexOfScalar(u8, head, ' ')) |sp| {
            if (std.fmt.parseInt(u32, head[sp + 1 ..], 10)) |_| m = m[i + 2 ..] else |_| {}
        }
    }
    if (std.fmt.parseInt(u32, m, 10)) |n| return (n & 0xff) << 8 else |_| {}
    if (std.mem.startsWith(u8, m, "linux: signal ") or std.mem.startsWith(u8, m, "sys: trap: fault"))
        if (sig.noteSignal(m)) |s| return s.signo;
    return 1 << 8;
}

/// Parses an await message: "pid user sys real 'msg'".
fn parseWait(text: []const u8) ?WaitRec {
    var it = std.mem.tokenizeScalar(u8, text, ' ');
    const pid = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const user = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch 0;
    const sys_ = std.fmt.parseInt(u64, it.next() orelse return null, 10) catch 0;
    _ = it.next() orelse return null;
    const q = std.mem.indexOfScalar(u8, text, '\'') orelse return .{ .pid = pid, .status = 0, .user_ms = user, .sys_ms = sys_ };
    var msg = text[q + 1 ..];
    if (msg.len > 0 and msg[msg.len - 1] == '\'') msg = msg[0 .. msg.len - 1];
    // %q doubles quotes inside.
    var buf: [kern.ERRMAX]u8 = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < msg.len and n < buf.len) : (i += 1) {
        buf[n] = msg[i];
        n += 1;
        if (msg[i] == '\'' and i + 1 < msg.len and msg[i + 1] == '\'') i += 1;
    }
    return .{ .pid = pid, .status = waitStatus(buf[0..n]), .user_ms = user, .sys_ms = sys_ };
}

fn matches(p: *Process, want: i32, w: WaitRec) bool {
    if (want > 0) return w.pid == want;
    if (want == -1) return true;
    const pg: u32 = if (want == 0) p.pgid else @intCast(-want);
    const g = p.host.pgidOf(p.host.ctx, w.pid) orelse return true;
    return g == pg;
}

/// Finds a matching exit: from those stashed, then from await.
/// A wait record, none yet (only without `block`), or no children at all.
const Reaped = union(enum) { rec: WaitRec, none, nochild };

fn reap(p: *Process, want: i32, block: bool, peek: bool) Err!Reaped {
    for (p.waits.items, 0..) |w, i| if (matches(p, want, w)) {
        return .{ .rec = if (peek) w else p.waits.orderedRemove(i) };
    };
    var buf: [kern.ERRMAX + 128]u8 = undefined;
    while (true) {
        // The kernel picks a pid; a process group is matched here, and
        // other records kept for a later wait.
        const n = kc.await(&buf, block, want, peek and want > 0) catch {
            const e = kerr();
            if (e == -E.INTR) return error.Fault; // see wait4
            return .nochild;
        };
        if (n == 0) return .none;
        const w = parseWait(buf[0..n]) orelse continue;
        if (peek and want > 0) return .{ .rec = w };
        countChild(p, w);
        if (matches(p, want, w)) {
            if (peek) p.waits.append(p.gpa, w) catch return error.NoMem;
            return .{ .rec = w };
        }
        p.waits.append(p.gpa, w) catch return error.NoMem;
    }
}

fn wait4(p: *Process, pid: i32, status_va: u64, options: u32, ru_va: u64) Err!i64 {
    const w = switch (reap(p, pid, options & WNOHANG == 0, false) catch |e| switch (e) {
        error.Fault => return -E.INTR,
        else => return e,
    }) {
        .rec => |w| w,
        .none => return 0,
        .nochild => return -E.CHILD,
    };
    if (status_va != 0) try p.writeU32(status_va, w.status);
    if (ru_va != 0) try writeRusage(p, ru_va, waitTimes(w), 0);
    return w.pid;
}

fn waitTimes(w: WaitRec) cputime.Times {
    return .{ .user_ns = w.user_ms * std.time.ns_per_ms, .sys_ns = w.sys_ms * std.time.ns_per_ms };
}

/// Counts a reaped child's time in the group's RUSAGE_CHILDREN.
fn countChild(p: *Process, w: WaitRec) void {
    p.g.lockSpin();
    defer p.g.lock.unlock();
    p.g.cpu_children = p.g.cpu_children.add(waitTimes(w));
}

/// This thread's CPU time since it started.
pub fn threadCpu(p: *const Process) cputime.Times {
    return cputime.thread().since(p.cpu0);
}

/// The group's CPU time: the members that ended, and the caller. (Other
/// live threads' time isn't counted until they end.)
pub fn groupCpu(p: *Process) cputime.Times {
    p.g.lockSpin();
    defer p.g.lock.unlock();
    return p.g.cpu_ended.add(threadCpu(p));
}

/// Ends this thread's accounting: its time goes to the group's.
pub fn threadCpuEnd(p: *Process) void {
    const t = threadCpu(p);
    p.g.lockSpin();
    defer p.g.lock.unlock();
    p.g.cpu_ended = p.g.cpu_ended.add(t);
}

/// For the leader, last: the time its wait record reports, the group's
/// and its reaped children's, as Linux's wait4 counts it.
pub fn reportCpu(p: *Process) void {
    p.g.lockSpin();
    const t = p.g.cpu_ended.add(p.g.cpu_children);
    p.g.lock.unlock();
    kc.setCputime(t.user_ns / std.time.ns_per_ms, t.sys_ns / std.time.ns_per_ms);
}

fn getrusage(p: *Process, who: i32, ru_va: u64) Err!i64 {
    const RUSAGE_SELF = 0;
    const RUSAGE_CHILDREN = -1;
    const RUSAGE_THREAD = 1;
    const t: cputime.Times = switch (who) {
        RUSAGE_SELF => groupCpu(p),
        RUSAGE_THREAD => threadCpu(p),
        RUSAGE_CHILDREN => blk: {
            p.g.lockSpin();
            defer p.g.lock.unlock();
            break :blk p.g.cpu_children;
        },
        else => return -E.INVAL,
    };
    const rss_kb = if (who == RUSAGE_CHILDREN) 0 else p.mm.bytes() / 1024;
    try writeRusage(p, ru_va, t, rss_kb);
    return 0;
}

/// struct rusage: ru_utime and ru_stime as timevals, then 14 longs, of
/// which only ru_maxrss (KiB) is kept.
fn writeRusage(p: *Process, va: u64, t: cputime.Times, maxrss_kb: u64) Err!void {
    if (p.is32()) {
        // i386: 32-bit timevals and longs, 72 bytes.
        var n: [72]u8 = @splat(0);
        std.mem.writeInt(u32, n[0..4], @truncate(t.user_ns / std.time.ns_per_s), .little);
        std.mem.writeInt(u32, n[4..8], @truncate(t.user_ns % std.time.ns_per_s / std.time.ns_per_us), .little);
        std.mem.writeInt(u32, n[8..12], @truncate(t.sys_ns / std.time.ns_per_s), .little);
        std.mem.writeInt(u32, n[12..16], @truncate(t.sys_ns % std.time.ns_per_s / std.time.ns_per_us), .little);
        std.mem.writeInt(u32, n[16..20], @truncate(maxrss_kb), .little);
        return p.writeMem(va, &n);
    }
    var b: [144]u8 = @splat(0);
    std.mem.writeInt(u64, b[0..8], t.user_ns / std.time.ns_per_s, .little);
    std.mem.writeInt(u64, b[8..16], t.user_ns % std.time.ns_per_s / std.time.ns_per_us, .little);
    std.mem.writeInt(u64, b[16..24], t.sys_ns / std.time.ns_per_s, .little);
    std.mem.writeInt(u64, b[24..32], t.sys_ns % std.time.ns_per_s / std.time.ns_per_us, .little);
    std.mem.writeInt(u64, b[32..40], maxrss_kb, .little);
    try p.writeMem(va, &b);
}

fn waitid(p: *Process, idtype: u32, id: u32, info_va: u64, options: u32, ru_va: u64) Err!i64 {
    const P_ALL = 0;
    const P_PID = 1;
    const P_PGID = 2;
    const WEXITED = 4;
    const WNOHANG_ID = 1;
    const WNOWAIT = 0x01000000;
    if (options & WEXITED == 0) return -E.INVAL;
    const want: i32 = switch (idtype) {
        P_ALL => -1,
        P_PID => @intCast(id),
        P_PGID => if (id == 0) 0 else -@as(i32, @intCast(id)),
        else => return -E.INVAL,
    };
    const w = switch (reap(p, want, options & WNOHANG_ID == 0, options & WNOWAIT != 0) catch |e| switch (e) {
        error.Fault => return -E.INTR,
        else => return e,
    }) {
        .rec => |w| w,
        .nochild => return -E.CHILD,
        .none => {
            if (info_va != 0) try p.writeMem(info_va, &@as([128]u8, @splat(0)));
            return 0;
        },
    };
    if (info_va != 0) {
        var b: [128]u8 = @splat(0);
        const CLD_EXITED = 1;
        const CLD_KILLED = 2;
        std.mem.writeInt(u32, b[0..4], sig.SIGCHLD, .little);
        const killed = w.status & 0x7f != 0;
        std.mem.writeInt(u32, b[8..12], if (killed) CLD_KILLED else CLD_EXITED, .little);
        // The union starts after a pad on 64-bit (at 16), at 12 on i386.
        const u: usize = if (p.is32()) 12 else 16;
        std.mem.writeInt(u32, b[u..][0..4], w.pid, .little);
        std.mem.writeInt(u32, b[u + 8 ..][0..4], if (killed) w.status & 0x7f else (w.status >> 8) & 0xff, .little);
        try p.writeMem(info_va, &b);
    }
    if (ru_va != 0) try writeRusage(p, ru_va, waitTimes(w), 0);
    return 0;
}

// Memory.

const MAP_SHARED = 1;
const MAP_PRIVATE = 2;
const MAP_FIXED = 0x10;
const MAP_ANONYMOUS = 0x20;
const MAP_GROWSDOWN = 0x100;
const MAP_FIXED_NOREPLACE = 0x100000;

/// What mmap's file mappings take their pages from: the file's shared
/// pages (shmfile.zig).
const FileCtx = struct {
    engine: engine.Engine,
    file: locks.Key,
    fd: u31,
    path: []const u8,
    writable: bool,
    first: u64 = 0,
    failed: bool = false,

    fn pagesAt(x: *FileCtx, fi: u64) mm.Error!*mm.Pages {
        return shmfile.pagesFor(x.engine, x.file, fi, x.fd, x.path, x.writable) catch |e| switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.NoSpace => error.NoSpace,
            error.Io => {
                x.failed = true;
                return error.BadAddress;
            },
        };
    }
};

/// The files of running executables whose pages are read from the file
/// as they're touched (`LazyFile.openExec`), by lock key, with how many
/// images map each. A Linux open of one for writing, or a truncate of it
/// by path, fails with ETXTBSY, as on Linux (`busy.check`). A rename over
/// it is fine: the image keeps the old file. Writes through an fd opened
/// for writing before the exec, and from 9front programs, aren't refused.
const busy = struct {
    const gpa = @import("../../web.zig").gpa;
    var mutex: std.atomic.Mutex = .unlocked;
    var table: std.AutoHashMapUnmanaged(locks.Key, u32) = .empty;
    /// Entries, so opens can skip the table when no image is busy.
    var live: std.atomic.Value(usize) = .init(0);

    fn lock() void {
        while (!mutex.tryLock()) std.atomic.spinLoopHint();
    }

    /// Marks `k` busy once more; false if there's no memory to.
    fn add(k: locks.Key) bool {
        lock();
        defer mutex.unlock();
        const e = table.getOrPut(gpa, k) catch return false;
        if (!e.found_existing) {
            e.value_ptr.* = 0;
            _ = live.fetchAdd(1, .monotonic);
        }
        e.value_ptr.* += 1;
        return true;
    }

    fn drop(k: locks.Key) void {
        lock();
        defer mutex.unlock();
        const e = table.getPtr(k) orelse return;
        e.* -= 1;
        if (e.* == 0) {
            _ = table.remove(k);
            _ = live.fetchSub(1, .monotonic);
        }
    }

    fn any() bool {
        return live.load(.monotonic) != 0;
    }

    /// Whether fd's file is a busy executable's.
    fn has(fd: i32) bool {
        if (!any()) return false;
        const k = fileKey(fd) orelse return false;
        lock();
        defer mutex.unlock();
        return table.contains(k);
    }
};

/// The file of a lazily filled private mapping (`mm.Src`): a reference
/// to the fd's channel, which outlives the fd. exec's segments use one
/// too (elf.load). A regular file's chunks are shared through the page
/// cache (pagecache.zig) where a mapping covers them whole.
pub const LazyFile = struct {
    src: mm.Src = .{ .fill = fill, .free = free },
    gpa: std.mem.Allocator,
    ch: *anyopaque,
    /// An executable's file, busy while this maps it (`openExec`).
    busy_key: ?locks.Key = null,
    /// The file as the page cache knows it, as of `open`.
    id: ?pagecache.Id = null,

    pub fn open(gpa: std.mem.Allocator, fd: i32) ?*LazyFile {
        const ch = kc.chanGet(fd) orelse return null;
        const lf = gpa.create(LazyFile) catch {
            kc.chanPut(ch);
            return null;
        };
        lf.* = .{ .gpa = gpa, .ch = ch, .id = cacheId(fd) };
        if (lf.id != null) lf.src.shared = shared;
        return lf;
    }

    /// fd's file's identity and version for the page cache, or null for
    /// anything but a regular file whose stat says when it changed.
    fn cacheId(fd: i32) ?pagecache.Id {
        if (fd < 0) return null;
        const k = fileKey(fd) orelse return null;
        var st: [512]u8 = undefined;
        const n = kern.fstat(@intCast(fd), &st) catch return null;
        if (n < 41) return null;
        return .{
            .file = k,
            .vers = std.mem.readInt(u32, st[9..13], .little),
            .mtime = std.mem.readInt(u32, st[29..33], .little),
            .length = std.mem.readInt(u64, st[33..41], .little),
        };
    }

    fn shared(s: *mm.Src, eng: engine.Engine, index: u64) ?pagecache.Shared {
        const lf: *LazyFile = @alignCast(@fieldParentPtr("src", s));
        return pagecache.get(eng, lf.id.?, index, lf, struct {
            fn f(l: *LazyFile, dst: []u8, off: u64) usize {
                return fill(&l.src, dst, off);
            }
        }.f);
    }

    /// `open` for an image exec loads, if fd's file holds `bytes`, the
    /// image exec read (`holds`). With `deny_write`, for the program
    /// itself, the file is busy (`busy`) until the last Mm mapping it lets
    /// go, as Linux denies writes to a running executable: its untouched
    /// pages are read from the file, so a rewrite in place would change
    /// the program under it. Linux lets the interpreter go after exec, and
    /// so does h9.
    pub fn openExec(gpa: std.mem.Allocator, fd: i32, bytes: []const u8, deny_write: bool) ?*LazyFile {
        const lf = open(gpa, fd) orelse return null;
        if (!lf.holds(bytes)) {
            lf.src.put();
            return null;
        }
        if (deny_write) if (fileKey(fd)) |k| if (busy.add(k)) {
            lf.busy_key = k;
        };
        return lf;
    }

    /// Whether the file holds exactly `bytes`, by its length and its
    /// first and last pages: exec opens the file it read again, and a
    /// file replaced in between mustn't fill the image's pages.
    pub fn holds(lf: *LazyFile, bytes: []const u8) bool {
        var buf: [4096]u8 = undefined;
        var one: [1]u8 = undefined;
        const past = kc.chanPread(lf.ch, &one, bytes.len) catch return false;
        if (past != 0) return false;
        const head = bytes[0..@min(bytes.len, buf.len)];
        const tail_off = bytes.len - @min(bytes.len, buf.len);
        for ([_]u64{ 0, tail_off }) |off| {
            const want = bytes[@intCast(off)..][0..head.len];
            var done: usize = 0;
            while (done < want.len) {
                const n = kc.chanPread(lf.ch, buf[done..want.len], off + done) catch return false;
                if (n == 0) return false;
                done += n;
            }
            if (!std.mem.eql(u8, buf[0..want.len], want)) return false;
        }
        return true;
    }

    fn fill(s: *mm.Src, dst: []u8, off: u64) usize {
        const lf: *LazyFile = @alignCast(@fieldParentPtr("src", s));
        var done: usize = 0;
        while (done < dst.len) {
            const n = kc.chanPread(lf.ch, dst[done..], off + done) catch break;
            if (n == 0) break;
            done += n;
        }
        @memset(dst[done..], 0);
        return done;
    }

    fn free(s: *mm.Src) void {
        const lf: *LazyFile = @alignCast(@fieldParentPtr("src", s));
        if (lf.busy_key) |k| busy.drop(k);
        kc.chanPut(lf.ch);
        lf.gpa.destroy(lf);
    }
};

fn mmap(p: *Process, addr: u64, len_in: u64, prot_bits: u32, flags: u32, fd: i32, off: u64) Err!i64 {
    if (len_in == 0) return -E.INVAL;
    const len = pageUp(len_in) orelse return -E.NOMEM;
    const top = mm.layout(p.mm).user_top;
    if (len > top) return -E.NOMEM;
    if (off % page != 0) return -E.INVAL;
    const shared = flags & 3 == MAP_SHARED or flags & 3 == 3;
    if (flags & 3 == 0) return -E.INVAL;
    const anon = flags & MAP_ANONYMOUS != 0;
    const prot = mm.protFromLinux(prot_bits);
    var info: ?kc.FdInfo = null;
    if (!anon) {
        if (fd < 0) return -E.BADF;
        info = kc.fdInfo(fd) catch return -E.BADF;
        if (info.?.dir) return -E.NODEV;
        if (info.?.mode == kern.OWRITE) return -E.ACCES;
        if (shared and prot.write and info.?.mode != kern.ORDWR) return -E.ACCES;
    }
    // Shared mappings are kept in chunks of their own, padded, so fork
    // can share them whole and processes mapping one file share its
    // pages (shmfile.zig): a file mapping sits at its offset's place in
    // its first chunk. A fixed one that can't, and a private mapping of
    // a file mapped shared, are overlays of the file's pages on chunks
    // that may hold other mappings (mm.insertFile).
    const fixed = flags & (MAP_FIXED | MAP_FIXED_NOREPLACE) != 0;
    // A private file mapping of a chunk or more sits at its offset's
    // place in a chunk too, unless it's fixed, so the chunks it covers
    // whole can be the page cache's (pagecache.zig).
    const placed = shared or (!anon and len >= mm.chunk_size);
    const delta: u64 = if (placed and !anon) off % mm.chunk_size else 0;
    const span = if (placed) std.mem.alignForward(u64, delta + len, mm.chunk_size) else len;
    var start: u64 = undefined;
    if (fixed) {
        if (addr % page != 0) return -E.INVAL;
        if (addr < mm.min_addr or addr >= top or len > top - addr) return -E.NOMEM;
        if (flags & MAP_FIXED_NOREPLACE != 0 and !p.mm.isFree(addr, addr + len)) return -E.EXIST;
        p.mm.unmap(addr, addr + len) catch return -E.NOMEM;
        start = addr;
    } else {
        const hint = std.mem.alignBackward(u64, addr, page);
        if (hint >= mm.min_addr and hint < top and len <= top - hint and !shared and p.mm.isFree(hint, hint + len)) {
            start = hint;
        } else {
            const at_ = mm.findFree(p.mm, span + if (placed) mm.chunk_size else 0) orelse return -E.NOMEM;
            start = if (placed) std.mem.alignForward(u64, at_, mm.chunk_size) + delta else at_;
        }
    }
    var v: mm.Vma = .{ .start = start, .end = start + len, .prot = prot, .shared = shared, .kind = if (anon) .anon else .file, .offset = off };
    var path: []const u8 = "";
    if (!anon) {
        if (kern.fd2path(@intCast(fd), &p.name2_buf)) |_| {
            path = std.mem.sliceTo(&p.name2_buf, 0);
            v.name = .init(path);
        } else |_| {}
    }
    if (shared and !anon) {
        if (path.len == 0) return -E.NODEV;
        var cx: FileCtx = .{ .engine = p.mm.engine, .file = lockKey(info.?), .fd = @intCast(fd), .path = path, .writable = prot.write };
        // A fixed mapping that isn't at its offset's place in a chunk, or
        // whose chunks hold other mappings (Wine's shared user data page
        // at 0x7ffe0000), overlays the file's pages on those chunks.
        if (fixed and (start % mm.chunk_size != delta or !p.mm.isFree(start - start % mm.chunk_size, std.mem.alignForward(u64, start + len, mm.chunk_size)))) {
            p.mm.insertFile(v, &cx, FileCtx.pagesAt) catch return if (cx.failed) kerr() else -E.NOMEM;
            return @intCast(start);
        }
        cx.first = off / mm.chunk_size -% start / mm.chunk_size;
        p.mm.insertShared(v, &cx, struct {
            fn f(x: *FileCtx, ci: u64) mm.Error!*mm.Pages {
                return x.pagesAt(ci +% x.first);
            }
        }.f) catch return if (cx.failed) kerr() else -E.NOMEM;
        return @intCast(start);
    }
    if (!anon and !shared and path.len > 0 and shmfile.mapped(lockKey(info.?))) {
        // A private mapping of a file that's mapped shared sees later
        // writes to it until a page is written, as on Linux, where Wine
        // reads wineserver's session memory through such a mapping.
        v.cow = true;
        var fx: FileCtx = .{ .engine = p.mm.engine, .file = lockKey(info.?), .fd = @intCast(fd), .path = path, .writable = false };
        p.mm.insertFile(v, &fx, FileCtx.pagesAt) catch return if (fx.failed) kerr() else -E.NOMEM;
        return @intCast(start);
    }
    if (!anon and !shared) lazy: {
        // Filled from the file as the guest touches it (`mm.Vma.src`).
        const lf = LazyFile.open(p.mm.gpa, fd) orelse break :lazy;
        defer lf.src.put();
        v.src = &lf.src;
        p.mm.insert(v) catch return -E.NOMEM;
        return @intCast(start);
    }
    if (shared and !fixed) {
        p.mm.insertShared(v, {}, null) catch return -E.NOMEM;
    } else p.mm.insert(v) catch return -E.NOMEM;
    if (!anon) {
        // Private file mappings are copies taken now.
        const Ctx = struct { fd: u31, off: u64, failed: bool = false };
        var cx: Ctx = .{ .fd = @intCast(fd), .off = off };
        p.mm.hostEach(start, len, &cx, struct {
            fn f(x: *Ctx, dst: []u8, o: u64) void {
                var done: usize = 0;
                while (done < dst.len) {
                    const n = kern.pread(x.fd, dst[done..], @intCast(x.off + o + done)) catch {
                        x.failed = true;
                        return;
                    };
                    if (n == 0) return;
                    done += n;
                }
            }
        }.f) catch {
            p.mm.unmap(start, start + len) catch {};
            return -E.NOMEM;
        };
        if (cx.failed) {
            p.mm.unmap(start, start + len) catch {};
            return kerr();
        }
    }
    return @intCast(start);
}

// System V shared memory (sysvshm.zig).

fn shmWho(p: *Process) sysvshm.Who {
    return .{ .uid = p.cred.uid[1], .gid = p.cred.gid[1], .pid = @intCast(p.tgid()), .now = @divTrunc(kern.wallNs(), std.time.ns_per_s) };
}

fn shmget(p: *Process, key: i32, size: u64, flags: u32) i64 {
    return sysvshm.get(p.mm.engine, key, size, flags, shmWho(p)) catch |e| switch (e) {
        error.NotFound => -E.NOENT,
        error.Exists => -E.EXIST,
        error.Invalid => -E.INVAL,
        error.NoSpace, error.OutOfMemory => -E.NOMEM,
    };
}

fn shmat(p: *Process, id: i32, addr: u64, flags: u32) i64 {
    const SHM_RDONLY = 0o10000;
    const SHM_RND = 0o20000;
    sysvshm.lock();
    const sg = sysvshm.find(p.mm.engine, id) orelse {
        sysvshm.unlock();
        return -E.INVAL;
    };
    if (sg.removed and sg.nattch() == 0) {
        sysvshm.unlock();
        return -E.IDRM;
    }
    const pages = sg.pages;
    const len = std.mem.alignForward(u64, sg.size, page);
    sg.lpid = @intCast(p.tgid());
    sg.atime = @divTrunc(kern.wallNs(), std.time.ns_per_s);
    const key = sg.key;
    // A reference to each of its chunks, taken under the table's lock, so
    // an IPC_RMID and the last shmdt meanwhile can't free the segment
    // before it's mapped. insertShared takes over the ones it maps.
    for (pages) |pg| _ = pg.refs.fetchAdd(1, .acq_rel);
    sysvshm.unlock();
    var used: usize = 0;
    defer for (pages[used..]) |pg| sysvshm.drop(pg);
    // Its chunks are its own, so it sits at a chunk's start.
    var start: u64 = undefined;
    if (addr != 0) {
        start = if (flags & SHM_RND != 0) std.mem.alignBackward(u64, addr, mm.chunk_size) else addr;
        if (start % mm.chunk_size != 0) return -E.INVAL;
    } else {
        const at_ = mm.findFree(p.mm, len + 2 * mm.chunk_size) orelse return -E.NOMEM;
        start = std.mem.alignForward(u64, at_, mm.chunk_size);
    }
    var v: mm.Vma = .{ .start = start, .end = start + len, .prot = if (flags & SHM_RDONLY != 0) .{ .read = true } else .rw, .shared = true, .kind = .shm, .offset = @intCast(id) };
    var nb: [32]u8 = undefined;
    v.name = .init(std.fmt.bufPrint(&nb, "/SYSV{x:0>8}", .{@as(u32, @bitCast(key))}) catch "");
    const Ctx = struct { pages: []*mm.Pages, first: u64, used: *usize };
    var cx: Ctx = .{ .pages = pages, .first = start / mm.chunk_size, .used = &used };
    p.mm.insertShared(v, &cx, struct {
        fn f(x: *Ctx, ci: u64) mm.Error!*mm.Pages {
            const i: usize = @intCast(ci - x.first);
            x.used.* = i + 1;
            return x.pages[i];
        }
    }.f) catch return if (addr != 0) -E.INVAL else -E.NOMEM;
    return @intCast(start);
}

fn shmctl(p: *Process, id: i32, cmd_in: u32, buf: u64) Err!i64 {
    const IPC_RMID = 0;
    const IPC_SET = 1;
    const IPC_STAT = 2;
    const IPC_INFO = 3;
    const SHM_STAT = 13;
    const SHM_INFO = 14;
    const SHM_STAT_ANY = 15;
    const SHM_LOCK = 11;
    const SHM_UNLOCK = 12;
    const cmd = cmd_in & 0xff; // less IPC_64
    switch (cmd) {
        IPC_INFO, SHM_INFO => {
            var b: [128]u8 = @splat(0);
            // shminfo64: shmmax, shmmin, shmmni, shmseg, shmall.
            std.mem.writeInt(u64, b[0..8], 1 << 40, .little);
            std.mem.writeInt(u64, b[8..16], 1, .little);
            std.mem.writeInt(u64, b[16..24], 4096, .little);
            std.mem.writeInt(u64, b[24..32], 4096, .little);
            std.mem.writeInt(u64, b[32..40], 1 << 28, .little);
            if (buf != 0) try p.writeMem(buf, b[0..if (cmd == IPC_INFO) 80 else 64]);
            return 0;
        },
        else => {},
    }
    sysvshm.lock();
    const sg = sysvshm.find(p.mm.engine, id) orelse {
        sysvshm.unlock();
        return -E.INVAL;
    };
    const owner = p.cred.root() or p.cred.uid[1] == sg.uid or p.cred.uid[1] == sg.cuid;
    switch (cmd) {
        IPC_STAT, SHM_STAT, SHM_STAT_ANY => {
            var b: [112]u8 = undefined;
            sysvshm.stat(sg, &b);
            sysvshm.unlock();
            try p.writeMem(buf, &b);
            return if (cmd == IPC_STAT) 0 else id;
        },
        IPC_SET => {
            if (!owner) {
                sysvshm.unlock();
                return -E.PERM;
            }
            var b: [24]u8 = undefined;
            sysvshm.unlock();
            try p.readMem(buf, &b);
            sysvshm.lock();
            if (sysvshm.find(p.mm.engine, id)) |s2| {
                s2.uid = std.mem.readInt(u32, b[4..8], .little);
                s2.gid = std.mem.readInt(u32, b[8..12], .little);
                s2.mode = std.mem.readInt(u32, b[20..24], .little) & 0o777;
            }
            sysvshm.unlock();
            return 0;
        },
        IPC_RMID => {
            if (!owner) {
                sysvshm.unlock();
                return -E.PERM;
            }
            sysvshm.remove(sg);
            return 0;
        },
        SHM_LOCK, SHM_UNLOCK => {
            sysvshm.unlock();
            return 0;
        },
        else => {
            sysvshm.unlock();
            return -E.INVAL;
        },
    }
}

fn mremap(p: *Process, old: u64, old_len_in: u64, new_len_in: u64, flags: u32, new_addr: u64) Err!i64 {
    const MREMAP_MAYMOVE = 1;
    const MREMAP_FIXED = 2;
    if (old % page != 0) return -E.INVAL;
    const old_len = pageUp(old_len_in) orelse return -E.INVAL;
    const new_len = pageUp(new_len_in) orelse return -E.INVAL;
    if (new_len == 0) return -E.INVAL;
    if (flags & MREMAP_FIXED != 0) return -E.INVAL;
    const v = p.mm.find(old) orelse return -E.FAULT;
    if (old_len > v.end - old) return -E.FAULT;
    const vma = v.*;
    if (new_len <= old_len) {
        p.mm.unmap(old + new_len, old + old_len) catch return -E.NOMEM;
        p.mm.padShared(old + new_len, old + old_len) catch return -E.NOMEM;
        return @intCast(old);
    }
    // A shared mapping's pages are its chunks', which don't move or grow:
    // a file's grows by mapping the file again, longer, elsewhere, and
    // unmapping the old one, which shows the same pages, as Linux's does.
    // libwayland's wl_shm_pool.resize does this to a client's memfd.
    if (vma.shared) {
        if (vma.kind != .file) return -E.INVAL;
        if (flags & MREMAP_MAYMOVE == 0) return -E.NOMEM;
        const pages = p.mm.chunkPages(old) orelse return -E.INVAL;
        const fd = shmfile.reopen(pages, vma.prot.write) orelse return -E.INVAL;
        defer kern.close(fd) catch {};
        var bits: u32 = 0;
        if (vma.prot.read) bits |= 1;
        if (vma.prot.write) bits |= 2;
        if (vma.prot.exec) bits |= 4;
        const r = try mmap(p, 0, new_len, bits, MAP_SHARED, fd, vma.offset + (old - vma.start));
        if (r < 0) return r;
        p.mm.unmap(old, old + old_len) catch {};
        return r;
    }
    // Grow in place when the space after it is free.
    // The top first: new_len is the guest's, and old + new_len could wrap.
    const fits = new_len <= mm.layout(p.mm).user_top - old;
    if (fits and old + old_len == vma.end and p.mm.isFree(old + old_len, old + new_len)) {
        var ext = vma;
        ext.start = old + old_len;
        ext.end = old + new_len;
        if (vma.kind == .file) ext.offset = vma.offset + (ext.start - vma.start);
        p.mm.insert(ext) catch return -E.NOMEM;
        return @intCast(old);
    }
    if (flags & MREMAP_MAYMOVE == 0) return -E.NOMEM;
    _ = new_addr;
    const dst = mm.findFree(p.mm, new_len) orelse return -E.NOMEM;
    var nv = vma;
    nv.start = dst;
    nv.end = dst + new_len;
    if (vma.kind == .file) nv.offset = vma.offset + (old - vma.start);
    p.mm.insert(nv) catch return -E.NOMEM;
    // Copy only the pages that were allocated; the rest are zero, or the
    // file's in a lazily filled mapping.
    p.mm.copyRange(old, dst, old_len) catch {
        p.mm.unmap(dst, dst + new_len) catch {};
        return -E.NOMEM;
    };
    p.mm.unmap(old, old + old_len) catch {};
    return @intCast(dst);
}

// Signals.

fn sigaction(p: *Process, signo_raw: u64, act_va: u64, old_va: u64, size: u64) Err!i64 {
    if (size != 8) return -E.INVAL;
    const signo: u32 = @truncate(signo_raw);
    if (signo == 0 or signo > sig.nsig) return -E.INVAL;
    if (p.is32()) return ia32.sigaction(p, signo, act_va, old_va);
    if (old_va != 0) {
        const a = p.sig.actions[signo];
        var b: [32]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], a.handler, .little);
        std.mem.writeInt(u64, b[8..16], a.flags, .little);
        std.mem.writeInt(u64, b[16..24], a.restorer, .little);
        std.mem.writeInt(u64, b[24..32], a.mask, .little);
        try p.writeMem(old_va, &b);
    }
    if (act_va != 0) {
        if (signo == sig.SIGKILL or signo == sig.SIGSTOP) return -E.INVAL;
        var b: [32]u8 = undefined;
        try p.readMem(act_va, &b);
        // Every thread's copy (CLONE_SIGHAND).
        p.g.setAction(signo, .{
            .handler = std.mem.readInt(u64, b[0..8], .little),
            .flags = std.mem.readInt(u64, b[8..16], .little),
            .restorer = std.mem.readInt(u64, b[16..24], .little),
            .mask = std.mem.readInt(u64, b[24..32], .little),
        });
        // Setting SIG_IGN discards a pending signal.
        if (p.sig.actions[signo].handler == sig.SIG_IGN) p.sig.pending &= ~sig.bit(signo);
    }
    return 0;
}

fn sigprocmask(p: *Process, how: u32, set_va: u64, old_va: u64, size: u64) Err!i64 {
    if (size != 8) return -E.INVAL;
    if (old_va != 0) try p.writeU64(old_va, p.sig.mask);
    if (set_va != 0) {
        const set = try p.readU64(set_va);
        switch (how) {
            0 => p.sig.mask |= set,
            1 => p.sig.mask &= ~set,
            2 => p.sig.mask = set,
            else => return -E.INVAL,
        }
        p.sig.mask &= ~sig.unblockable;
    }
    return 0;
}

fn sigaltstack(p: *Process, ss_va: u64, old_va: u64) Err!i64 {
    if (p.is32()) return ia32.sigaltstack(p, ss_va, old_va);
    if (old_va != 0) {
        var b: [24]u8 = @splat(0);
        std.mem.writeInt(u64, b[0..8], p.sig.altstack.sp, .little);
        std.mem.writeInt(u32, b[8..12], if (p.sig.altstack.size == 0) sig.SS_DISABLE else 0, .little);
        std.mem.writeInt(u64, b[16..24], p.sig.altstack.size, .little);
        try p.writeMem(old_va, &b);
    }
    if (ss_va != 0) {
        var b: [24]u8 = undefined;
        try p.readMem(ss_va, &b);
        const flags = std.mem.readInt(u32, b[8..12], .little);
        if (flags & sig.SS_DISABLE != 0) {
            p.sig.altstack = .{};
        } else {
            const size = std.mem.readInt(u64, b[16..24], .little);
            if (size < 2048) return -E.NOMEM;
            p.sig.altstack = .{ .sp = std.mem.readInt(u64, b[0..8], .little), .size = size };
        }
    }
    return 0;
}

fn sigtimedwait(p: *Process, set_va: u64, info_va: u64, ts_va: u64) Err!i64 {
    const set = try p.readU64(set_va);
    var ms: ?i64 = null;
    if (ts_va != 0) ms = @divTrunc(try readTimespec(p, ts_va), std.time.ns_per_ms);
    while (true) {
        if (p.sig.takeFrom(set)) |s| {
            if (info_va != 0) {
                var b: [128]u8 = @splat(0);
                std.mem.writeInt(u32, b[0..4], s, .little);
                try p.writeMem(info_va, &b);
            }
            return s;
        }
        if (ms) |left| {
            if (left <= 0) return -E.AGAIN;
            kern.sleep(left) catch {};
            ms = 0;
        } else kern.sleep(1 << 30) catch {};
        // A note arrived: the process model drains it into pending on the
        // way back, so this returns EINTR and the guest's libc retries.
        if (kern.notePending()) return -E.INTR;
    }
}

// Time.

fn clockNs(id: u32) ?i64 {
    return switch (id) {
        0, 5, 8, 11 => vclock.wallNs(), // REALTIME, REALTIME_COARSE, REALTIME_ALARM, TAI
        1, 4, 6, 7, 9 => vclock.monoNs(), // MONOTONIC, _RAW, _COARSE, BOOTTIME, BOOTTIME_ALARM
        2, 3 => 0, // PROCESS_CPUTIME_ID, THREAD_CPUTIME_ID: no per-process CPU accounting yet
        else => null,
    };
}

// Interval timers (itimer.zig): ITIMER_REAL. The CPU-time ones are
// accepted and never fire.

fn readTimeval(p: *Process, va: u64) (Err || error{Invalid})!i64 {
    // Two longs: 32-bit on i386, which has no 64-bit timeval calls.
    const sec: i64 = try p.readLong(va);
    const usec: i64 = try p.readLong(va + p.longSize());
    if (sec < 0 or usec < 0 or usec >= 1000000) return error.Invalid;
    return sec * std.time.ns_per_s + usec * std.time.ns_per_us;
}

fn writeItimerval(p: *Process, va: u64, v: itimer.Value) Err!void {
    const w = p.longSize();
    const tv = [2]i64{ v.interval_ns, v.left_ns };
    for (tv, 0..) |ns, i| {
        const us = @divTrunc(ns + std.time.ns_per_us - 1, std.time.ns_per_us);
        try p.writePtr(va + 2 * w * i, @bitCast(@divTrunc(us, 1000000)));
        try p.writePtr(va + 2 * w * i + w, @bitCast(@mod(us, 1000000)));
    }
}

fn setitimer(p: *Process, which: i32, new_va: u64, old_va: u64) Err!i64 {
    if (which < 0 or which > 2) return -E.INVAL;
    var v: itimer.Value = .{};
    if (new_va != 0) {
        v.interval_ns = readTimeval(p, new_va) catch |e| return if (e == error.Invalid) -E.INVAL else @as(Err, @errorCast(e));
        v.left_ns = readTimeval(p, new_va + 2 * p.longSize()) catch |e| return if (e == error.Invalid) -E.INVAL else @as(Err, @errorCast(e));
    }
    if (which != 0) {
        if (old_va != 0) try writeItimerval(p, old_va, .{});
        return 0;
    }
    const old = itimer.set(@intFromPtr(p.g), v) catch return -E.NOMEM;
    if (old_va != 0) try writeItimerval(p, old_va, old);
    return 0;
}

fn getitimer(p: *Process, which: i32, va: u64) Err!i64 {
    if (which < 0 or which > 2) return -E.INVAL;
    try writeItimerval(p, va, if (which == 0) itimer.get(@intFromPtr(p.g)) else .{});
    return 0;
}

fn writeTimespec(p: *Process, va: u64, ns: i64) Err!void {
    if (p.is32() and p.time32) {
        // i386's 32-bit timespec (calls other than the *_time64 ones).
        var t: [8]u8 = undefined;
        std.mem.writeInt(i32, t[0..4], std.math.cast(i32, @divFloor(ns, std.time.ns_per_s)) orelse std.math.maxInt(i32), .little);
        std.mem.writeInt(i32, t[4..8], @intCast(@mod(ns, std.time.ns_per_s)), .little);
        return p.writeMem(va, &t);
    }
    var b: [16]u8 = undefined;
    std.mem.writeInt(i64, b[0..8], @divFloor(ns, std.time.ns_per_s), .little);
    std.mem.writeInt(i64, b[8..16], @mod(ns, std.time.ns_per_s), .little);
    try p.writeMem(va, &b);
}

fn readTimespec(p: *Process, va: u64) Err!i64 {
    var b: [16]u8 = undefined;
    const t32 = p.is32() and p.time32;
    try p.readMem(va, if (t32) b[0..8] else &b);
    const s: i64 = if (t32) std.mem.readInt(i32, b[0..4], .little) else std.mem.readInt(i64, b[0..8], .little);
    // A time64 nsec is a long long, of which a 32-bit kernel reads only
    // the low half.
    const ns: i64 = if (t32 or p.is32()) std.mem.readInt(i32, b[if (t32) 4 else 8..][0..4], .little) else std.mem.readInt(i64, b[8..16], .little);
    if (s < 0 or ns < 0 or ns >= std.time.ns_per_s) return -1;
    return std.math.add(i64, std.math.mul(i64, s, std.time.ns_per_s) catch std.math.maxInt(i64), ns) catch std.math.maxInt(i64);
}

fn nanosleep(p: *Process, req: u64, rem: u64, abs: bool) Err!i64 {
    _ = abs;
    const ns = try readTimespec(p, req);
    if (ns < 0) return -E.INVAL;
    return sleepNs(p, ns, rem);
}

fn nanosleepClock(p: *Process, clock: u32, abs: bool, req: u64, rem: u64) Err!i64 {
    var ns = try readTimespec(p, req);
    if (ns < 0) return -E.INVAL;
    if (abs) ns -= clockNs(clock) orelse 0;
    if (ns <= 0) return 0;
    return sleepNs(p, ns, if (abs) 0 else rem);
}

fn sleepNs(p: *Process, ns: i64, rem: u64) Err!i64 {
    const start = kern.monoNs();
    // The kernel sleeps in milliseconds; round up so a sleep is never short.
    const ms = @divTrunc(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    if (ms == 0) return 0;
    kern.sleep(ms) catch {
        if (rem != 0) {
            const left = @max(0, ns - (kern.monoNs() - start));
            try writeTimespec(p, rem, left);
        }
        return -E.INTR;
    };
    return 0;
}

const FUTEX_WAIT = 0;
const FUTEX_WAKE = 1;
const FUTEX_REQUEUE = 3;
const FUTEX_CMP_REQUEUE = 4;
const FUTEX_WAIT_BITSET = 9;
const FUTEX_WAKE_BITSET = 10;
// Priority-inheritance futexes, which h9 doesn't have.
const FUTEX_LOCK_PI = 6;
const FUTEX_UNLOCK_PI = 7;
const FUTEX_TRYLOCK_PI = 8;
const FUTEX_WAIT_REQUEUE_PI = 11;
const FUTEX_CMP_REQUEUE_PI = 12;
const FUTEX_LOCK_PI2 = 13;
const FUTEX_CLOCK_REALTIME = 256;
const FUTEX_WAITERS: u32 = 0x80000000;
const FUTEX_OWNER_DIED: u32 = 0x40000000;
const FUTEX_TID_MASK: u32 = 0x3fffffff;

/// The host's view of the futex word at va, which must be aligned.
fn futexWord(p: *Process, va: u64) Err!*u32 {
    if (va % 4 != 0) return error.Fault;
    const b = p.mm.hostSlice(va, 4, false) catch return error.Fault;
    return @ptrCast(@alignCast(b.ptr));
}

/// futex (design/epoch-0/linux-threads.md): waits keyed on the address
/// space and the guest address, so they're private to the process's
/// threads (and a vfork child's), with or without FUTEX_PRIVATE_FLAG.
/// A futex in a MAP_SHARED mapping (or a System V segment) is keyed on
/// its pages instead, so processes that share them meet there, as
/// process-shared semaphores need (PostgreSQL's).
fn futex(p: *Process, uaddr_in: u64, op: u32, val: u32, timeout: u64, uaddr2_in: u64, val3: u32) Err!i64 {
    const cmd = op & 0x7f;
    var key: *const anyopaque = p.mm;
    var uaddr = uaddr_in;
    var uaddr2 = uaddr2_in;
    const FUTEX_PRIVATE_FLAG = 128;
    if (op & FUTEX_PRIVATE_FLAG == 0 and uaddr % 4 == 0) {
        p.mm.touch(uaddr, 4, false) catch return error.Fault;
        if (p.mm.sharedAt(uaddr)) |s| {
            key = s.pages;
            // A requeue target in the same pages keeps its place in them.
            if (uaddr2 / mm.chunk_size == uaddr / mm.chunk_size) uaddr2 = s.off +% uaddr2 -% uaddr;
            uaddr = s.off;
        }
    }
    switch (cmd) {
        FUTEX_WAIT, FUTEX_WAIT_BITSET => {
            const bitset: u32 = if (cmd == FUTEX_WAIT) 0xffffffff else val3;
            if (bitset == 0) return -E.INVAL;
            if (uaddr % 4 != 0) return -E.INVAL;
            const word = try futexWord(p, uaddr_in);
            var ms: i64 = -1;
            if (timeout != 0) {
                var ns = try readTimespec(p, timeout);
                // WAIT_BITSET's is absolute, on the clock the flag names.
                if (cmd == FUTEX_WAIT_BITSET) ns -= if (op & FUTEX_CLOCK_REALTIME != 0) vclock.wallNs() else vclock.monoNs();
                if (ns <= 0) return if (@atomicLoad(u32, word, .seq_cst) != val) -E.AGAIN else -E.TIMEDOUT;
                ms = @divTrunc(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
            }
            return switch (kc.futexWait(key, uaddr, word, val, bitset, ms) catch return -E.INTR) {
                .woken => 0,
                .again => -E.AGAIN,
                .timed_out => -E.TIMEDOUT,
            };
        },
        FUTEX_WAKE, FUTEX_WAKE_BITSET => {
            const bitset: u32 = if (cmd == FUTEX_WAKE) 0xffffffff else val3;
            if (bitset == 0) return -E.INVAL;
            return kc.futexWake(key, uaddr, val, bitset, 0, 0, null).?;
        },
        FUTEX_REQUEUE, FUTEX_CMP_REQUEUE => {
            // The fourth argument is a count here, not a timeout.
            const nreq: u32 = @truncate(timeout);
            if (cmd == FUTEX_REQUEUE) return kc.futexWake(key, uaddr, val, 0xffffffff, uaddr2, nreq, null).?;
            const word = try futexWord(p, uaddr_in);
            return kc.futexWake(key, uaddr, val, 0xffffffff, uaddr2, nreq, .{ .word = word, .val = val3 }) orelse -E.AGAIN;
        },
        // PI futexes and FUTEX_WAKE_OP.
        // EOPNOTSUPP, as a kernel without PI futexes on this CPU says:
        // musl's pthread_mutexattr_setprotocol(PTHREAD_PRIO_INHERIT) probes
        // with FUTEX_LOCK_PI and returns what it gets, and PulseAudio (in
        // Chromium) asserts that it's 0 or ENOTSUP, aborting on ENOSYS.
        FUTEX_LOCK_PI, FUTEX_UNLOCK_PI, FUTEX_TRYLOCK_PI, FUTEX_WAIT_REQUEUE_PI, FUTEX_CMP_REQUEUE_PI, FUTEX_LOCK_PI2 => return -E.OPNOTSUPP,
        else => return -E.NOSYS,
    }
}

/// What a thread does on its way out (design/0049): marks the robust
/// futexes it holds as their owner died, waking a waiter on each, then
/// zeroes its clear-tid word and wakes a waiter there (pthread_join).
pub fn threadExiting(p: *Process) void {
    if (p.robust_list != 0) p.walkRobust() catch {};
    p.robust_list = 0;
    if (p.clear_tid != 0) {
        p.writeU32(p.clear_tid, 0) catch {};
        _ = kc.futexWake(p.mm, p.clear_tid, 1, 0xffffffff, 0, 0, null);
    }
    p.clear_tid = 0;
}

// Other.

fn nodename() []const u8 {
    return "h9";
}

fn machineName(a: engine.Arch) []const u8 {
    return switch (a) {
        .arm64 => "aarch64",
        .amd64 => "x86_64",
        .i386 => "i686",
    };
}

/// capget: root's capabilities, every one, and none for another uid;
/// h9 checks none of them (`Cred`).
fn capget(p: *Process, hdr: u64, data: u64) Err!i64 {
    const v3 = 0x20080522;
    const v1 = 0x19980330;
    const v2 = 0x20071026;
    const version = try p.readU32(hdr);
    if (version != v1 and version != v2 and version != v3) {
        try p.writeU32(hdr, v3);
        return if (data == 0) 0 else -E.INVAL;
    }
    if (data == 0) return 0;
    // CAP_LAST_CAP is 40: bits 0 to 40, effective, permitted and
    // inheritable (none) in each 32-bit half.
    const all: u64 = if (p.cred.root()) (1 << 41) - 1 else 0;
    var b: [24]u8 = @splat(0);
    const words: usize = if (version == v1) 1 else 2;
    for (0..words) |i| {
        const half: u32 = @truncate(all >> @intCast(32 * i));
        std.mem.writeInt(u32, b[i * 12 ..][0..4], half, .little);
        std.mem.writeInt(u32, b[i * 12 + 4 ..][0..4], half, .little);
    }
    try p.writeMem(data, b[0 .. words * 12]);
    return 0;
}

/// membarrier(2)'s commands for the calling process's threads: the
/// private expedited barrier, plain and SYNC_CORE, once the process has
/// registered for it (EPERM before, as on Linux), served by kicking every
/// vCPU running its memory out of its run (mm.Mm.barrier), which is a
/// full barrier and a context synchronization on each. The global ones,
/// which reach every process on the machine, and RSEQ's, aren't served:
/// QUERY doesn't name them, and they're EINVAL.
fn membarrier(p: *Process, cmd: u32, flags: u32) i64 {
    const QUERY = 0;
    const PRIVATE_EXPEDITED = 1 << 3;
    const REGISTER_PRIVATE_EXPEDITED = 1 << 4;
    const PRIVATE_EXPEDITED_SYNC_CORE = 1 << 5;
    const REGISTER_PRIVATE_EXPEDITED_SYNC_CORE = 1 << 6;
    const GET_REGISTRATIONS = 1 << 9;
    const served = PRIVATE_EXPEDITED | REGISTER_PRIVATE_EXPEDITED | PRIVATE_EXPEDITED_SYNC_CORE | REGISTER_PRIVATE_EXPEDITED_SYNC_CORE | GET_REGISTRATIONS;
    if (flags != 0) return -E.INVAL;
    const reg = &p.mm.membarrier;
    switch (cmd) {
        QUERY => return served,
        REGISTER_PRIVATE_EXPEDITED, REGISTER_PRIVATE_EXPEDITED_SYNC_CORE => {
            _ = reg.fetchOr(cmd, .acq_rel);
            return 0;
        },
        PRIVATE_EXPEDITED, PRIVATE_EXPEDITED_SYNC_CORE => {
            // Each command needs its own registration, one bit up.
            if (reg.load(.acquire) & (cmd << 1) == 0) return -E.PERM;
            p.mm.barrier();
            return 0;
        },
        GET_REGISTRATIONS => return reg.load(.acquire),
        else => return -E.INVAL,
    }
}

fn prctl(p: *Process, op: i32, arg: u64) Err!i64 {
    const PR_SET_PDEATHSIG = 1;
    const PR_GET_PDEATHSIG = 2;
    const PR_GET_DUMPABLE = 3;
    const PR_SET_DUMPABLE = 4;
    const PR_SET_NAME = 15;
    const PR_GET_NAME = 16;
    const PR_SET_SECCOMP = 22;
    const PR_SET_NO_NEW_PRIVS = 38;
    const PR_GET_NO_NEW_PRIVS = 39;
    const PR_GET_KEEPCAPS = 7;
    const PR_SET_KEEPCAPS = 8;
    switch (op) {
        PR_GET_KEEPCAPS => return @intFromBool(p.keepcaps),
        PR_SET_KEEPCAPS => {
            if (arg > 1) return -E.INVAL;
            p.keepcaps = arg == 1;
            return 0;
        },
        PR_SET_PDEATHSIG, PR_SET_DUMPABLE => return 0,
        PR_GET_PDEATHSIG => {
            try p.writeU32(arg, 0);
            return 0;
        },
        PR_GET_DUMPABLE => return 1,
        PR_SET_NAME => {
            var b: [16]u8 = undefined;
            // Linux keeps the first 15 bytes of a longer name. string
            // fills b before it finds no NUL, so end the name there.
            const name = p.string(arg, &b) catch |e| switch (e) {
                error.NameTooLong => blk: {
                    b[15] = 0;
                    break :blk b[0..15 :0];
                },
                else => return e,
            };
            kern.setText(name);
            return 0;
        },
        PR_GET_NAME => {
            var b: [16]u8 = @splat(0);
            const n = @min(p.exe_len, 15);
            const base = basename(p.exe[0..p.exe_len]);
            @memcpy(b[0..@min(base.len, 15)], base[0..@min(base.len, 15)]);
            _ = n;
            try p.writeMem(arg, &b);
            return 0;
        },
        PR_SET_SECCOMP => return -E.INVAL,
        PR_SET_NO_NEW_PRIVS => return 0,
        PR_GET_NO_NEW_PRIVS => return 1,
        else => return -E.INVAL,
    }
}

const nrlim = 16;

/// A resource's soft and hard limits, or null if there's no such one.
fn rlimit(p: *Process, res: u32) ?[2]u64 {
    const inf = std.math.maxInt(u64);
    if (res < nrlim) {
        p.g.lockSpin();
        const set = p.g.rlims[res];
        p.g.lock.unlock();
        if (set) |l| return l;
    }
    const RLIMIT_STACK = 3;
    const RLIMIT_NOFILE = 7;
    const RLIMIT_AS = 9;
    return switch (res) {
        RLIMIT_STACK => .{ mm.layout(p.mm).stack_size, inf },
        RLIMIT_NOFILE => .{ 1024, 1024 },
        RLIMIT_AS => .{ if (p.mem_limit > 0) p.mem_limit else inf, if (p.mem_limit > 0) p.mem_limit else inf },
        else => if (res < 16) .{ inf, inf } else null,
    };
}

fn prlimit(p: *Process, pid: i32, res: u32, new_va: u64, old: u64) Err!i64 {
    if (pid < 0) return -E.INVAL;
    var new: ?[2]u64 = null;
    if (new_va != 0) {
        var b: [16]u8 = undefined;
        try p.readMem(new_va, &b);
        new = .{ std.mem.readInt(u64, b[0..8], .little), std.mem.readInt(u64, b[8..16], .little) };
    }
    var lim: [2]u64 = undefined;
    const r = if (pid == 0 or @as(u32, @intCast(pid)) == p.tgid() or @as(u32, @intCast(pid)) == p.pid)
        p.limit(res, new, &lim)
    else
        p.host.prlimitOf(p.host.ctx, @intCast(pid), res, new, &lim);
    if (r != 0) return r;
    if (old != 0) {
        var b: [16]u8 = undefined;
        std.mem.writeInt(u64, b[0..8], lim[0], .little);
        std.mem.writeInt(u64, b[8..16], lim[1], .little);
        try p.writeMem(old, &b);
    }
    return 0;
}

test "wait statuses" {
    try std.testing.expectEqual(@as(u32, 0), waitStatus(""));
    try std.testing.expectEqual(@as(u32, 3 << 8), waitStatus("3"));
    try std.testing.expectEqual(@as(u32, 11), waitStatus("sys: trap: fault read addr=0x0 pc=0x1234"));
    try std.testing.expectEqual(@as(u32, 9), waitStatus("linux: signal 9"));
    try std.testing.expectEqual(@as(u32, 1 << 8), waitStatus("something else"));
    try std.testing.expectEqual(@as(u32, 2 << 8), waitStatus("sh 7: 2"));
    const w = parseWait("12 0 0 0 'linux: signal 15'").?;
    try std.testing.expectEqual(@as(u32, 12), w.pid);
    try std.testing.expectEqual(@as(u32, 15), w.status);
}

test "the table compiles" {
    _ = &dispatch;
    _ = &frameCheck;
}

fn frameCheck(p: *Process, u: *engine.Ureg, x: *engine.Extra, f: sig.Frame) !void {
    try sig.setup(p, &p.sig, u, x, f);
    try sig.restore(p, &p.sig, u, x);
}

// Sockets and readiness (design/epoch-0/linux-net.md). A socket is a /net
// conversation: its fd is the conversation's data file, opened from
// devip directly (#I), so --net and the policy's devip hooks apply as
// they do for 9front programs. What Linux needs beyond the files goes
// through control messages (connect, nbconnect, announce, shutdown,
// sockopt) or straight to the host socket (recvfrom and sendto with
// flags and addresses, SO_ERROR), in src/kern/linuxnet.zig.

const AF_UNSPEC = 0;
const AF_UNIX = 1;
const AF_INET = 2;
const AF_INET6 = 10;
const SOCK_STREAM = 1;
const SOCK_DGRAM = 2;
const SOCK_NONBLOCK = 0o4000;
const SOCK_CLOEXEC = 0o2000000;
const MSG_PEEK = 2;
const MSG_TRUNC = 0x20;
const MSG_DONTWAIT = 0x40;
const MSG_WAITALL = 0x100;
const MSG_NOSIGNAL = 0x4000;
const SOL_SOCKET = 1;
const IPPROTO_IP = 0;
const IPPROTO_TCP = 6;
const IPPROTO_IPV6 = 41;
const SO_REUSEADDR = 2;
const SO_TYPE = 3;
const SO_ERROR = 4;
const SO_SNDBUF = 7;
const SO_RCVBUF = 8;
const SO_KEEPALIVE = 9;
const SO_PASSCRED = 16;
const SO_ACCEPTCONN = 30;
const SO_PROTOCOL = 38;
const SO_DOMAIN = 39;
const TCP_NODELAY = 1;
const TCP_KEEPIDLE = 4;
const TCP_KEEPINTVL = 5;
const TCP_KEEPCNT = 6;
const IPV6_V6ONLY = 26;

/// devip's data file type, and its protocols' indexes (src/host/devip.zig).
const ip_qdata = 7;
const ip_udp = 0;
const ip_tcp = 1;

pub const Sock = struct {
    family: u16,
    stype: u8,
    listening: bool = false,
    connected: bool = false,
    /// A connected datagram socket's peer, set by connect or by the
    /// connect a first sendto makes. A later sendto to it sends on the
    /// conversation, as Linux allows: the host socket is connected, so
    /// passing the address again would fail with EISCONN (musl's resolver
    /// sends its A and AAAA queries to the same server with two sendtos).
    peer: ?kc.NetAddr = null,
    /// bind's address, as an announce string ("addr!port" or "port").
    bound: [64]u8 = undefined,
    bound_len: u8 = 0,
    /// Options set, as getsockopt reports them.
    opts: [16]Opt = undefined,
    nopts: u8 = 0,

    const Opt = struct { key: u32, val: i32 };

    fn opt(s: *const Sock, level: u32, name: u32) ?i32 {
        for (s.opts[0..s.nopts]) |o| if (o.key == level << 16 | name) return o.val;
        return null;
    }
    fn setOpt(s: *Sock, level: u32, name: u32, v: i32) void {
        for (s.opts[0..s.nopts]) |*o| if (o.key == level << 16 | name) {
            o.val = v;
            return;
        };
        if (s.nopts < s.opts.len) {
            s.opts[s.nopts] = .{ .key = level << 16 | name, .val = v };
            s.nopts += 1;
        }
    }
};

/// A socket fd's conversation (protocol << 12 | conversation), or null if
/// fd isn't one.
fn convOf(fd: i32) ?u32 {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dc == 'M' and !info.dir) return kc.rconvId(fd);
    if (info.dc != 'I' or info.dir or info.qpath & 0xf != ip_qdata) return null;
    return @intCast((info.qpath >> 4) & 0xfffff);
}

/// The bit that marks a conversation from a /net mounted from another
/// machine (devmnt's, not devip's), whose readiness its server says
/// (design/file-interface.md).
const conv_remote: u32 = 1 << 30;

fn protoOf(conv: u32) u32 {
    return (conv >> 12) & 0xff;
}

/// Opens path in the 9front view, where /net is the machine's (or what a
/// program mounted there, such as another machine's served with
/// --serve-net), whichever view the process is in.
fn open9(path: [:0]const u8, mode: c_int) kern.Error!u31 {
    const swap = kc.inView();
    if (swap) kc.setSlash(false) catch {};
    defer if (swap) kc.setSlash(true) catch {};
    return kern.open(path, mode);
}

/// fd's socket state, made up for a conversation opened another way (by
/// a 9front parent, say).
fn sockOf(p: *Process, fd: i32) ?struct { conv: u32, s: *Sock } {
    const conv = convOf(fd) orelse return null;
    p.g.lockSpin();
    defer p.g.lock.unlock();
    if (p.g.socks.get(conv)) |so| return .{ .conv = conv, .s = so };
    p.g.putSock(conv, .{ .family = AF_INET, .stype = if (protoOf(conv) == ip_udp) SOCK_DGRAM else SOCK_STREAM, .connected = true }) catch return null;
    return .{ .conv = conv, .s = p.g.socks.get(conv).? };
}

fn protoName(conv: u32) []const u8 {
    return if (protoOf(conv) == ip_udp) "udp" else "tcp";
}

/// Opens one of a conversation's files.
fn convOpen(conv: u32, file: []const u8, mode: c_int) kern.Error!u31 {
    var b: [64]u8 = undefined;
    if (conv & conv_remote != 0) return open9(std.fmt.bufPrintSentinel(&b, "/net/{s}/{d}/{s}", .{ protoName(conv), conv & 0xfff, file }, 0) catch unreachable, mode);
    const path = std.fmt.bufPrintSentinel(&b, "#I/{s}/{d}/{s}", .{ protoName(conv), conv & 0xfff, file }, 0) catch unreachable;
    return kern.open(path, mode);
}

/// Reads a conversation's small text file (local, remote, status).
fn convRead(conv: u32, file: []const u8, buf: []u8) ?[]const u8 {
    const fd = convOpen(conv, file, kern.OREAD) catch return null;
    defer kern.close(fd) catch {};
    const n = kern.pread(fd, buf, 0) catch return null;
    return std.mem.trim(u8, buf[0..n], " \n");
}

/// The error for a /net open that failed: --net=disable masks #I, which
/// Linux programs see as a refusal.
fn netErr() i64 {
    const e = kerr();
    return if (e == -E.NOENT or e == -E.IO) -E.ACCES else e;
}

/// Opens a new conversation's data file for socket(2) and accept(2):
/// `clone` is a clone or listen file, opened for its new ctl, in the
/// 9front view's /net or devip's.
const ConvOpened = union(enum) { fd: u31, err: i64 };

fn openConv(p: *Process, clone: [:0]const u8, proto: u32, cloexec: bool) Err!ConvOpened {
    _ = p;
    const ctl = (if (clone[0] == '/') open9(clone, kern.ORDWR) else kern.open(clone, kern.ORDWR)) catch return .{ .err = netErr() };
    return convFromCtl(ctl, proto, cloexec);
}

/// openConv's rest, from the new conversation's ctl, which it closes.
fn convFromCtl(ctl: u31, proto: u32, cloexec: bool) ConvOpened {
    defer kern.close(ctl) catch {};
    var b: [16]u8 = undefined;
    const n = kern.pread(ctl, &b, 0) catch return .{ .err = kerr() };
    const num = std.fmt.parseInt(u32, std.mem.trim(u8, b[0..n], " \n"), 10) catch return .{ .err = -E.IO };
    const remote = if (kc.fdInfo(ctl)) |info| info.dc == 'M' else |_| false;
    const conv = proto << 12 | num | if (remote) conv_remote else 0;
    const fd = convOpen(conv, "data", kern.ORDWR | if (cloexec) @as(c_int, OCEXEC) else 0) catch return .{ .err = kerr() };
    return .{ .fd = fd };
}

fn socketCall(p: *Process, domain: u32, type_in: u32, protocol: u32) Err!i64 {
    const st = type_in & 0xf;
    if (domain == AF_UNIX) return unixSocket(p, type_in);
    if (domain == netlink.AF_NETLINK) return netlinkSocket(p, type_in, protocol);
    if (domain != AF_INET and domain != AF_INET6) return -E.AFNOSUPPORT;
    // As Linux without IPv6: programs that try both families (Redis's
    // default "bind * -::*") then skip IPv6, where devip would quietly
    // listen on IPv4 for "::" and collide with their IPv4 socket.
    if (domain == AF_INET6 and !kc.hostHasV6()) return -E.AFNOSUPPORT;
    const proto: u32 = switch (st) {
        SOCK_STREAM => ip_tcp,
        SOCK_DGRAM => ip_udp,
        else => return -E.PROTONOSUPPORT,
    };
    // Through the namespace, as dial(2) goes: /net is devip's unless
    // something else is mounted there, such as another machine's /net.
    const clone: [:0]const u8 = if (proto == ip_tcp) "/net/tcp/clone" else "/net/udp/clone";
    const fd = switch (try openConv(p, clone, proto, type_in & SOCK_CLOEXEC != 0)) {
        .fd => |f| f,
        .err => |e| return e,
    };
    const conv = convOf(fd) orelse return -E.IO;
    {
        p.g.lockSpin();
        defer p.g.lock.unlock();
        p.g.putSock(conv, .{ .family = @intCast(domain), .stype = @intCast(st) }) catch return -E.NOMEM;
    }
    if (type_in & SOCK_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
    return fd;
}

fn socketpair(p: *Process, domain: u32, type_in: u32, sv: u64) Err!i64 {
    if (domain != AF_UNIX) return -E.AFNOSUPPORT;
    const st = type_in & 0xf;
    if (st != SOCK_STREAM and st != SOCK_DGRAM and st != 5) return -E.PROTONOSUPPORT;
    var b: [8]u8 = undefined;
    try p.writeMem(sv, &b);
    // A 9front pipe is bidirectional and keeps message boundaries.
    const fds = kern.pipe() catch return kerr();
    for (fds) |fd| {
        if (type_in & SOCK_CLOEXEC != 0) kc.setCloexec(fd, true) catch {};
        if (type_in & SOCK_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
        // Both ends are connected Unix sockets, so setsockopt, getsockopt,
        // and fstat treat them as sockets, not pipes: WebKit sets
        // SO_PASSCRED on its IPC socketpair and aborts on ENOTSOCK.
        const r = unixPut(p, fd, .{ .stype = @intCast(st), .state = .connected });
        if (r < 0) {
            for (fds) |f| {
                unixClosed(p, f);
                kern.close(f) catch {};
            }
            return r;
        }
    }
    std.mem.writeInt(i32, b[0..4], fds[0], .little);
    std.mem.writeInt(i32, b[4..8], fds[1], .little);
    try p.writeMem(sv, &b);
    return 0;
}

/// A sockaddr from the guest, as a devip address.
fn readSockaddr(p: *Process, va: u64, len: u64) Err!union(enum) { addr: kc.NetAddr, unspec, err: i64 } {
    if (len < 2) return .{ .err = -E.INVAL };
    var b: [28]u8 = @splat(0);
    try p.readMem(va, b[0..@min(len, b.len)]);
    const fam = std.mem.readInt(u16, b[0..2], .little);
    var a: kc.NetAddr = .{};
    switch (fam) {
        AF_UNSPEC => return .unspec,
        AF_INET => {
            if (len < 16) return .{ .err = -E.INVAL };
            a.port = std.mem.readInt(u16, b[2..4], .big);
            a.ip[10] = 0xff;
            a.ip[11] = 0xff;
            @memcpy(a.ip[12..16], b[4..8]);
        },
        AF_INET6 => {
            if (len < 24) return .{ .err = -E.INVAL };
            a.port = std.mem.readInt(u16, b[2..4], .big);
            @memcpy(&a.ip, b[8..24]);
        },
        else => return .{ .err = -E.AFNOSUPPORT },
    }
    return .{ .addr = a };
}

fn isV4(ip: *const [16]u8) bool {
    return std.mem.allEqual(u8, ip[0..10], 0) and ip[10] == 0xff and ip[11] == 0xff;
}

/// devip's text for an address: "a.b.c.d!port" or the v6 form.
fn addrText(buf: []u8, a: kc.NetAddr) []const u8 {
    if (isV4(&a.ip)) return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}!{d}", .{ a.ip[12], a.ip[13], a.ip[14], a.ip[15], a.port }) catch unreachable;
    var w: std.Io.Writer = .fixed(buf);
    var i: usize = 0;
    while (i < 16) : (i += 2) w.print("{s}{x}", .{ if (i > 0) ":" else "", std.mem.readInt(u16, a.ip[i..][0..2], .big) }) catch unreachable;
    w.print("!{d}", .{a.port}) catch unreachable;
    return w.buffered();
}

/// Parses devip's "addr!port" (from local and remote).
fn parseAddrText(t: []const u8) kc.NetAddr {
    var a: kc.NetAddr = .{};
    const bang = std.mem.lastIndexOfScalar(u8, t, '!') orelse return a;
    a.port = std.fmt.parseInt(u16, t[bang + 1 ..], 10) catch 0;
    const ip = std.Io.net.IpAddress.parse(t[0..bang], 0) catch return a;
    switch (ip) {
        .ip4 => |v4| {
            a.ip[10] = 0xff;
            a.ip[11] = 0xff;
            @memcpy(a.ip[12..16], &v4.bytes);
        },
        .ip6 => |v6| a.ip = v6.bytes,
    }
    return a;
}

/// Writes a as a sockaddr for a socket of `family`, truncated to *lenp
/// as Linux does, and sets *lenp to its full length.
fn writeSockaddr(p: *Process, va: u64, lenp: u64, family: u16, a: kc.NetAddr) Err!void {
    if (va == 0 or lenp == 0) return;
    var lb: [4]u8 = undefined;
    try p.readMem(lenp, &lb);
    const have = std.mem.readInt(u32, &lb, .little);
    var b: [28]u8 = @splat(0);
    var n: u32 = 0;
    // An IPv4 socket's unspecified address (devip's "::") is 0.0.0.0.
    const unspec = std.mem.allEqual(u8, &a.ip, 0);
    if (family == AF_INET and (isV4(&a.ip) or unspec)) {
        std.mem.writeInt(u16, b[0..2], AF_INET, .little);
        std.mem.writeInt(u16, b[2..4], a.port, .big);
        @memcpy(b[4..8], a.ip[12..16]);
        n = 16;
    } else {
        std.mem.writeInt(u16, b[0..2], AF_INET6, .little);
        std.mem.writeInt(u16, b[2..4], a.port, .big);
        @memcpy(b[8..24], &a.ip);
        n = 28;
    }
    try p.writeMem(va, b[0..@min(n, have)]);
    std.mem.writeInt(u32, &lb, n, .little);
    try p.writeMem(lenp, &lb);
}

fn ctlMsg(fd: i32, comptime fmt: []const u8, args: anytype) i64 {
    var b: [160]u8 = undefined;
    const msg = std.fmt.bufPrintSentinel(&b, fmt, args, 0) catch return -E.INVAL;
    kc.sockCtl(fd, msg) catch return kerr();
    return 0;
}

fn connectCall(p: *Process, fd: i32, va: u64, len: u64) Err!i64 {
    if (unixOf(p, fd)) |u| return unixConnect(p, fd, u, va, len);
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    const a = switch (try readSockaddr(p, va, len)) {
        .addr => |a| a,
        .unspec => {
            // Dissolving a UDP association, as glibc's getaddrinfo does
            // between the route probes it makes on one socket, so each
            // probe's source address is its own. A socket the program
            // bound keeps its host socket, and its address, as before.
            if (so.s.stype == SOCK_DGRAM and so.s.connected and so.s.bound_len == 0) {
                const r = ctlMsg(fd, "disconnect", .{});
                if (r < 0) return r;
                so.s.connected = false;
                so.s.peer = null;
            }
            return 0;
        },
        .err => |e| return e,
    };
    var tb: [96]u8 = undefined;
    const t = addrText(&tb, a);
    if (so.s.stype == SOCK_STREAM and so.s.connected) return -E.ISCONN;
    if (so.s.stype == SOCK_STREAM and flagsOf(p, fd).nonblock) {
        const r = ctlMsg(fd, "nbconnect {s}", .{t});
        if (r < 0) return r;
        so.s.connected = true;
        return -E.INPROGRESS;
    }
    const r = ctlMsg(fd, "connect {s}", .{t});
    if (r < 0) return r;
    so.s.connected = true;
    if (so.s.stype == SOCK_DGRAM) so.s.peer = a;
    return 0;
}

fn bindCall(p: *Process, fd: i32, va: u64, len: u64) Err!i64 {
    if (unixOf(p, fd)) |u| return if (u.netlink) 0 else unixBind(p, u, va, len);
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    const a = switch (try readSockaddr(p, va, len)) {
        .addr => |a| a,
        else => return -E.INVAL,
    };
    var tb: [96]u8 = undefined;
    // devip announces on every address for a zero one, which is IPv6 (and
    // IPv4 too, unless IPV6_V6ONLY) on a host that has IPv6. An IPv4
    // socket's wildcard is named, so it stays IPv4 and doesn't collide
    // with an IPv6 one on the same port.
    const any = std.mem.allEqual(u8, a.ip[0..10], 0) and (std.mem.allEqual(u8, a.ip[10..], 0) or (isV4(&a.ip) and std.mem.allEqual(u8, a.ip[12..], 0)));
    const t = if (any and so.s.family == AF_INET)
        std.fmt.bufPrint(&tb, "0.0.0.0!{d}", .{a.port}) catch unreachable
    else if (any)
        std.fmt.bufPrint(&tb, "{d}", .{a.port}) catch unreachable
    else
        addrText(&tb, a);
    @memcpy(so.s.bound[0..t.len], t);
    so.s.bound_len = @intCast(t.len);
    // A datagram socket receives once bound; a stream one announces at
    // listen. A stream bind to port 0 takes its port now, as Linux's
    // does, so getsockname between bind and listen names it (servers
    // and test harnesses that bind to port 0 read it back before
    // listening): an announce on a conversation of its own, closed again,
    // leaves the port free for listen's. Where the policy refuses one,
    // the port stays 0 until listen.
    if (so.s.stype != SOCK_DGRAM) {
        if (a.port == 0) {
            if (ephemeralPort(p, t)) |port| {
                var nb: [96]u8 = undefined;
                const nt = boundText(&nb, t, port);
                @memcpy(so.s.bound[0..nt.len], nt);
                so.s.bound_len = @intCast(nt.len);
            }
        }
        return 0;
    }
    const r = ctlMsg(fd, "announce {s}", .{t});
    // A client's bind to any address and port 0, as busybox nslookup's
    // before its connect, needs no announce: where the policy refuses
    // one (--net outbound), the socket stays unbound and its connect or
    // first sendto binds it, as Linux's do (design/epoch-0/linux-net.md).
    if (r == -E.ACCES and any and a.port == 0) {
        so.s.bound_len = 0;
        return 0;
    }
    return r;
}

/// A free TCP port for a bind to `t` (announce's form, with port 0): what
/// a conversation announced there is given, before it's closed.
fn ephemeralPort(p: *Process, t: []const u8) ?u16 {
    const fd = switch (openConv(p, "/net/tcp/clone", ip_tcp, true) catch return null) {
        .fd => |f| f,
        .err => return null,
    };
    defer kern.close(fd) catch {};
    if (ctlMsg(fd, "announce {s}", .{t}) < 0) return null;
    const conv = convOf(fd) orelse return null;
    var rb: [128]u8 = undefined;
    const port = parseAddrText(convRead(conv, "local", &rb) orelse return null).port;
    return if (port == 0) null else port;
}

/// `t` (ADDR!0, or a bare 0 for the wildcard) with `port` for its port.
fn boundText(buf: []u8, t: []const u8, port: u16) []const u8 {
    const host = if (std.mem.lastIndexOfScalar(u8, t, '!')) |i| t[0 .. i + 1] else "";
    return std.fmt.bufPrint(buf, "{s}{d}", .{ host, port }) catch t;
}

fn listenCall(p: *Process, fd: i32) Err!i64 {
    if (unixOf(p, fd)) |u| return unixListen(p, fd, u);
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    if (so.s.stype != SOCK_STREAM) return -E.OPNOTSUPP;
    if (so.s.listening) return 0;
    const t = if (so.s.bound_len > 0) so.s.bound[0..so.s.bound_len] else if (so.s.family == AF_INET) "0.0.0.0!0" else "0";
    const r = ctlMsg(fd, "announce {s}", .{t});
    if (r < 0) return r;
    so.s.listening = true;
    return 0;
}

/// Waits, interruptibly, until fd has one of `events` (or an error or
/// hangup). Returns 0, or -EINTR.
fn waitReady(fd: i32, events: u32) i64 {
    var pf = [1]kc.PollFd{.{ .fd = fd, .events = @intCast(events), .revents = 0 }};
    _ = kc.poll(&pf, -1, null) catch return -E.INTR;
    return 0;
}

fn acceptCall(p: *Process, fd: i32, addr: u64, lenp: u64, flags: u32) Err!i64 {
    if (unixOf(p, fd)) |u| return unixAccept(p, fd, u, addr, lenp, flags);
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    if (!so.s.listening) return -E.INVAL;
    const family = so.s.family;
    const conv = so.conv;
    // devip's listen open waits in the host's accept, which a note can't
    // interrupt, so it's opened only once a connection is pending.
    if (flagsOf(p, fd).nonblock) {
        const r = kc.fdReady(fd, kc.POLLIN) orelse return -E.BADF;
        if (r & kc.POLLIN == 0) return -E.AGAIN;
    } else {
        const w = waitReady(fd, kc.POLLIN);
        if (w < 0) return w;
    }
    var b: [64]u8 = undefined;
    // A mounted conversation's listen is its server's, in the 9front
    // view's /net, which says it's readable once a call waits.
    const listen = if (conv & conv_remote != 0)
        std.fmt.bufPrintSentinel(&b, "/net/{s}/{d}/listen", .{ protoName(conv), conv & 0xfff }, 0) catch unreachable
    else
        std.fmt.bufPrintSentinel(&b, "#I/{s}/{d}/listen", .{ protoName(conv), conv & 0xfff }, 0) catch unreachable;
    const opened = try openConv(p, listen, protoOf(conv), flags & SOCK_CLOEXEC != 0);
    const nfd = switch (opened) {
        .fd => |f| f,
        .err => |e| return e,
    };
    const nconv = convOf(nfd) orelse return -E.IO;
    {
        p.g.lockSpin();
        defer p.g.lock.unlock();
        p.g.putSock(nconv, .{ .family = family, .stype = SOCK_STREAM, .connected = true }) catch return -E.NOMEM;
    }
    if (flags & SOCK_NONBLOCK != 0) setFlags(p, nfd, .{ .nonblock = true });
    if (addr != 0) {
        var rb: [128]u8 = undefined;
        const t = convRead(nconv, "remote", &rb) orelse "";
        try writeSockaddr(p, addr, lenp, family, parseAddrText(t));
    }
    return nfd;
}

fn sockName(p: *Process, fd: i32, va: u64, lenp: u64, peer: bool) Err!i64 {
    if (unixOf(p, fd)) |u| {
        if (u.netlink) {
            // The kernel's port id is 0; a socket's is its tgid.
            try writeNlAddr(p, va, lenp, if (peer) 0 else p.g.tgid);
            return 0;
        }
        if (peer and u.state != .connected) return -E.NOTCONN;
        try writeUnixAddr(p, va, lenp, if (peer) u.peer[0..u.peer_len] else u.path[0..u.path_len]);
        return 0;
    }
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    if (peer and !so.s.connected) return -E.NOTCONN;
    var rb: [128]u8 = undefined;
    const t = convRead(so.conv, if (peer) "remote" else "local", &rb) orelse return -E.IO;
    var a = parseAddrText(t);
    // A conversation redirected to the machine's resolver gives the
    // address it was dialled with (design/linux-dns.md).
    if (peer and so.conv & conv_remote == 0 and isV4(&a.ip) and a.ip[12] == 127) {
        var lb: [128]u8 = undefined;
        if (convRead(so.conv, "local", &lb)) |lt| _ = kern.dnsPeer(if (protoOf(so.conv) == ip_udp) .udp else .tcp, parseAddrText(lt).port, &a.ip, &a.port);
    }
    // A stream socket bound but not yet listening or connected hasn't
    // announced, so its conversation has no local address: answer with
    // the one bind kept, as Kestrel reads it back between bind and listen.
    if (!peer and a.port == 0 and so.s.bound_len > 0) a = boundAddr(so.s.bound[0..so.s.bound_len]);
    try writeSockaddr(p, va, lenp, so.s.family, a);
    return 0;
}

/// The address a bind kept, in announce's form: ADDR!PORT, or a bare
/// port for the wildcard.
fn boundAddr(t: []const u8) kc.NetAddr {
    if (std.mem.lastIndexOfScalar(u8, t, '!') != null) return parseAddrText(t);
    return .{ .port = std.fmt.parseInt(u16, t, 10) catch 0 };
}

fn shutdownCall(p: *Process, fd: i32, how: u32) Err!i64 {
    if (unixOf(p, fd)) |u| return if (u.state != .connected) -E.NOTCONN else if (how > 2) -E.INVAL else 0;
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    if (!so.s.connected) return -E.NOTCONN;
    const h = switch (how) {
        0 => "rd",
        1 => "wr",
        2 => "rdwr",
        else => return -E.INVAL,
    };
    return ctlMsg(fd, "shutdown {s}", .{h});
}

fn setsockopt(p: *Process, fd: i32, level: u32, name: u32, va: u64, len: u64) Err!i64 {
    if (unixOf(p, fd) != null) {
        if (level == SOL_SOCKET and name == SO_PASSCRED) {
            var v: i32 = 0;
            if (len >= 4) {
                var b: [4]u8 = undefined;
                try p.readMem(va, &b);
                v = std.mem.readInt(i32, &b, .little);
            } else if (len > 0) {
                var b: [1]u8 = undefined;
                try p.readMem(va, &b);
                v = b[0];
            }
            if (scmReadKey(fd)) |key| passcredSet(key, v != 0);
        }
        return 0;
    }
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    if (udpOffload(level, name)) return -E.NOPROTOOPT;
    var v: i32 = 0;
    if (len >= 4) {
        var b: [4]u8 = undefined;
        try p.readMem(va, &b);
        v = std.mem.readInt(i32, &b, .little);
    } else if (len > 0) {
        var b: [1]u8 = undefined;
        try p.readMem(va, &b);
        v = b[0];
    }
    so.s.setOpt(level, name, v);
    const ctl: ?[]const u8 = switch (level) {
        SOL_SOCKET => switch (name) {
            SO_REUSEADDR => "reuseaddr",
            SO_KEEPALIVE => "keepalive",
            SO_RCVBUF => "rcvbuf",
            SO_SNDBUF => "sndbuf",
            else => null,
        },
        IPPROTO_TCP => switch (name) {
            TCP_NODELAY => "nodelay",
            TCP_KEEPIDLE => "keepidle",
            TCP_KEEPINTVL => "keepintvl",
            TCP_KEEPCNT => "keepcnt",
            else => null,
        },
        IPPROTO_IPV6 => if (name == IPV6_V6ONLY) "v6only" else null,
        else => null,
    };
    // Options h9 can't honour are kept, so getsockopt reports them.
    if (ctl) |n| _ = ctlMsg(fd, "sockopt {s} {d}", .{ n, v });
    return 0;
}

fn getsockopt(p: *Process, fd: i32, level: u32, name: u32, va: u64, lenp: u64) Err!i64 {
    if (unixOf(p, fd)) |u| return unixGetsockopt(p, u, fd, level, name, va, lenp);
    const so = sockOf(p, fd) orelse return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    if (udpOffload(level, name)) return -E.NOPROTOOPT;
    const v: i32 = switch (level) {
        SOL_SOCKET => switch (name) {
            SO_ERROR => @intCast(kc.soError(fd)),
            SO_TYPE => so.s.stype,
            SO_DOMAIN => so.s.family,
            SO_PROTOCOL => if (so.s.stype == SOCK_STREAM) IPPROTO_TCP else 17,
            SO_ACCEPTCONN => @intFromBool(so.s.listening),
            SO_SNDBUF, SO_RCVBUF => so.s.opt(level, name) orelse 212992,
            else => so.s.opt(level, name) orelse 0,
        },
        else => so.s.opt(level, name) orelse 0,
    };
    var lb: [4]u8 = undefined;
    try p.readMem(lenp, &lb);
    const have = std.mem.readInt(u32, &lb, .little);
    var b: [4]u8 = undefined;
    std.mem.writeInt(i32, &b, v, .little);
    try p.writeMem(va, b[0..@min(4, have)]);
    std.mem.writeInt(u32, &lb, 4, .little);
    try p.writeMem(lenp, &lb);
    return 0;
}

/// Gathers or scatters a msghdr's iovecs through one buffer.
const MsgHdr = struct {
    name: u64,
    namelen: u32,
    iov: u64,
    iovlen: u64,
    control: u64,
    controllen: u64,
    flags_va: u64,
    /// Where msg_namelen and msg_controllen are, to write them back.
    namelen_va: u64,
    controllen_va: u64,

    fn read(p: *Process, va: u64) Err!MsgHdr {
        if (p.is32()) {
            // i386: seven 32-bit fields.
            var w: [7]u32 = undefined;
            try p.readMem(va, std.mem.sliceAsBytes(&w));
            return .{ .name = w[0], .namelen = w[1], .iov = w[2], .iovlen = w[3], .control = w[4], .controllen = w[5], .flags_va = va + 24, .namelen_va = va + 4, .controllen_va = va + 20 };
        }
        var b: [56]u8 = undefined;
        try p.readMem(va, &b);
        return .{
            .namelen_va = va + 8,
            .controllen_va = va + 40,
            .name = std.mem.readInt(u64, b[0..8], .little),
            .namelen = std.mem.readInt(u32, b[8..12], .little),
            .iov = std.mem.readInt(u64, b[16..24], .little),
            .iovlen = std.mem.readInt(u64, b[24..32], .little),
            .control = std.mem.readInt(u64, b[32..40], .little),
            .controllen = std.mem.readInt(u64, b[40..48], .little),
            .flags_va = va + 48,
        };
    }

    fn total(m: MsgHdr, p: *Process) Err!u64 {
        if (m.iovlen > 1024) return error.TooBig;
        return p.iovTotal(m.iov, m.iovlen);
    }
};

/// read and write on a socket from a mounted /net (see rwOne).
fn remoteRw(p: *Process, fd: i32, s: *Sock, buf: u64, len_in: u64, comptime dir: Dir) Err!i64 {
    const len = @min(len_in, 1 << 20);
    const tmp = p.gpa.alloc(u8, len) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    switch (dir) {
        .read => {
            var from: kc.NetAddr = .{};
            const r = recvBuf(p, fd, tmp, 0, &from);
            if (r <= 0) return r;
            const n: usize = @intCast(@min(r, @as(i64, @intCast(len))));
            try p.writeMem(buf, tmp[0..n]);
            return @intCast(n);
        },
        .write => {
            try p.readMem(buf, tmp);
            return sendBuf(p, fd, s, tmp, 0, 0, 0);
        },
    }
}

fn sendCall(p: *Process, fd: i32, buf_va: u64, len_in: u64, flags: u32, to_va: u64, to_len: u64) Err!i64 {
    const so = sockOf(p, fd) orelse {
        // send on a pipe from socketpair, or a Unix socket, is a write.
        // A netlink socket's too: rw takes its request.
        if (kc.fdInfo(fd) catch null) |info| if (info.dc == '|') {
            if (try passcredWrite(p, fd, len_in)) |e| return e;
            return rw(p, fd, buf_va, len_in, -1, .write);
        };
        return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    };
    const len = @min(len_in, 1 << 20);
    const tmp = p.gpa.alloc(u8, len) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    try p.readMem(buf_va, tmp);
    return sendBuf(p, fd, so.s, tmp, flags, to_va, to_len);
}

fn sendBuf(p: *Process, fd: i32, s: *Sock, data: []const u8, flags: u32, to_va: u64, to_len: u64) Err!i64 {
    var to: ?kc.NetAddr = null;
    var implicit = false;
    if (to_va != 0 and s.stype == SOCK_DGRAM) {
        to = switch (try readSockaddr(p, to_va, to_len)) {
            .addr => |a| a,
            .unspec => null,
            .err => |e| return e,
        };
        // An unbound, unconnected datagram socket has no host socket yet:
        // connect it to the first destination (allowed wherever a
        // connect is, unlike a bind).
        if (to != null and !s.connected and s.bound_len == 0) {
            var tb: [96]u8 = undefined;
            const r = ctlMsg(fd, "connect {s}", .{addrText(&tb, to.?)});
            if (r < 0) return r;
            s.connected = true;
            s.peer = to;
            to = null;
            implicit = true;
        } else if (to != null and s.connected) {
            if (s.peer) |pa| if (std.meta.eql(pa, to.?)) {
                to = null;
            };
        }
    } else if (!s.connected and s.stype == SOCK_STREAM) return -E.PIPE;
    const dontwait = flags & MSG_DONTWAIT != 0 or flagsOf(p, fd).nonblock;
    while (true) {
        if (!dontwait) {
            const w = waitReady(fd, kc.POLLOUT);
            if (w < 0) return w;
        }
        const r = kc.sockSend(fd, data, true, if (to) |*t| t else null);
        if (r == -E.AGAIN and !dontwait) continue;
        // The connect above may have been allowed only as a route probe
        // (design/linux-dns.md), which can't send: the socket isn't the
        // program's connected one, so its next sendto connects again.
        if (r == -E.ACCES and implicit) {
            s.connected = false;
            s.peer = null;
        }
        if (r == -E.PIPE and flags & MSG_NOSIGNAL == 0) _ = p.host.kill(p.host.ctx, p, p.pid, sig.SIGPIPE, .{});
        return r;
    }
}

/// MSG_DONTWAIT on a pipe-backed socket (Unix or netlink) whose fd
/// blocks: whether nothing's there to read, so the call fails with
/// EAGAIN rather than waiting in the pipe's read. libwayland and
/// Chromium's netlink reader both read this way until EAGAIN.
fn pipeWouldBlock(p: *Process, fd: i32, flags: u32) bool {
    if (flags & MSG_DONTWAIT == 0 or flagsOf(p, fd).nonblock) return false;
    const r = kc.fdReady(fd, kc.POLLIN) orelse return false;
    return r == 0;
}

fn recvCall(p: *Process, fd: i32, buf_va: u64, len_in: u64, flags: u32, from_va: u64, from_len: u64) Err!i64 {
    const so = sockOf(p, fd) orelse {
        if (kc.fdInfo(fd) catch null) |info| if (info.dc == '|') {
            if (try nlPeekCall(p, fd, &.{.{ buf_va, len_in }}, flags)) |r| {
                if (r >= 0 and from_va != 0) try writeNlAddr(p, from_va, from_len, 0);
                return r;
            }
            if (pipeWouldBlock(p, fd, flags)) return -E.AGAIN;
            const r = try rw(p, fd, buf_va, len_in, -1, .read);
            if (r >= 0 and from_va != 0) if (unixOf(p, fd)) |u| if (u.netlink) try writeNlAddr(p, from_va, from_len, 0);
            return r;
        };
        return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    };
    const len = @min(len_in, 1 << 20);
    const tmp = p.gpa.alloc(u8, len) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    var from: kc.NetAddr = .{};
    const r = recvBuf(p, fd, tmp, flags, &from);
    if (r < 0) return r;
    // A mounted /net's conversation has one peer, which it doesn't name.
    if (so.conv & conv_remote != 0) if (so.s.peer) |pa| {
        from = pa;
    };
    const n: usize = @intCast(@min(r, @as(i64, @intCast(len))));
    try p.writeMem(buf_va, tmp[0..n]);
    if (from_va != 0) try writeSockaddr(p, from_va, from_len, so.s.family, from);
    return if (flags & MSG_TRUNC != 0) r else @intCast(n);
}

fn recvBuf(p: *Process, fd: i32, buf: []u8, flags: u32, from: *kc.NetAddr) i64 {
    const dontwait = flags & MSG_DONTWAIT != 0 or flagsOf(p, fd).nonblock;
    const peek = flags & MSG_PEEK != 0;
    var got: usize = 0;
    while (true) {
        // Wait here, where a signal can interrupt, then take what's there.
        if (!dontwait) {
            const w = waitReady(fd, kc.POLLIN);
            if (w < 0) return if (got > 0) @intCast(got) else w;
        }
        const r = kc.sockRecv(fd, buf[got..], peek, true, from);
        if (r == -E.AGAIN and !dontwait) continue;
        if (r < 0) return if (got > 0) @intCast(got) else r;
        got += @intCast(r);
        if (flags & MSG_WAITALL == 0 or r == 0 or got == buf.len or peek) return @intCast(got);
    }
}

fn sendmsg(p: *Process, fd: i32, msg_va: u64, flags: u32) Err!i64 {
    const so = sockOf(p, fd) orelse {
        if (kc.fdInfo(fd) catch null) |info| if (info.dc == '|') {
            const m = try MsgHdr.read(p, msg_va);
            if (unixOf(p, fd)) |u| if (u.netlink) {
                const total = @min(try m.total(p), 1 << 16);
                const tmp = p.gpa.alloc(u8, total) catch return -E.NOMEM;
                defer p.gpa.free(tmp);
                var off: usize = 0;
                var i: u64 = 0;
                while (i < m.iovlen and off < total) : (i += 1) {
                    const base, const l0 = try p.iovec(m.iov, i);
                    const l = @min(l0, total - off);
                    try p.readMem(base, tmp[off .. off + l]);
                    off += l;
                }
                return netlinkSend(p, fd, tmp[0..off]);
            };
            if (m.control != 0 or passcred_live.load(.monotonic) > 0) {
                const r = try scmSend(p, fd, info.qpath, m.control, if (m.control == 0) 0 else m.controllen, try m.total(p));
                if (r < 0) return r;
            }
            return rwv(p, fd, m.iov, m.iovlen, -1, .write);
        };
        return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    };
    const m = try MsgHdr.read(p, msg_va);
    const total = @min(try m.total(p), 1 << 20);
    const tmp = p.gpa.alloc(u8, total) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    var off: usize = 0;
    var i: u64 = 0;
    while (i < m.iovlen and off < total) : (i += 1) {
        const base, const l0 = try p.iovec(m.iov, i);
        const l = @min(l0, total - off);
        try p.readMem(base, tmp[off .. off + l]);
        off += l;
    }
    return sendBuf(p, fd, so.s, tmp[0..off], flags, m.name, m.namelen);
}

fn recvmsg(p: *Process, fd: i32, msg_va: u64, flags: u32) Err!i64 {
    const so = sockOf(p, fd) orelse {
        if (kc.fdInfo(fd) catch null) |info| if (info.dc == '|') {
            const m = try MsgHdr.read(p, msg_va);
            if (flags & MSG_PEEK != 0 and nlq_live.load(.monotonic) > 0 and m.iovlen <= 1024) {
                var iv: [16][2]u64 = undefined;
                const k: usize = @intCast(@min(m.iovlen, iv.len));
                for (iv[0..k], 0..) |*v, i| v.* = try p.iovec(m.iov, i);
                if (try nlPeekCall(p, fd, iv[0..k], flags)) |r| {
                    try p.writePtr(m.controllen_va, 0);
                    try p.writeU32(m.flags_va, flags & MSG_CMSG_CLOEXEC);
                    if (r >= 0 and m.name != 0) try writeNlAddr(p, m.name, m.namelen_va, 0);
                    return r;
                }
            }
            if (pipeWouldBlock(p, fd, flags)) return -E.AGAIN;
            p.scm_want = true;
            p.scm_got = null;
            const r = rwv(p, fd, m.iov, m.iovlen, -1, .read) catch |e| {
                p.scm_want = false;
                if (p.scm_got) |b| scmDiscard(b);
                p.scm_got = null;
                return e;
            };
            p.scm_want = false;
            var got = p.scm_got;
            p.scm_got = null;
            // The kernel sends netlink answers: its pid and ids are 0.
            // GLib's network monitor ignores a message without them.
            if (got == null and r > 0 and passcred_live.load(.monotonic) > 0) if (unixOf(p, fd)) |u| if (u.netlink) if (scmReadKey(fd)) |key| if (passcredHas(key)) {
                got = .{ .key = key, .pos = 0, .len = 0, .base = 0, .n = 0, .modes = undefined, .cred = .{ 0, 0, 0 } };
            };
            try scmRecv(p, m, flags, got);
            if (r >= 0 and m.name != 0) if (unixOf(p, fd)) |u| if (u.netlink) try writeNlAddr(p, m.name, m.namelen_va, 0);
            return r;
        };
        return if (kc.fdInfo(fd)) |_| -E.NOTSOCK else |_| -E.BADF;
    };
    const m = try MsgHdr.read(p, msg_va);
    const total = @min(try m.total(p), 1 << 20);
    const tmp = p.gpa.alloc(u8, total) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    var from: kc.NetAddr = .{};
    const r = recvBuf(p, fd, tmp, flags, &from);
    if (r < 0) return r;
    if (so.conv & conv_remote != 0) if (so.s.peer) |pa| {
        from = pa;
    };
    const n: usize = @intCast(@min(r, @as(i64, @intCast(total))));
    var off: usize = 0;
    var i: u64 = 0;
    while (i < m.iovlen and off < n) : (i += 1) {
        const base, const l0 = try p.iovec(m.iov, i);
        const l = @min(l0, n - off);
        try p.writeMem(base, tmp[off .. off + l]);
        off += l;
    }
    if (m.name != 0) {
        // msg_namelen is in the msghdr itself.
        try writeSockaddr(p, m.name, m.namelen_va, so.s.family, from);
    }
    try p.writePtr(m.controllen_va, 0); // msg_controllen: no control data
    try p.writeU32(m.flags_va, flags & MSG_CMSG_CLOEXEC);
    return r;
}

// SCM_RIGHTS on Unix sockets, which are pipe ends. The kernel's pipes
// can't carry fds, so sendmsg posts each passed fd in #s as `lxf.N`
// before it writes the data, and queues a batch naming the posts under
// the pipe end that will read it, at the pipe's write position then
// (qio's qpos), where the message will start. Reads on that end stop at
// a batch's message, as Linux's stop at a message with control data;
// the read whose bytes hold that position takes the batch: recvmsg opens
// the posts as new fds and removes them, and any other read closes them,
// as Linux discards fds that a read without room for them would get.
// Positions only grow, so a read that took its bytes just before a batch
// was queued, and is counted just after, can't take that batch: a count
// of bytes ahead, counted down by each read, gave such a read the next
// message's fds (Chromium's zygote then read a fork request's fds with a
// message that had none, and exited).
// Batches wait in one list for every machine in the process, keyed by
// the pipe (pipe ids are the kernel's), and are few: a receiver takes
// them as it reads.
pub const ScmBatch = struct {
    key: u64,
    /// The pipe's stream position where the message starts.
    pos: u64,
    /// The message's length: the read that takes the fds ends with it.
    len: u64,
    base: u32,
    n: u32,
    modes: [scm_max]u8,
    /// Each fd's socket type if it's a connected Unix socket (as from
    /// socketpair), or 0, so the receiver's fd is a socket too: WebKit
    /// passes its processes the ends of socketpairs.
    stypes: [scm_max]u8 = @splat(0),
    /// The sender's pid, uid, and gid, for a reader with SO_PASSCRED.
    cred: ?[3]u32 = null,
};
const scm_max = 64;
var scm_mutex: std.atomic.Mutex = .unlocked;
var scm_list: std.ArrayList(ScmBatch) = .empty;
var scm_live: std.atomic.Value(usize) = .init(0);
var scm_seq: std.atomic.Value(u32) = .init(0);
/// The read keys (`scmKey`) of Unix socket ends with SO_PASSCRED set.
/// A message sent toward one carries the sender's credentials, which
/// recvmsg gives as SCM_CREDENTIALS, as Linux attaches them whether or
/// not the sender asked. WebKit reads its child's pid this way. Under
/// scm_mutex.
var passcred_keys: std.AutoHashMapUnmanaged(u64, void) = .empty;
var passcred_live: std.atomic.Value(usize) = .init(0);
const SCM_CREDENTIALS = 2;

fn passcredSet(key: u64, on: bool) void {
    scmLock();
    defer scm_mutex.unlock();
    if (on) {
        passcred_keys.put(scm_gpa, key, {}) catch return;
    } else {
        _ = passcred_keys.remove(key);
    }
    passcred_live.store(passcred_keys.count(), .monotonic);
}

fn passcredHas(key: u64) bool {
    if (passcred_live.load(.monotonic) == 0) return false;
    scmLock();
    defer scm_mutex.unlock();
    return passcred_keys.contains(key);
}
const scm_gpa = @import("../../web.zig").gpa;
const SCM_RIGHTS = 1;
const MSG_CMSG_CLOEXEC = 0x40000000;
const MSG_CTRUNC = 0x8;

fn scmLock() void {
    while (!scm_mutex.tryLock()) std.atomic.spinLoopHint();
}

/// The key for the end of the pipe `qpath` that reads: that end itself,
/// or, with `peer`, the end that a write on `qpath` reaches.
fn scmKey(qpath: u64, peer: bool) u64 {
    const t = qpath & 0x1f;
    const rt = if (peer) (if (t == 1) @as(u64, 2) else 1) else t;
    return ((qpath >> 5) << 2) | rt;
}

fn scmReadKey(fd: i32) ?u64 {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dc != '|' or info.dir) return null;
    return scmKey(info.qpath, false);
}

/// How much of `len` a read of pipe end `fd` (on `key`) may take: up to
/// the next message with fds, or that message alone if the read starts
/// at it.
fn scmClamp(key: u64, fd: i32, len: u64) u64 {
    const here = kc.pipePos(fd, false) orelse return len;
    scmLock();
    defer scm_mutex.unlock();
    var next: ?ScmBatch = null;
    for (scm_list.items) |b| {
        if (b.key != key or b.pos < here) continue;
        if (next == null or b.pos < next.?.pos) next = b;
    }
    const b = next orelse return len;
    // A read that starts at the message ends with it, as Linux's do.
    if (b.pos == here) return @max(1, @min(len, b.len));
    return @min(len, b.pos - here);
}

/// After a read of n bytes from pipe end `fd` (on `key`): the batch whose
/// message starts within them goes to recvmsg (`scm_want`) or is closed,
/// and so do any whose messages were read before without being seen.
fn scmConsumed(p: *Process, key: u64, fd: i32, n: u64) void {
    const end = kc.pipePos(fd, false) orelse return;
    const start = end -| n;
    var taken: ?ScmBatch = null;
    var stale: [8]ScmBatch = undefined;
    var nstale: usize = 0;
    {
        scmLock();
        defer scm_mutex.unlock();
        var i: usize = 0;
        while (i < scm_list.items.len) {
            const b = scm_list.items[i];
            if (b.key != key or b.pos >= end) {
                i += 1;
                continue;
            }
            if (b.pos >= start and (taken == null or b.pos < taken.?.pos)) {
                if (taken) |t| if (nstale < stale.len) {
                    stale[nstale] = t;
                    nstale += 1;
                };
                taken = scm_list.orderedRemove(i);
            } else if (nstale < stale.len) {
                stale[nstale] = scm_list.orderedRemove(i);
                nstale += 1;
            } else {
                i += 1;
                continue;
            }
            _ = scm_live.fetchSub(1, .monotonic);
        }
    }
    for (stale[0..nstale]) |b| scmDiscard(b);
    const t = taken orelse return;
    if (p.scm_want and p.scm_got == null) p.scm_got = t else scmDiscard(t);
}

fn scmPost(base: u32, i: u32, out: *[32]u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(out, "#s/lxf.{d}", .{base +% i}, 0) catch unreachable;
}

/// Closes the fds of every batch waiting for `key`'s reader.
fn scmDropKey(key: u64) void {
    while (true) {
        const b = blk: {
            scmLock();
            defer scm_mutex.unlock();
            for (scm_list.items, 0..) |x, i| if (x.key == key) {
                _ = scm_live.fetchSub(1, .monotonic);
                break :blk scm_list.orderedRemove(i);
            };
            return;
        };
        scmDiscard(b);
    }
}

/// Closes a batch's fds: removes its posts.
fn scmDiscard(b: ScmBatch) void {
    var i: u32 = 0;
    while (i < b.n) : (i += 1) {
        var nb: [32]u8 = undefined;
        kern.remove(scmPost(b.base, i, &nb)) catch {};
    }
}

/// sendmsg's control messages: SCM_RIGHTS fds are posted and queued for
/// the peer; SCM_CREDENTIALS and others are accepted and dropped.
/// A plain write, writev, or send on a Unix socket whose reader set
/// SO_PASSCRED carries the writer's credentials too, as on Linux;
/// sendmsg attaches them through scmSend itself. Returns an error to
/// fail the write with, or null.
fn passcredWrite(p: *Process, fd: i32, len: u64) Err!?i64 {
    if (passcred_live.load(.monotonic) == 0) return null;
    const u = unixOf(p, fd) orelse return null;
    if (u.netlink) return null;
    const info = kc.fdInfo(fd) catch return null;
    if (info.dc != '|') return null;
    const r = try scmSend(p, fd, info.qpath, 0, 0, len);
    return if (r < 0) r else null;
}

fn scmSend(p: *Process, fd: i32, qpath: u64, ctl: u64, ctllen: u64, msg_len: u64) Err!i64 {
    const is32 = p.is32();
    const hdr: usize = if (is32) 12 else 16;
    const al: u64 = if (is32) 4 else 8;
    var fds: [scm_max]i32 = undefined;
    var n: u32 = 0;
    var off: u64 = 0;
    while (off + hdr <= ctllen) {
        var h: [16]u8 = undefined;
        try p.readMem(ctl + off, h[0..hdr]);
        const len: u64 = if (is32) std.mem.readInt(u32, h[0..4], .little) else std.mem.readInt(u64, h[0..8], .little);
        const lo: usize = if (is32) 4 else 8;
        const level = std.mem.readInt(i32, h[lo..][0..4], .little);
        const typ = std.mem.readInt(i32, h[lo + 4 ..][0..4], .little);
        if (len < hdr or len > ctllen - off) return -E.INVAL;
        if (level == SOL_SOCKET and typ == SCM_RIGHTS) {
            var i: u64 = hdr;
            while (i + 4 <= len) : (i += 4) {
                if (n == scm_max) return -E.INVAL;
                var w: [4]u8 = undefined;
                try p.readMem(ctl + off + i, &w);
                fds[n] = std.mem.readInt(i32, &w, .little);
                n += 1;
            }
        }
        off += (len + al - 1) & ~(al - 1);
    }
    const key = scmKey(qpath, true);
    const cred: ?[3]u32 = if (passcredHas(key)) .{ p.tgid(), p.cred.uid[1], p.cred.gid[1] } else null;
    if (n == 0 and cred == null) return 0;
    var b: ScmBatch = .{ .key = key, .pos = 0, .len = msg_len, .base = scm_seq.fetchAdd(n, .monotonic), .n = 0, .modes = undefined, .cred = cred };
    while (b.n < n) : (b.n += 1) {
        const info = kc.fdInfo(fds[b.n]) catch {
            scmDiscard(b);
            return -E.BADF;
        };
        b.modes[b.n] = info.mode;
        b.stypes[b.n] = if (unixOf(p, fds[b.n])) |u| (if (u.state == .connected and !u.netlink) u.stype else 0) else 0;
        var nb: [32]u8 = undefined;
        const r = srvPost(scmPost(b.base, b.n, &nb)[3..], @intCast(fds[b.n]));
        if (r < 0) {
            scmDiscard(b);
            return r;
        }
    }
    scmLock();
    defer scm_mutex.unlock();
    b.pos = kc.pipePos(fd, true) orelse 0;
    scm_list.append(scm_gpa, b) catch {
        scmDiscard(b);
        return -E.NOMEM;
    };
    _ = scm_live.fetchAdd(1, .monotonic);
    return 0;
}

/// recvmsg's control data: the sender's credentials if the reader asked
/// for them (SO_PASSCRED), then the fds of the batch its read took,
/// opened from their posts, as many as fit (MSG_CTRUNC and closed
/// otherwise).
fn scmRecv(p: *Process, m: MsgHdr, flags: u32, got: ?ScmBatch) Err!void {
    try p.writeU32(m.flags_va, flags & MSG_CMSG_CLOEXEC);
    const b = got orelse {
        try p.writePtr(m.controllen_va, 0);
        return;
    };
    defer scmDiscard(b);
    const is32 = p.is32();
    const hdr: usize = if (is32) 12 else 16;
    const al: u64 = if (is32) 4 else 8;
    const cap: u64 = if (m.control == 0) 0 else m.controllen;
    var buf: [32 + 16 + 4 * scm_max]u8 = @splat(0);
    var used: u64 = 0;
    var truncated = false;
    if (b.cred) |c| {
        const len = hdr + 12;
        if (cap >= len) {
            putCmsgHdr(buf[0..hdr], is32, len, SCM_CREDENTIALS);
            for (c, 0..) |v, j| std.mem.writeInt(u32, buf[hdr + 4 * j ..][0..4], v, .little);
            used = (len + al - 1) & ~(al - 1);
        } else truncated = true;
    }
    const room: u64 = if (cap < used + hdr + 4) 0 else (cap - used - hdr) / 4;
    var k: u32 = 0;
    var i: u32 = 0;
    while (i < b.n and k < room) : (i += 1) {
        var nb: [32]u8 = undefined;
        const nfd = kern.open(scmPost(b.base, i, &nb), b.modes[i]) catch continue;
        if (flags & MSG_CMSG_CLOEXEC != 0) kc.setCloexec(nfd, true) catch {};
        if (b.stypes[i] != 0 and unixOf(p, nfd) == null) _ = unixPut(p, nfd, .{ .stype = b.stypes[i], .state = .connected });
        std.mem.writeInt(i32, buf[@intCast(used + hdr + 4 * k)..][0..4], nfd, .little);
        k += 1;
    }
    if (k < b.n) truncated = true;
    if (k > 0) {
        const len = hdr + 4 * @as(u64, k);
        putCmsgHdr(buf[@intCast(used)..][0..hdr], is32, len, SCM_RIGHTS);
        used += len;
    }
    if (truncated) try p.writeU32(m.flags_va, (flags & MSG_CMSG_CLOEXEC) | MSG_CTRUNC);
    if (used == 0) {
        try p.writePtr(m.controllen_va, 0);
        return;
    }
    try p.writeMem(m.control, buf[0..@intCast(used)]);
    try p.writePtr(m.controllen_va, @min((used + al - 1) & ~(al - 1), cap));
}

/// A struct cmsghdr: its length, SOL_SOCKET, and `typ`.
fn putCmsgHdr(h: []u8, is32: bool, len: u64, typ: i32) void {
    if (is32) {
        std.mem.writeInt(u32, h[0..4], @intCast(len), .little);
        std.mem.writeInt(i32, h[4..8], SOL_SOCKET, .little);
        std.mem.writeInt(i32, h[8..12], typ, .little);
    } else {
        std.mem.writeInt(u64, h[0..8], len, .little);
        std.mem.writeInt(i32, h[8..12], SOL_SOCKET, .little);
        std.mem.writeInt(i32, h[12..16], typ, .little);
    }
}

/// UDP segmentation offload (UDP_SEGMENT) and receive coalescing
/// (UDP_GRO). sendmsg and recvmsg carry no control messages, so a sender
/// that set a segment size would have its batch sent as one oversized
/// datagram. Refusing the options makes QUIC stacks (quinn, quic-go)
/// probe them, see ENOPROTOOPT and send one datagram per call.
fn udpOffload(level: u32, name: u32) bool {
    return level == IPPROTO_UDP and (name == UDP_SEGMENT or name == UDP_GRO);
}
const IPPROTO_UDP = 17;
const UDP_SEGMENT = 103;
const UDP_GRO = 104;

/// A struct mmsghdr: a msghdr and the count it moved, padded to the word.
/// i386's msghdr is 28 bytes, so its mmsghdr is 32 with msg_len at 28;
/// the 64-bit one is 64 with msg_len at 56.
fn mmsghdrSize(p: *const Process) u64 {
    return if (p.is32()) 32 else 64;
}
fn mmsgLenOff(p: *const Process) u64 {
    return if (p.is32()) 28 else 56;
}

/// sendmmsg as a loop over sendmsg: the count sent, or the first message's
/// error. A later message's error ends the batch, as on Linux.
fn sendmmsg(p: *Process, fd: i32, vec: u64, vlen: u32, flags: u32) Err!i64 {
    const n = @min(vlen, 1024);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const hdr = vec + @as(u64, i) * mmsghdrSize(p);
        const r = try sendmsg(p, fd, hdr, flags);
        if (r < 0) return if (i == 0) r else i;
        try p.writeU32(hdr + mmsgLenOff(p), @intCast(r));
    }
    return n;
}

/// recvmmsg as a loop over recvmsg. The first message waits as the socket
/// and flags say; the rest take only what's already queued, as with
/// MSG_WAITFORONE. The timeout isn't honoured: on Linux it's checked only
/// between messages, and callers that batch use non-blocking sockets.
fn recvmmsg(p: *Process, fd: i32, vec: u64, vlen: u32, flags: u32) Err!i64 {
    const n = @min(vlen, 1024);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const hdr = vec + @as(u64, i) * mmsghdrSize(p);
        const f = (flags & ~@as(u32, MSG_WAITFORONE)) | @as(u32, if (i > 0) MSG_DONTWAIT else 0);
        const r = try recvmsg(p, fd, hdr, f);
        if (r < 0) return if (i == 0) r else i;
        try p.writeU32(hdr + mmsgLenOff(p), @intCast(r));
    }
    return n;
}
const MSG_WAITFORONE = 0x10000;

// Named AF_UNIX sockets, on pipes and /srv (devsrv, design/0008). A
// socket is a pipe end in its fd from the start, so poll and epoll see
// it. A listening socket's fd is the read end of a pipe whose write end
// is posted in #s under the bound file's identity (`lx.DEV.QPATH`, or
// `lxa.HEX` for an abstract name). connect makes a pipe for the
// connection, posts one end as `lxc.PID.N`, writes that name down the
// listener's pipe, and keeps the other end as its fd; accept reads a
// name, opens the post and removes it. The bound file is an empty file
// that stands for the socket, so a connect finds it by path. Posts are
// per machine, so sockets connect only within one machine.

pub const USock = struct {
    stype: u8,
    /// An AF_NETLINK socket (netlinkSocket) rather than a Unix one.
    netlink: bool = false,
    state: enum { fresh, bound, listening, connected } = .fresh,
    /// The #s name a connect looks for, once bound.
    key: [48]u8 = undefined,
    key_len: u8 = 0,
    /// sun_path as bound (local) and as the peer's (for getpeername).
    path: [108]u8 = undefined,
    path_len: u8 = 0,
    peer: [108]u8 = undefined,
    peer_len: u8 = 0,
};

var unix_conns: std.atomic.Value(u32) = .init(0);
/// The size of a connect's record on a listener's pipe: a post's name,
/// NUL-padded.
const unix_rec = 32;

fn unixOf(p: *Process, fd: i32) ?*USock {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dc != '|') return null;
    p.g.lockSpin();
    defer p.g.lock.unlock();
    return p.g.usocks.get(info.qpath);
}

/// Registers fd's pipe end as a Unix socket.
fn unixPut(p: *Process, fd: i32, u: USock) i64 {
    const info = kc.fdInfo(fd) catch return -E.BADF;
    const n = p.gpa.create(USock) catch return -E.NOMEM;
    n.* = u;
    p.g.lockSpin();
    defer p.g.lock.unlock();
    p.g.usocks.put(p.gpa, info.qpath, n) catch {
        p.gpa.destroy(n);
        return -E.NOMEM;
    };
    return 0;
}

/// Puts the pipe end `from` in fd's place, keeping fd's socket state and
/// close-on-exec, and closes `from`.
fn unixSwap(p: *Process, fd: i32, from: u31) i64 {
    const old = kc.fdInfo(fd) catch return -E.BADF;
    const cexec = old.cexec;
    _ = kern.dup(from, fd) catch return kerr();
    kern.close(from) catch {};
    kc.setCloexec(@intCast(fd), cexec) catch {};
    const new = kc.fdInfo(fd) catch return -E.BADF;
    p.g.lockSpin();
    defer p.g.lock.unlock();
    const u = p.g.usocks.fetchRemove(old.qpath) orelse return -E.BADF;
    p.g.usocks.put(p.gpa, new.qpath, u.value) catch {
        p.gpa.destroy(u.value);
        return -E.NOMEM;
    };
    return 0;
}

/// AF_NETLINK (netlink.zig): a pipe end, as a Unix socket is, so close,
/// fork, poll and reads work as for any pipe. A send's answers are
/// written to a new pipe whose read end replaces the fd's, one message
/// to a write, so each read takes one datagram. The pipe's other end is
/// held open (`NlQueue.peer`) until the socket closes, so once the
/// answers are read the socket is idle, as a Linux one with no events
/// is: a read blocks, or fails with EAGAIN, and poll doesn't see it
/// ready. A hung-up pipe was always ready, and Chromium's address
/// tracker, which watches the socket for link changes, spun on it.
fn netlinkSocket(p: *Process, type_in: u32, protocol: u32) i64 {
    const st = type_in & 0xf;
    const SOCK_RAW = 3;
    if (st != SOCK_RAW and st != SOCK_DGRAM) return -E.PROTONOSUPPORT;
    if (protocol != netlink.NETLINK_ROUTE) return -E.PROTONOSUPPORT;
    const fds = kern.pipe() catch return kerr();
    const peer = kc.chanGet(fds[1]);
    kern.close(fds[1]) catch {};
    const fd = fds[0];
    if (peer) |ch| if (scmReadKey(fd)) |k| nlqPut(k, &.{}, ch) else kc.chanPut(ch);
    if (type_in & SOCK_CLOEXEC != 0) kc.setCloexec(fd, true) catch {};
    if (type_in & SOCK_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
    const r = unixPut(p, fd, .{ .stype = @intCast(st), .netlink = true, .state = .connected });
    if (r < 0) {
        kern.close(fd) catch {};
        return r;
    }
    return fd;
}

/// The interface addresses a machine's programs see: the host's where the
/// machine has a network (#I isn't masked) and the host lists them;
/// loopback otherwise. `ab` and `lb` hold them, and `hb` the host's
/// list, which their names point into, so it has to outlive them too.
fn ifAddrs(ab: *[32]netlink.Addr, lb: *[2]netlink.Addr, hb: *[32]kc.IfAddr) []const netlink.Addr {
    var addrs: []const netlink.Addr = netlink.loopback(kc.hostHasV6(), lb);
    if (kern.open("#I", kern.OREAD)) |ip| {
        kern.close(ip) catch {};
        const host = kc.hostIfAddrs(hb);
        for (host, 0..) |*h, i| ab[i] = .{
            // Linux calls loopback lo, where macOS and the BSDs say lo0
            // and Windows a long description; programs look for lo.
            .name = if (h.loopback != 0) "lo" else std.mem.sliceTo(&h.name, 0),
            .index = @intCast(h.index),
            .up = h.isup != 0,
            .loopback = h.loopback != 0,
            .mtu = @intCast(h.mtu),
            .ip = h.addr,
            .prefix = @intCast(h.prefix),
        };
        if (host.len > 0) addrs = ab[0..host.len];
    } else |_| {}
    return addrs;
}

fn netlinkSend(p: *Process, fd: i32, req: []const u8) Err!i64 {
    var ab: [32]netlink.Addr = undefined;
    var lb: [2]netlink.Addr = undefined;
    var hb: [32]kc.IfAddr = undefined;
    const addrs = ifAddrs(&ab, &lb, &hb);
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |m| p.gpa.free(m);
        out.deinit(p.gpa);
    }
    netlink.answer(p.gpa, req, p.g.tgid, addrs, &out) catch return -E.NOMEM;
    const fds = kern.pipe() catch return kerr();
    for (out.items) |m| _ = kern.pwrite(fds[1], m, -1) catch {
        kern.close(fds[0]) catch {};
        kern.close(fds[1]) catch {};
        return kerr();
    };
    const peer = kc.chanGet(fds[1]);
    kern.close(fds[1]) catch {};
    const old_key = scmReadKey(fd);
    const r = unixSwap(p, fd, fds[0]);
    if (r < 0) {
        if (peer) |ch| kc.chanPut(ch);
        return r;
    }
    if (old_key) |k| nlqDrop(k);
    if (scmReadKey(fd)) |k| nlqPut(k, out.items, peer) else if (peer) |ch| kc.chanPut(ch);
    return @intCast(req.len);
}

// Netlink answers, kept beside the pipe that holds them by its read key
// (`scmKey`), so that MSG_PEEK sees the next one without taking it from
// the pipe. GLib's network monitor peeks with MSG_TRUNC and no buffer to
// learn a message's size before reading it, and spun on a peek that
// read 0 bytes.
const NlQueue = struct {
    data: []u8,
    /// Each message's length, in order; `head` is the next one to read.
    lens: []u32,
    head: usize = 0,
    off: usize = 0,
    /// The pipe's other end (`kc.chanGet`), held so the socket doesn't
    /// hang up once its answers are read.
    peer: ?*anyopaque = null,
};
var nlq_mutex: std.atomic.Mutex = .unlocked;
var nlq: std.AutoHashMapUnmanaged(u64, NlQueue) = .empty;
var nlq_live: std.atomic.Value(usize) = .init(0);

fn nlqLock() void {
    while (!nlq_mutex.tryLock()) std.atomic.spinLoopHint();
}

fn nlqFree(q: NlQueue) void {
    scm_gpa.free(q.data);
    scm_gpa.free(q.lens);
    if (q.peer) |ch| kc.chanPut(ch);
}

/// Queues msgs as the answers on `key`'s pipe, whose other end `peer`
/// is; the queue takes the reference to `peer`.
fn nlqPut(key: u64, msgs: []const []u8, peer: ?*anyopaque) void {
    var total: usize = 0;
    for (msgs) |m| total += m.len;
    const data = scm_gpa.alloc(u8, total) catch {
        if (peer) |ch| kc.chanPut(ch);
        return;
    };
    const lens = scm_gpa.alloc(u32, msgs.len) catch {
        scm_gpa.free(data);
        if (peer) |ch| kc.chanPut(ch);
        return;
    };
    var o: usize = 0;
    for (msgs, 0..) |m, i| {
        @memcpy(data[o..][0..m.len], m);
        lens[i] = @intCast(m.len);
        o += m.len;
    }
    nlqLock();
    defer nlq_mutex.unlock();
    const g = nlq.getOrPut(scm_gpa, key) catch {
        nlqFree(.{ .data = data, .lens = lens, .peer = peer });
        return;
    };
    if (g.found_existing) nlqFree(g.value_ptr.*);
    g.value_ptr.* = .{ .data = data, .lens = lens, .peer = peer };
    nlq_live.store(nlq.count(), .monotonic);
}

fn nlqDrop(key: u64) void {
    if (nlq_live.load(.monotonic) == 0) return;
    nlqLock();
    defer nlq_mutex.unlock();
    if (nlq.fetchRemove(key)) |e| nlqFree(e.value);
    nlq_live.store(nlq.count(), .monotonic);
}

/// A read took n bytes from the pipe: the messages they cover are gone.
/// A read takes at least one whole message, as a datagram read does.
fn nlqConsumed(key: u64, n: usize) void {
    nlqLock();
    defer nlq_mutex.unlock();
    const q = nlq.getPtr(key) orelse return;
    var left = n;
    var first = true;
    while (q.head < q.lens.len) {
        const l = q.lens[q.head];
        if (!first and l > left) break;
        q.off += l;
        q.head += 1;
        left -|= l;
        first = false;
        if (left == 0) break;
    }
}

/// MSG_PEEK on a netlink socket: copies the next message into `out` (up
/// to its length) and gives the message's full length, or null when
/// there's none queued.
fn nlqPeek(key: u64, out: []u8) ?struct { copied: usize, len: usize } {
    nlqLock();
    defer nlq_mutex.unlock();
    const q = nlq.getPtr(key) orelse return null;
    if (q.head >= q.lens.len) return null;
    const l = q.lens[q.head];
    const c = @min(out.len, l);
    @memcpy(out[0..c], q.data[q.off..][0..c]);
    return .{ .copied = c, .len = l };
}

/// A peek on a netlink socket, into the guest's buffers: the count, as
/// MSG_TRUNC asks, or null to read as usual.
fn nlPeekCall(p: *Process, fd: i32, iov: []const [2]u64, flags: u32) Err!?i64 {
    if (nlq_live.load(.monotonic) == 0 or flags & MSG_PEEK == 0) return null;
    const u = unixOf(p, fd) orelse return null;
    if (!u.netlink) return null;
    const key = scmReadKey(fd) orelse return null;
    var room: usize = 0;
    for (iov) |v| room += @intCast(@min(v[1], 1 << 16));
    const tmp = p.gpa.alloc(u8, room) catch return -E.NOMEM;
    defer p.gpa.free(tmp);
    const r = nlqPeek(key, tmp) orelse
        return if (flags & MSG_DONTWAIT != 0 or flagsOf(p, fd).nonblock) -E.AGAIN else null;
    var o: usize = 0;
    for (iov) |v| {
        if (o >= r.copied) break;
        const l = @min(@as(usize, @intCast(@min(v[1], 1 << 16))), r.copied - o);
        try p.writeMem(v[0], tmp[o..][0..l]);
        o += l;
    }
    return @intCast(if (flags & MSG_TRUNC != 0) r.len else r.copied);
}

/// A sockaddr_nl: family, pad, port id, groups.
fn writeNlAddr(p: *Process, va: u64, lenp: u64, pid: u32) Err!void {
    if (va == 0 or lenp == 0) return;
    var lb: [4]u8 = undefined;
    try p.readMem(lenp, &lb);
    const have = std.mem.readInt(u32, &lb, .little);
    var b: [12]u8 = @splat(0);
    std.mem.writeInt(u16, b[0..2], netlink.AF_NETLINK, .little);
    std.mem.writeInt(u32, b[4..8], pid, .little);
    try p.writeMem(va, b[0..@min(12, have)]);
    std.mem.writeInt(u32, &lb, 12, .little);
    try p.writeMem(lenp, &lb);
}

fn unixSocket(p: *Process, type_in: u32) i64 {
    const st = type_in & 0xf;
    // SOCK_SEQPACKET (5) too: a pipe keeps write boundaries.
    if (st != SOCK_STREAM and st != SOCK_DGRAM and st != 5) return -E.PROTONOSUPPORT;
    const fds = kern.pipe() catch return kerr();
    kern.close(fds[1]) catch {};
    const fd = fds[0];
    if (type_in & SOCK_CLOEXEC != 0) kc.setCloexec(fd, true) catch {};
    if (type_in & SOCK_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
    const r = unixPut(p, fd, .{ .stype = @intCast(st) });
    if (r < 0) {
        kern.close(fd) catch {};
        return r;
    }
    return fd;
}

/// A sockaddr_un's path: a NUL-terminated name, or an abstract one
/// (leading NUL) as is.
fn readUnixPath(p: *Process, va: u64, len: u64, buf: *[108]u8) Err!union(enum) { path: []const u8, err: i64 } {
    if (len < 3 or len > 110) return .{ .err = -E.INVAL };
    var fam: [2]u8 = undefined;
    try p.readMem(va, &fam);
    if (std.mem.readInt(u16, &fam, .little) != AF_UNIX) return .{ .err = -E.AFNOSUPPORT };
    const n: usize = @intCast(len - 2);
    try p.readMem(va + 2, buf[0..n]);
    if (buf[0] == 0) return .{ .path = buf[0..n] };
    return .{ .path = buf[0 .. std.mem.indexOfScalar(u8, buf[0..n], 0) orelse n] };
}

/// The #s name for a socket path: the bound file's identity.
fn unixKey(path: []const u8, out: []u8, create: bool) union(enum) { key: []const u8, err: i64 } {
    if (path[0] == 0) {
        var w: std.Io.Writer = .fixed(out);
        w.writeAll("lxa.") catch {};
        for (path[1..@min(path.len, 20)]) |ch| w.print("{x:0>2}", .{ch}) catch {};
        return .{ .key = w.buffered() };
    }
    var zb: [112]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&zb, "{s}", .{path}, 0) catch return .{ .err = -E.NAMETOOLONG };
    const OEXCL = 0x1000;
    const fd = (if (create) kern.create(z, kern.OREAD | OEXCL, 0o777) else kern.open(z, kern.OREAD)) catch {
        const e = kerr();
        return .{ .err = if (create and e == -E.EXIST) -E.ADDRINUSE else e };
    };
    defer kern.close(fd) catch {};
    const info = kc.fdInfo(fd) catch return .{ .err = -E.IO };
    return .{ .key = std.fmt.bufPrint(out, "lx.{d}.{d}.{d}", .{ info.dc, info.dev, info.qpath }) catch unreachable };
}

/// Posts fd in #s as `name`.
fn srvPost(name: []const u8, fd: u31) i64 {
    var b: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b, "#s/{s}", .{name}, 0) catch return -E.NAMETOOLONG;
    const sfd = kern.create(path, kern.OWRITE, 0o600) catch return kerr();
    defer kern.close(sfd) catch {};
    var nb: [16]u8 = undefined;
    const t = std.fmt.bufPrint(&nb, "{d}", .{fd}) catch unreachable;
    _ = kern.pwrite(sfd, t, -1) catch return kerr();
    return 0;
}

fn srvRemove(name: []const u8) void {
    var b: [64]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&b, "#s/{s}", .{name}, 0) catch return;
    kern.remove(path) catch {};
}

fn unixBind(p: *Process, u: *USock, va: u64, len: u64) Err!i64 {
    if (u.state != .fresh) return -E.INVAL;
    var pb: [108]u8 = undefined;
    const path = switch (try readUnixPath(p, va, len, &pb)) {
        .path => |x| x,
        .err => |e| return e,
    };
    var kb: [48]u8 = undefined;
    const key = switch (unixKey(path, &kb, true)) {
        .key => |k| k,
        .err => |e| return e,
    };
    if (path[0] == 0) {
        // An abstract name is held from the bind by an empty post,
        // which devsrv's create keeps unique; the listen fills it.
        var sb: [64]u8 = undefined;
        const sfd = kern.create(std.fmt.bufPrintSentinel(&sb, "#s/{s}", .{key}, 0) catch return -E.NAMETOOLONG, kern.OWRITE, 0o600) catch return -E.ADDRINUSE;
        kern.close(sfd) catch {};
    }
    @memcpy(u.key[0..key.len], key);
    u.key_len = @intCast(key.len);
    @memcpy(u.path[0..path.len], path);
    u.path_len = @intCast(path.len);
    u.state = .bound;
    return 0;
}

fn unixListen(p: *Process, fd: i32, u: *USock) i64 {
    if (u.stype == SOCK_DGRAM) return -E.OPNOTSUPP;
    if (u.state == .listening) return 0;
    if (u.state != .bound) return -E.INVAL;
    const l = kern.pipe() catch return kerr();
    const key = u.key[0..u.key_len];
    // A post left by a socket on a file whose identity was reused.
    srvRemove(key);
    var r = srvPost(key, l[1]);
    kern.close(l[1]) catch {};
    if (r < 0) {
        kern.close(l[0]) catch {};
        return r;
    }
    u.state = .listening;
    r = unixSwap(p, fd, l[0]);
    if (r < 0) srvRemove(key);
    return r;
}

fn unixConnect(p: *Process, fd: i32, u: *USock, va: u64, len: u64) Err!i64 {
    if (u.state == .connected) return -E.ISCONN;
    if (u.state == .listening) return -E.INVAL;
    var pb: [108]u8 = undefined;
    const path = switch (try readUnixPath(p, va, len, &pb)) {
        .path => |x| x,
        .err => |e| return e,
    };
    var kb: [48]u8 = undefined;
    const key = switch (unixKey(path, &kb, false)) {
        .key => |k| k,
        .err => |e| return e,
    };
    var sb: [64]u8 = undefined;
    const lf = kern.open(std.fmt.bufPrintSentinel(&sb, "#s/{s}", .{key}, 0) catch return -E.NAMETOOLONG, kern.OWRITE) catch return -E.CONNREFUSED;
    defer kern.close(lf) catch {};
    const c = kern.pipe() catch return kerr();
    var nb: [32]u8 = undefined;
    const name = std.fmt.bufPrint(&nb, "lxc.{d}.{d}", .{ p.tgid(), unix_conns.fetchAdd(1, .monotonic) }) catch unreachable;
    const r = srvPost(name, c[1]);
    kern.close(c[1]) catch {};
    if (r < 0) {
        kern.close(c[0]) catch {};
        return r;
    }
    // Connects from several threads or processes write to one pipe, and
    // a read may join writes, so each name goes as one fixed-size record.
    var rec: [unix_rec]u8 = @splat(0);
    @memcpy(rec[0..name.len], name);
    _ = kern.pwrite(lf, &rec, -1) catch {
        srvRemove(name);
        kern.close(c[0]) catch {};
        return -E.CONNREFUSED;
    };
    @memcpy(u.peer[0..path.len], path);
    u.peer_len = @intCast(path.len);
    u.state = .connected;
    return unixSwap(p, fd, c[0]);
}

fn unixAccept(p: *Process, fd: i32, u: *USock, addr: u64, lenp: u64, flags: u32) Err!i64 {
    if (u.state != .listening) return -E.INVAL;
    if (flagsOf(p, fd).nonblock) {
        const r = kc.fdReady(fd, kc.POLLIN) orelse return -E.BADF;
        if (r & kc.POLLIN == 0) return -E.AGAIN;
    } else {
        const w = waitReady(fd, kc.POLLIN);
        if (w < 0) return w;
    }
    var nb: [unix_rec]u8 = undefined;
    var n: usize = 0;
    while (n < nb.len) {
        const m = kern.pread(@intCast(fd), nb[n..], -1) catch return kerr();
        if (m == 0) return -E.CONNABORTED;
        n += m;
    }
    const name = nb[0 .. std.mem.indexOfScalar(u8, &nb, 0) orelse nb.len];
    var sb: [80]u8 = undefined;
    const nfd = kern.open(std.fmt.bufPrintSentinel(&sb, "#s/{s}", .{name}, 0) catch return -E.IO, kern.ORDWR | if (flags & SOCK_CLOEXEC != 0) @as(c_int, OCEXEC) else 0) catch return -E.CONNABORTED;
    srvRemove(name);
    var nu: USock = .{ .stype = u.stype, .state = .connected };
    @memcpy(nu.path[0..u.path_len], u.path[0..u.path_len]);
    nu.path_len = u.path_len;
    const r = unixPut(p, nfd, nu);
    if (r < 0) {
        kern.close(nfd) catch {};
        return r;
    }
    if (flags & SOCK_NONBLOCK != 0) setFlags(p, nfd, .{ .nonblock = true });
    // The connecting socket is unnamed.
    if (addr != 0) try writeUnixAddr(p, addr, lenp, "");
    return nfd;
}

/// Writes a sockaddr_un, truncated to *lenp, and its length to *lenp.
fn writeUnixAddr(p: *Process, va: u64, lenp: u64, path: []const u8) Err!void {
    if (va == 0 or lenp == 0) return;
    var lb: [4]u8 = undefined;
    try p.readMem(lenp, &lb);
    const have = std.mem.readInt(u32, &lb, .little);
    var b: [110]u8 = @splat(0);
    std.mem.writeInt(u16, b[0..2], AF_UNIX, .little);
    @memcpy(b[2..][0..path.len], path);
    // A named path's length counts its NUL; an abstract one's doesn't.
    const n: u32 = @intCast(2 + path.len + @intFromBool(path.len > 0 and path[0] != 0));
    try p.writeMem(va, b[0..@min(n, have)]);
    std.mem.writeInt(u32, &lb, n, .little);
    try p.writeMem(lenp, &lb);
}

fn unixGetsockopt(p: *Process, u: *USock, fd: i32, level: u32, name: u32, va: u64, lenp: u64) Err!i64 {
    const SO_PEERCRED = 17;
    var b: [12]u8 = @splat(0);
    var n: u32 = 4;
    if (level == SOL_SOCKET and name == SO_PEERCRED) {
        // The peer is in this machine; its ids aren't known, so the
        // caller's stand in, as for a peer of the same user.
        std.mem.writeInt(u32, b[4..8], p.cred.uid[1], .little);
        std.mem.writeInt(u32, b[8..12], p.cred.gid[1], .little);
        n = 12;
    } else {
        const v: i32 = if (level != SOL_SOCKET) 0 else switch (name) {
            SO_TYPE => u.stype,
            SO_DOMAIN => AF_UNIX,
            SO_ACCEPTCONN => @intFromBool(u.state == .listening),
            SO_SNDBUF, SO_RCVBUF => 212992,
            SO_PASSCRED => @intFromBool(if (scmReadKey(fd)) |key| passcredHas(key) else false),
            else => 0,
        };
        std.mem.writeInt(i32, b[0..4], v, .little);
    }
    var lb: [4]u8 = undefined;
    try p.readMem(lenp, &lb);
    const have = std.mem.readInt(u32, &lb, .little);
    try p.writeMem(va, b[0..@min(n, have)]);
    std.mem.writeInt(u32, &lb, n, .little);
    try p.writeMem(lenp, &lb);
    return 0;
}

/// fd is closing: a listening socket's last fd takes its post away, so a
/// connect is refused rather than writing to a pipe no one reads, and
/// an abstract name is freed.
fn unixClosed(p: *Process, fd: i32) void {
    const info = kc.fdInfo(fd) catch return;
    if (info.dc != '|') return;
    var key: [48]u8 = undefined;
    var key_len: usize = 0;
    {
        p.g.lockSpin();
        defer p.g.lock.unlock();
        const u = p.g.usocks.get(info.qpath) orelse return;
        if (kc.fdChan(fd)) |ch| if (ch.refs > 1) return;
        if (u.state == .listening or (u.state == .bound and u.path_len > 0 and u.path[0] == 0)) {
            @memcpy(key[0..u.key_len], u.key[0..u.key_len]);
            key_len = u.key_len;
        }
        _ = p.g.usocks.remove(info.qpath);
        p.gpa.destroy(u);
    }
    if (key_len > 0) srvRemove(key[0..key_len]);
    // fds passed to this end that it never read are closed with it.
    if (scm_live.load(.monotonic) > 0) scmDropKey(scmKey(info.qpath, false));
    if (passcred_live.load(.monotonic) > 0) passcredSet(scmKey(info.qpath, false), false);
    if (nlq_live.load(.monotonic) > 0) nlqDrop(scmKey(info.qpath, false));
}

// Readiness.

/// The signal mask ppoll, pselect6, and epoll_pwait wait under, as
/// rt_sigsuspend's: in place of the thread's for the wait, with the old
/// one in suspend_mask. A signal it lets through, pending before the
/// call or arriving during it, ends the wait with EINTR and is delivered
/// under it, and the old mask comes back when its handler returns (or at
/// once, for an ignored one); any other return puts the old mask back
/// itself. Putting it back before returning EINTR left the signal
/// blocked and pending, so each later wait slept through it: GNU make
/// -j waits for SIGCHLD this way, and hung.
const WaitMask = struct {
    on: bool = false,
    intr_: bool = false,

    /// Puts `mask` in place; true if a signal is already deliverable,
    /// for the caller to return EINTR.
    fn set(w: *WaitMask, p: *Process, mask: u64) bool {
        p.sig.suspend_mask = p.sig.mask;
        p.sig.mask = mask & ~sig.unblockable;
        w.on = true;
        if (!p.sig.deliverable()) return false;
        w.intr_ = true;
        return true;
    }

    fn intr(w: *WaitMask) i64 {
        w.intr_ = true;
        return -E.INTR;
    }

    fn end(w: *WaitMask, p: *Process) void {
        if (!w.on or w.intr_) return;
        if (p.sig.suspend_mask) |m| p.sig.mask = m;
        p.sig.suspend_mask = null;
    }
};

fn pollCall(p: *Process, s: Sys, c: Call) Err!i64 {
    const fds = c.a[0];
    if (c.a[1] > 4096) return -E.INVAL;
    const n: usize = @intCast(c.a[1]);
    var ms: i64 = -1;
    if (s == .poll) {
        const t = c.int(2);
        if (t >= 0) ms = t;
    } else if (c.a[2] != 0) {
        const ns = try readTimespec(p, c.a[2]);
        if (ns < 0) return -E.INVAL;
        ms = @divTrunc(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
    }
    const pf = p.gpa.alloc(kc.PollFd, @max(n, 1)) catch return -E.NOMEM;
    defer p.gpa.free(pf);
    try p.readMem(fds, std.mem.sliceAsBytes(pf[0..n]));
    var wm: WaitMask = .{};
    if (s == .ppoll and c.a[3] != 0) if (wm.set(p, try p.readU64(c.a[3]))) return -E.INTR;
    defer wm.end(p);
    const r = kc.poll(pf[0..n], ms, null) catch return wm.intr();
    try p.writeMem(fds, std.mem.sliceAsBytes(pf[0..n]));
    return @intCast(r);
}

fn selectCall(p: *Process, s: Sys, c: Call) Err!i64 {
    const nfds: usize = @intCast(@min(c.uint(0), 1024));
    var ms: i64 = -1;
    if (c.a[4] != 0) {
        if (s == .select) {
            const sec = try p.readLong(c.a[4]);
            const usec = try p.readLong(c.a[4] + p.longSize());
            if (sec < 0 or usec < 0) return -E.INVAL;
            ms = sec * 1000 + @divTrunc(usec + 999, 1000);
        } else {
            const ns = try readTimespec(p, c.a[4]);
            if (ns < 0) return -E.INVAL;
            ms = @divTrunc(ns + std.time.ns_per_ms - 1, std.time.ns_per_ms);
        }
    }
    const words = (nfds + 63) / 64;
    var sets: [3][16]u64 = @splat(@splat(0));
    for (0..3) |k| {
        if (c.a[1 + k] == 0) continue;
        for (0..words) |w| sets[k][w] = try p.readU64(c.a[1 + k] + 8 * w);
    }
    var pf: [1024]kc.PollFd = undefined;
    var n: usize = 0;
    for (0..nfds) |fd| {
        const w = fd / 64;
        const bit = @as(u64, 1) << @intCast(fd % 64);
        var ev: i16 = 0;
        if (sets[0][w] & bit != 0) ev |= kc.POLLIN;
        if (sets[1][w] & bit != 0) ev |= kc.POLLOUT;
        if (sets[2][w] & bit != 0) ev |= kc.POLLPRI;
        if (ev == 0) continue;
        pf[n] = .{ .fd = @intCast(fd), .events = ev, .revents = 0 };
        n += 1;
    }
    var wm: WaitMask = .{};
    if (s == .pselect6 and c.a[5] != 0) {
        // {const sigset_t *ss; size_t ss_len}
        const sigset = try p.readPtr(c.a[5]);
        if (sigset != 0) if (wm.set(p, try p.readU64(sigset))) return -E.INTR;
    }
    defer wm.end(p);
    _ = kc.poll(pf[0..n], ms, null) catch return wm.intr();
    var out: [3][16]u64 = @splat(@splat(0));
    var ready: i64 = 0;
    for (pf[0..n]) |f| {
        if (f.revents & kc.POLLNVAL != 0) return -E.BADF;
        const fd: usize = @intCast(f.fd);
        const w = fd / 64;
        const bit = @as(u64, 1) << @intCast(fd % 64);
        if (f.events & kc.POLLIN != 0 and f.revents & (kc.POLLIN | kc.POLLHUP | kc.POLLERR) != 0) {
            out[0][w] |= bit;
            ready += 1;
        }
        if (f.events & kc.POLLOUT != 0 and f.revents & (kc.POLLOUT | kc.POLLERR) != 0) {
            out[1][w] |= bit;
            ready += 1;
        }
    }
    for (0..3) |k| {
        if (c.a[1 + k] == 0) continue;
        for (0..words) |w| try p.writeU64(c.a[1 + k] + 8 * w, out[k][w]);
    }
    if (s == .select and c.a[4] != 0) {
        // Linux updates the timeout; a program that loops on it sees time pass.
    }
    return ready;
}

// eventfd and epoll, on #ε instances (src/kern/dev/eventfd.zig).

const EFD_SEMAPHORE = 1;
const ev_dc: u21 = 0x3b5; // 'ε'

fn eventfd(p: *Process, initval: u32, flags: u32) Err!i64 {
    const path: [:0]const u8 = if (flags & EFD_SEMAPHORE != 0) "#\u{3b5}/eventsem" else "#\u{3b5}/eventfd";
    const fd = kern.open(path, kern.ORDWR | if (flags & O_CLOEXEC != 0) @as(c_int, OCEXEC) else 0) catch return kerr();
    if (initval != 0) {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, initval, .little);
        _ = kern.pwrite(fd, &b, -1) catch {};
    }
    if (flags & O_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
    return fd;
}

// timerfd: a #ε timerfd instance, which keeps the timer in its host's
// monotonic clock, ns from now (src/kern/dev/eventfd.zig); a time on a
// clock here is made ns from now by that clock's reading.

const TFD_TIMER_ABSTIME = 1;
/// The offset a timerfd's read gives its timer at (eventfd.zig's
/// timer_state).
const timerfd_state: i64 = 1 << 62;
const TFD_TIMER_CANCEL_ON_SET = 2;

fn timerfdCreate(p: *Process, clock: u32, flags: u32) Err!i64 {
    switch (clock) {
        0, 1, 7, 8, 9 => {}, // REALTIME, MONOTONIC, BOOTTIME, and their _ALARMs
        else => return -E.INVAL,
    }
    if (flags & ~@as(u32, O_CLOEXEC | O_NONBLOCK) != 0) return -E.INVAL;
    const fd = kern.open("#\u{3b5}/timerfd", kern.ORDWR | if (flags & O_CLOEXEC != 0) @as(c_int, OCEXEC) else 0) catch return kerr();
    var b: [24]u8 = @splat(0);
    std.mem.writeInt(u64, b[16..24], clock, .little);
    _ = kern.pwrite(fd, &b, -1) catch {
        kern.close(fd) catch {};
        return kerr();
    };
    if (flags & O_NONBLOCK != 0) setFlags(p, fd, .{ .nonblock = true });
    return fd;
}

/// The timer of timerfd fd: ns left (0: disarmed), interval, and clock.
fn timerfdState(fd: i32) ?[3]u64 {
    const info = kc.fdInfo(fd) catch return null;
    if (info.dc != ev_dc) return null;
    var b: [24]u8 = undefined;
    const n = kern.pread(@intCast(fd), &b, timerfd_state) catch return null;
    if (n != 24) return null;
    return .{ std.mem.readInt(u64, b[0..8], .little), std.mem.readInt(u64, b[8..16], .little), std.mem.readInt(u64, b[16..24], .little) };
}

/// An itimerspec: the interval, then the value.
fn writeItimerspec(p: *Process, va: u64, left: u64, interval: u64) Err!void {
    const ts: u64 = if (p.is32() and p.time32) 8 else 16;
    try writeTimespec(p, va, @intCast(interval));
    try writeTimespec(p, va + ts, @intCast(left));
}

fn timerfdGettime(p: *Process, fd: i32, va: u64) Err!i64 {
    if (fd < 0) return -E.BADF;
    const st = timerfdState(fd) orelse return if (kc.fdInfo(fd)) |_| -E.INVAL else |_| -E.BADF;
    try writeItimerspec(p, va, st[0], st[1]);
    return 0;
}

fn timerfdSettime(p: *Process, fd: i32, flags: u32, new_va: u64, old_va: u64) Err!i64 {
    if (fd < 0) return -E.BADF;
    if (flags & ~@as(u32, TFD_TIMER_ABSTIME | TFD_TIMER_CANCEL_ON_SET) != 0) return -E.INVAL;
    const st = timerfdState(fd) orelse return if (kc.fdInfo(fd)) |_| -E.INVAL else |_| -E.BADF;
    const ts: u64 = if (p.is32() and p.time32) 8 else 16;
    const interval = try readTimespec(p, new_va);
    var value = try readTimespec(p, new_va + ts);
    if (interval < 0 or value < 0) return -E.INVAL;
    if (value != 0 and flags & TFD_TIMER_ABSTIME != 0) {
        // A time already past expires at once, as Linux's does.
        value = @max(value - (clockNs(@intCast(st[2])) orelse 0), 1);
    }
    if (old_va != 0) try writeItimerspec(p, old_va, st[0], st[1]);
    var b: [24]u8 = undefined;
    std.mem.writeInt(u64, b[0..8], @intCast(value), .little);
    std.mem.writeInt(u64, b[8..16], @intCast(interval), .little);
    std.mem.writeInt(u64, b[16..24], st[2], .little);
    _ = kern.pwrite(@intCast(fd), &b, -1) catch return kerr();
    return 0;
}

// signalfd: an eventfd counter, nonzero while a signal the fd's mask
// names is pending, which the process model posts to (`signalPosted`)
// as a note it can't deliver comes in; reads take the signals.

pub const SigFd = struct {
    fd: i32,
    mask: u64,
    /// The counter is nonzero.
    armed: bool = false,
};

fn sigfdOf(p: *Process, qpath: u64) ?SigFd {
    p.g.lockSpin();
    defer p.g.lock.unlock();
    return p.g.sigfds.get(qpath);
}

fn signalfd(p: *Process, fd: i32, mask_va: u64, size: u64, flags: u32) Err!i64 {
    if (size != 8) return -E.INVAL;
    const mask = (try p.readU64(mask_va)) & ~sig.unblockable;
    if (fd != -1) {
        const info = kc.fdInfo(fd) catch return -E.BADF;
        p.g.lockSpin();
        defer p.g.lock.unlock();
        const e = p.g.sigfds.getPtr(info.qpath) orelse return -E.INVAL;
        if (info.dc != ev_dc) return -E.INVAL;
        e.mask = mask;
        e.fd = fd;
        return fd;
    }
    const nfd = kern.open("#\u{3b5}/eventfd", kern.ORDWR | if (flags & O_CLOEXEC != 0) @as(c_int, OCEXEC) else 0) catch return kerr();
    if (flags & O_NONBLOCK != 0) setFlags(p, nfd, .{ .nonblock = true });
    const info = kc.fdInfo(nfd) catch return -E.BADF;
    {
        p.g.lockSpin();
        defer p.g.lock.unlock();
        p.g.sigfds.put(p.gpa, info.qpath, .{ .fd = nfd, .mask = mask }) catch {
            kern.close(nfd) catch {};
            return -E.NOMEM;
        };
    }
    signalPosted(p);
    return nfd;
}

/// After signals were posted: a signalfd whose mask names a pending one
/// is made readable.
pub fn signalPosted(p: *Process) void {
    if (p.sig.pending == 0) return;
    p.g.lockSpin();
    defer p.g.lock.unlock();
    var it = p.g.sigfds.iterator();
    while (it.next()) |e| {
        const sf = e.value_ptr;
        if (sf.armed or p.sig.pending & sf.mask == 0) continue;
        const info = kc.fdInfo(sf.fd) catch continue;
        if (info.dc != ev_dc or info.qpath != e.key_ptr.*) continue;
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, 1, .little);
        _ = kern.pwrite(@intCast(sf.fd), &b, -1) catch continue;
        sf.armed = true;
    }
}

fn sigfdRead(p: *Process, fd: i32, qpath: u64, buf: u64, len: u64) Err!i64 {
    if (len < 128) return -E.INVAL;
    while (true) {
        const sf = sigfdOf(p, qpath) orelse return -E.BADF;
        var got: u64 = 0;
        while (got + 128 <= len) {
            const signo = p.sig.takeFrom(sf.mask) orelse break;
            const in = p.sig.info[signo];
            var b: [128]u8 = @splat(0);
            std.mem.writeInt(u32, b[0..4], signo, .little);
            std.mem.writeInt(i32, b[8..12], in.code, .little);
            std.mem.writeInt(u32, b[12..16], in.pid, .little);
            std.mem.writeInt(i32, b[48..52], in.status, .little);
            std.mem.writeInt(u64, b[72..80], in.addr, .little);
            try p.writeMem(buf + got, &b);
            got += 128;
        }
        // Empty the counter once nothing the mask names is pending.
        if (p.sig.pending & sf.mask == 0) {
            p.g.lockSpin();
            const e = p.g.sigfds.getPtr(qpath);
            const armed = if (e) |x| x.armed else false;
            if (e) |x| x.armed = false;
            p.g.lock.unlock();
            if (armed) {
                var b: [8]u8 = undefined;
                _ = kern.pread(@intCast(fd), &b, -1) catch {};
            }
        }
        if (got > 0) return @intCast(got);
        if (flagsOf(p, fd).nonblock) return -E.AGAIN;
        // A note ends the wait; the process model posts it and the read
        // runs again.
        const w = waitReady(fd, kc.POLLIN);
        if (w < 0) return w;
    }
}

const EPOLLIN = 1;
const EPOLLOUT = 4;
const EPOLLERR = 8;
const EPOLLHUP = 0x10;
const EPOLLRDHUP = 0x2000;
const EPOLLEXCLUSIVE = 1 << 28;
const EPOLLWAKEUP = 1 << 29;
const EPOLLONESHOT = 1 << 30;
const EPOLLET = 1 << 31;

pub const EpEntry = struct {
    fd: i32,
    events: u32,
    data: u64,
    /// The generation of the fd's object at the last report
    /// (kc.fdGen), for EPOLLET.
    last_gen: u64 = std.math.maxInt(u64),
    /// The events that held when it was last looked at, for EPOLLET.
    last_rev: u32 = 0,
    /// Reported once under EPOLLONESHOT; rearmed by EPOLL_CTL_MOD.
    disarmed: bool = false,
};

pub const Epoll = struct {
    entries: std.ArrayList(EpEntry) = .empty,
};

fn epollOf(p: *Process, epfd: i32) ?*Epoll {
    const info = kc.fdInfo(epfd) catch return null;
    if (info.dc != ev_dc) return null;
    p.g.lockSpin();
    defer p.g.lock.unlock();
    if (p.g.epolls.get(info.qpath)) |ep| return ep;
    const ep = p.gpa.create(Epoll) catch return null;
    ep.* = .{};
    p.g.epolls.put(p.gpa, info.qpath, ep) catch {
        p.gpa.destroy(ep);
        return null;
    };
    return ep;
}

fn epollCreate(p: *Process, flags: u32) Err!i64 {
    const fd = kern.open("#\u{3b5}/epoll", kern.ORDWR | if (flags & O_CLOEXEC != 0) @as(c_int, OCEXEC) else 0) catch return kerr();
    _ = epollOf(p, fd);
    return fd;
}

fn epollCtl(p: *Process, epfd: i32, op: u32, fd: i32, ev_va: u64) Err!i64 {
    const ep = epollOf(p, epfd) orelse return if (kc.fdInfo(epfd)) |_| -E.INVAL else |_| -E.BADF;
    const info = kc.fdInfo(fd) catch return -E.BADF;
    if (fd == epfd) return -E.INVAL;
    // A file or directory in a host tree or an overlay is always ready,
    // and Linux won't watch one: EPERM, which tells Go's poller (and
    // libuv's) to do blocking I/O on it instead.
    if (op == 1 and (info.dc == 'U' or info.dc == 'O') and kc.rconvId(fd) == null) return -E.PERM;
    var events: u32 = 0;
    var data: u64 = 0;
    if (op != 2) {
        var b: [12]u8 = undefined;
        // struct epoll_event is packed on amd64 (12 bytes) and padded to 16 on arm64.
        try p.readMem(ev_va, b[0..4]);
        events = std.mem.readInt(u32, b[0..4], .little);
        data = try p.readU64(ev_va + if (p.arch != .arm64) @as(u64, 4) else 8);
    }
    p.g.lockSpin();
    defer p.g.lock.unlock();
    // A wait in another thread looks again.
    defer kc.pollWake();
    const idx: ?usize = for (ep.entries.items, 0..) |e, i| {
        if (e.fd == fd) break i;
    } else null;
    switch (op) {
        1 => { // ADD
            if (idx != null) return -E.EXIST;
            ep.entries.append(p.gpa, .{ .fd = fd, .events = events, .data = data }) catch return -E.NOMEM;
        },
        2 => { // DEL
            const i = idx orelse return -E.NOENT;
            _ = ep.entries.swapRemove(i);
        },
        3 => { // MOD
            const i = idx orelse return -E.NOENT;
            ep.entries.items[i] = .{ .fd = fd, .events = events, .data = data };
        },
        else => return -E.INVAL,
    }
    return 0;
}

fn epollWait(p: *Process, epfd: i32, events_va: u64, maxevents: i32, timeout_ms: i32, sigmask_va: u64) Err!i64 {
    const ep = epollOf(p, epfd) orelse return if (kc.fdInfo(epfd)) |_| -E.INVAL else |_| -E.BADF;
    if (maxevents <= 0) return -E.INVAL;
    var wm: WaitMask = .{};
    if (sigmask_va != 0) if (wm.set(p, try p.readU64(sigmask_va))) return -E.INTR;
    defer wm.end(p);
    const ev_size: u64 = if (p.arch != .arm64) 12 else 16;
    const deadline: ?i64 = if (timeout_ms >= 0) kern.monoNs() + @as(i64, timeout_ms) * std.time.ns_per_ms else null;
    // The entries are copied out under the group's lock, since other
    // threads change them while this waits (Go's netpoller does).
    var snap: std.ArrayList(EpEntry) = .empty;
    defer snap.deinit(p.gpa);
    var pf: std.ArrayList(kc.PollFd) = .empty;
    defer pf.deinit(p.gpa);
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(p.gpa);
    while (true) {
        // The generation before the entries are copied: an epoll_ctl in
        // another thread changes them and then moves it (pollWake), so a
        // change this copy missed ends the wait below. Taken after the
        // copy, as the poll's own was, it could already count an
        // EPOLL_CTL_MOD that rearmed a oneshot entry the copy still had
        // disarmed, and the wait slept through it: Erlang's poll thread,
        // whose schedulers rearm each socket after a read, stopped
        // seeing a TLS download's data, and Mix timed out.
        const gen0 = kc.pollGen();
        {
            p.g.lockSpin();
            defer p.g.lock.unlock();
            // Drop entries whose fd was closed, as Linux does when the
            // last reference to the file goes.
            var i: usize = 0;
            while (i < ep.entries.items.len) {
                if (kc.fdInfo(ep.entries.items[i].fd)) |_| i += 1 else |_| _ = ep.entries.swapRemove(i);
            }
            snap.clearRetainingCapacity();
            snap.appendSlice(p.gpa, ep.entries.items) catch return -E.NOMEM;
        }
        const n = snap.items.len;
        pf.resize(p.gpa, @max(n, 1)) catch return -E.NOMEM;
        for (snap.items, 0..) |e, k| pf.items[k] = .{
            .fd = if (e.disarmed) -1 else e.fd,
            .events = @bitCast(@as(u16, @truncate(e.events & (EPOLLIN | EPOLLOUT | EPOLLRDHUP | 2)))),
            .revents = 0,
        };
        var gen: u64 = 0;
        // Ask without waiting first: an edge-triggered entry whose state
        // hasn't changed since it was reported isn't ready, so the wait
        // below must be for the next wake, not for readiness alone.
        _ = kc.poll(pf.items[0..n], 0, &gen) catch return wm.intr();
        gen = gen0;
        var out: usize = 0;
        out_buf.clearRetainingCapacity();
        {
            p.g.lockSpin();
            defer p.g.lock.unlock();
            for (snap.items, 0..) |s, k| {
                const rev: u32 = @as(u16, @bitCast(pf.items[k].revents));
                if (s.disarmed or (rev == 0 and s.events & EPOLLET == 0)) continue;
                // The live entry, unless another thread removed or changed it.
                const e = for (ep.entries.items) |*e| {
                    if (e.fd == s.fd and e.events == s.events and e.data == s.data) break e;
                } else continue;
                if (e.disarmed) continue;
                if (e.events & EPOLLET != 0) {
                    // An edge: a change to the fd's own object since the
                    // last report (not to anything else, which would
                    // report a socket still writable again), or an event
                    // that didn't hold when this last looked (a remote
                    // conversation's server changes it with no wake here
                    // while nothing watches it).
                    if (rev != 0 and out >= @as(usize, @intCast(maxevents))) break;
                    const fresh = rev & ~e.last_rev;
                    e.last_rev = rev;
                    if (rev == 0) continue;
                    const fg: u64 = kc.fdGen(e.fd);
                    if (e.last_gen == fg and fresh == 0) continue;
                    e.last_gen = fg;
                }
                if (out >= @as(usize, @intCast(maxevents))) break;
                var b: [16]u8 = @splat(0);
                std.mem.writeInt(u32, b[0..4], rev & (e.events | EPOLLERR | EPOLLHUP), .little);
                if (p.arch != .arm64) std.mem.writeInt(u64, b[4..12], e.data, .little) else std.mem.writeInt(u64, b[8..16], e.data, .little);
                out_buf.appendSlice(p.gpa, b[0..@intCast(ev_size)]) catch return -E.NOMEM;
                out += 1;
                if (e.events & EPOLLONESHOT != 0) e.disarmed = true;
            }
        }
        if (out > 0) {
            try p.writeMem(events_va, out_buf.items);
            return @intCast(out);
        }
        var ms: i64 = -1;
        if (deadline) |d| {
            const left = d - kern.monoNs();
            if (left <= 0) return 0;
            ms = @divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms);
        }
        // Sleep until something changes. An fd that's ready now but was
        // reported edge-triggered is only watched (kc.POLLEDGE), so it
        // doesn't end the wait at once; its next change ends it, and the
        // loop asks again. An edge-triggered fd waits only for the
        // events that aren't ready yet (a socket that can be written
        // waits to be readable).
        var waiting: usize = 0;
        for (snap.items, 0..) |e, k| {
            if (e.disarmed) continue;
            const all: u16 = @bitCast(pf.items[k].events);
            var want = all;
            // An edge-triggered entry ready now wasn't reported (it would
            // have returned), so it waits for what doesn't hold yet.
            // An error or a hangup answers whatever is asked, so one that
            // holds waits for the next change too: a pipe whose writer
            // closed, registered for IN, OUT, and RDHUP as Go's netpoller
            // does, waited for OUT, the poll found HUP at once, and the
            // loop asked again without sleeping, holding the browser
            // host's one executor until the timeout (#418).
            if (e.events & EPOLLET != 0) {
                const rev: u16 = @bitCast(pf.items[k].revents);
                want &= ~rev;
                if (rev & (kc.POLLERR | kc.POLLHUP) != 0) want = 0;
            }
            if (want == 0) want = all | kc.POLLEDGE;
            pf.items[waiting] = .{ .fd = e.fd, .events = @bitCast(want), .revents = 0 };
            waiting += 1;
        }
        if (kc.pollGen() != gen) continue;
        _ = kc.pollOnce(pf.items[0..waiting], ms, gen) catch return wm.intr();
    }
}
