//! `#G`, the GPU device (design/gpu-device.md): WebGPU over Dawn Wire, as
//! a conversation directory in the style of `/net`, bound on /dev:
//!
//!        gpu/clone      opening it makes a connection N and opens its ctl
//!        gpu/N/ctl      version REV: the client's Dawn revision, first;
//!                       instance ID GEN: h9's instance behind the client's
//!                       reserved handle, after which the connection is
//!                       ready; anything else goes to the backend in the
//!                       connection's order (below). Reads give N
//!        gpu/N/wire     Dawn Wire: a byte stream of frames each way, a
//!                       4-byte little-endian length and that many bytes
//!        gpu/N/status   the connection's state, backend, revision,
//!                       adapter, and the machine's GPU memory
//!
//! The backend is src/gpu/h9gpu.h's: the Dawn server under -Dgpu=dawn, or
//! src/gpu/echo.c, which hands every frame back.
//!
//! A kproc per connection makes every call into the backend, so one
//! connection's slow pipeline compile never holds up another's, and a
//! guest never waits in Dawn on an executor. A write to wire appends to
//! the connection's input queue and returns once its bytes are queued;
//! the kproc takes whole frames off it, in order, and hands each to the
//! backend. Return frames go to the output queue, which reads of wire
//! drain as bytes, since h9 hands a long read to a device in pieces.
//! Both queues are bounded: a writer sleeps while the input queue is
//! full (a note interrupts it), and the kproc takes no frame while the
//! output queue is full, so a guest that never reads can't grow h9's
//! memory.
//!
//! The connection's ordered stream: a ctl command #G doesn't know itself
//! is queued for the kproc behind every byte written to wire before it,
//! and the writer waits for its answer. gpu-screen's ring, slot, and
//! present, and gpu-sharing's export and import, come this way, so what
//! they act on has been handed to the backend first.
//!
//! GPU memory is counted per machine: the backend charges each object it
//! makes before making it, and the charge fails once the machine's
//! connections hold its plan's `gpu memory=`.

const std = @import("std");
const port = @import("../port.zig");
const sync = @import("../sync.zig");
const tsleep = @import("../tsleep.zig");
const dev = @import("../dev.zig");
const chan = @import("../chan.zig");
const sysfile = @import("../sysfile.zig");
const c = port.c;
const up = port.up;
const hup = port.hup;
const Error = port.Error;

const Chan = c.Chan;
const Dir = c.Dir;
const Dirtab = c.Dirtab;
const Walkqid = c.Walkqid;
const Qid = c.Qid;
const Proc = c.Proc;

// src/kern/proc.zig
extern fn h9_kprocdetach() void;

/// The calling process's plan's `gpu` line (src/kern.zig): 0 with it
/// filled in, or -1 when the plan has none. A process with no plan (h9's
/// own) gets the defaults.
pub const GpuPlan = extern struct {
    low_power: c_int = 0,
    adapter_full: c_int = 0,
    memory: u64 = 0,
    /// The machine has a screen (--gfx), for scanout.
    gfx: c_int = 0,
};
extern fn h9_plan_gpu(out: *GpuPlan) c_int;

// src/gpu/h9gpu.h
const be = struct {
    const Conn = opaque {};
    const Config = extern struct { low_power: c_int };
    const ConnConfig = extern struct {
        adapter_full: c_int,
        out: *const fn (?*anyopaque, [*]const u8, usize) callconv(.c) void,
        charge: *const fn (?*anyopaque, i64) callconv(.c) c_int,
        event: ?*const fn (?*anyopaque, [*:0]const u8) callconv(.c) void,
        ctx: ?*anyopaque,
        machine: ?*const anyopaque,
        wake: ?*const fn (?*anyopaque) callconv(.c) void,
    };
    const EUNKNOWN = -2;
    const FRAME_MAX: u32 = 16 << 20;
    extern fn h9gpu_init(cfg: *const Config, err: [*]u8, nerr: usize) c_int;
    extern fn h9gpu_revision() [*:0]const u8;
    extern fn h9gpu_backend() [*:0]const u8;
    extern fn h9gpu_conn_new(cfg: *const ConnConfig, err: [*]u8, nerr: usize) ?*Conn;
    extern fn h9gpu_conn_inject(cn: *Conn, id: u32, gen: u32, err: [*]u8, nerr: usize) c_int;
    extern fn h9gpu_conn_handle(cn: *Conn, f: [*]const u8, len: usize, err: [*]u8, nerr: usize) c_int;
    extern fn h9gpu_conn_ctl(cn: *Conn, argc: c_int, argv: [*]const [*:0]const u8, err: [*]u8, nerr: usize) c_int;
    extern fn h9gpu_conn_reply(cn: *Conn, buf: [*]u8, n: usize) usize;
    extern fn h9gpu_conn_tick(cn: *Conn) c_int;
    extern fn h9gpu_conn_scanout(cn: *Conn, claim: c_int, err: [*]u8, nerr: usize) c_int;
    extern fn h9gpu_conn_adapter(cn: *Conn, buf: [*]u8, n: usize) c_int;
    extern fn h9gpu_conn_lost(cn: *Conn) ?[*:0]const u8;
    extern fn h9gpu_conn_free(cn: *Conn) void;
};

const Gpudc = 'G';
const Maxconv = 128;
/// The input queue's bound: a writer sleeps once this much is waiting,
/// unless the kproc needs more of a frame to take it.
const Inmax = 4 << 20;
/// The output queue's: the kproc takes no frame while this much is.
const Outmax = 4 << 20;
/// How often the kproc ticks the backend while it has work outstanding:
/// every Tickmin ns at first after a frame, which is when a guest is most
/// likely waiting on what it sent (a queue's work done, a buffer mapped),
/// then twice as long each tick nothing changes, up to Tickmax. With a
/// fixed 2 ms tick, work the GPU finished just after a tick waited the
/// rest of it to be seen, and a guest that waits on its queue every token
/// (llama.cpp) waited that long each time.
const Tickmin: u64 = 50 * std.time.ns_per_us;
const Tickmax: u64 = 2 * std.time.ns_per_ms;
/// The default cap on a machine's GPU memory, when its plan names none
/// and the backend reports no adapter memory.
pub const default_memory: u64 = 1 << 30;
/// Event lines kept for a reader (gpu-screen's scanout events).
const Evmax = 64 * 1024;

const Qtopdir = 1;
const Qgpudir = 2;
const Qclone = 3;
const Qconvdir = 4;
const Qctl = 5;
const Qwire = 6;
const Qstatus = 7;
const Qscanout = 8;

fn TYPE(q: Qid) u32 {
    return @as(u32, @truncate(q.path)) & 0x1f;
}
fn CONV(q: Qid) c_int {
    return @bitCast((@as(u32, @truncate(q.path)) >> 5) -% 1);
}
fn QID(n: c_int, t: u32) u32 {
    return ((@as(u32, @bitCast(n)) +% 1) << 5) | t;
}

/// A byte queue: a buffer with its data at [head, head+len).
const Buf = struct {
    p: []u8 = &.{},
    head: usize = 0,
    len: usize = 0,

    fn data(b: *const Buf) []u8 {
        return b.p[b.head..][0..b.len];
    }

    fn append(b: *Buf, bytes: []const u8) Error!void {
        if (b.head + b.len + bytes.len > b.p.len) {
            if (b.len + bytes.len <= b.p.len) {
                std.mem.copyForwards(u8, b.p[0..b.len], b.p[b.head..][0..b.len]);
                b.head = 0;
            } else {
                const n = @max(b.len + bytes.len, b.p.len * 2, 64 * 1024);
                const np = std.heap.c_allocator.alloc(u8, n) catch return port.kerror(&port.Enomem);
                @memcpy(np[0..b.len], b.p[b.head..][0..b.len]);
                if (b.p.len > 0) std.heap.c_allocator.free(b.p);
                b.p = np;
                b.head = 0;
            }
        }
        @memcpy(b.p[b.head + b.len ..][0..bytes.len], bytes);
        b.len += bytes.len;
    }

    fn consume(b: *Buf, n: usize) void {
        b.head += n;
        b.len -= n;
        if (b.len == 0) b.head = 0;
    }

    fn free(b: *Buf) void {
        if (b.p.len > 0) std.heap.c_allocator.free(b.p);
        b.* = .{};
    }

    /// The length of the frame at the head, if its prefix is there.
    fn frameLen(b: *const Buf) ?u32 {
        if (b.len < 4) return null;
        return std.mem.readInt(u32, b.data()[0..4], .little);
    }

    /// Whether a whole frame is at the head.
    fn wholeFrame(b: *const Buf) bool {
        const n = b.frameLen() orelse return false;
        return b.len >= 4 + @as(usize, n);
    }
};

/// A ctl command queued for the kproc, in the connection's order.
const Item = struct {
    /// Run once the kproc has taken this many bytes of wire.
    at: u64,
    kind: enum { instance, backend, claim },
    id: u32 = 0,
    gen: u32 = 0,
    argc: c_int = 0,
    argv: [16][*:0]const u8 = undefined,
    text: [256]u8 = undefined,
    done: bool = false,
    /// The writer was interrupted: the kproc frees it.
    abandoned: bool = false,
    rc: c_int = 0,
    err: [port.ERRMAX]u8 = @splat(0),
    /// A backend command's reply, for the next read of ctl (gpu-sharing's
    /// export token).
    reply: [96]u8 = undefined,
    replylen: usize = 0,
};

const State = enum { new, ready, lost };

const Conv = struct {
    lk: c.Lock,
    inuse: bool,
    mach: ?*anyopaque,
    opens: c_int, // opens of ctl and wire; under lk
    refs: c_int, // opens, and the kproc; under lk
    closing: bool, // under lk
    kp: ?*Proc, // under lk
    kpgone: bool, // under lk

    // The plan's gpu line, as the clone found it.
    limit: u64,
    adapter_full: bool,
    /// The machine has a screen to scan out to.
    gfx: bool,
    /// Bytes this connection's objects hold; under convlk.
    used: u64,

    // Under ql: the queues, the state, and the pending item.
    ql: c.QLock,
    state: State,
    versioned: bool,
    err: [port.ERRMAX]u8,
    in: Buf,
    out: Buf,
    ev: Buf,
    in_total: u64, // bytes ever written to wire
    in_taken: u64, // bytes the kproc has taken, in whole frames
    /// in.wholeFrame(), kept for the Rendez conditions, which can't take
    /// ql to look at the queue.
    in_whole: bool,
    pending: ?*Item,
    ticking: bool, // the backend has work outstanding
    poked: bool = false, // the backend's frames are ready from another thread (wakecb)
    /// Scanout (gpu-screen): N/scanout is open, the backend holds the
    /// screen, and the open has been closed, for the kproc to let go.
    scanopen: bool,
    claimed: bool,
    unclaim: bool,
    adapter: [128]u8,
    /// The last backend command's reply, which the next read of ctl
    /// returns once; under lk. A ctl write clears it.
    reply: [96]u8,
    replylen: usize,

    wl: c.QLock, // a writer of wire has its turn
    rl: c.QLock, // a reader of wire
    cl: c.QLock, // a ctl command waiting on the kproc
    el: c.QLock, // a reader of events
    kr: c.Rendez, // the kproc, waiting for work
    wr: c.Rendez, // the writer, waiting for room
    rr: c.Rendez, // the reader, waiting for bytes
    cr: c.Rendez, // the ctl writer, waiting for its answer
    er: c.Rendez, // the event reader

    cn: ?*be.Conn, // the backend's connection; the kproc's
};

var convlk: c.Lock = std.mem.zeroes(c.Lock);
var convs: [Maxconv]Conv = std.mem.zeroes([Maxconv]Conv);

/// The backend, set up by the first clone.
/// A host mutex, not a QLock: Machine.init calls in from a thread that
/// isn't a Proc.
var initlk: std.atomic.Mutex = .unlocked;
var inited: enum(u8) { no, ok, failed } = .no;
var initerr: [port.ERRMAX]u8 = @splat(0);

fn strecpy(dst: []u8, src: [*:0]const u8) void {
    const s = std.mem.sliceTo(src, 0);
    const n = @min(s.len, dst.len - 1);
    @memcpy(dst[0..n], s[0..n]);
    dst[n] = 0;
}

fn strz(b: []const u8) [*:0]const u8 {
    return @ptrCast(b.ptr);
}

fn bprint(buf: []u8, comptime fmt: []const u8, args: anytype) [:0]const u8 {
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    w.print(fmt, args) catch {};
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

/// Sets up the backend once per process, as the first clone's plan asks
/// (`low-power`). Machine.init calls it too, through h9_gpu_init, so
/// --gpu fails before the guest runs when the backend can't start.
pub fn backendInit(low_power: bool, err: []u8) bool {
    while (!initlk.tryLock()) std.atomic.spinLoopHint();
    defer initlk.unlock();
    if (inited == .no) {
        const cfg: be.Config = .{ .low_power = @intFromBool(low_power) };
        inited = if (be.h9gpu_init(&cfg, &initerr, initerr.len) == 0) .ok else .failed;
    }
    if (inited == .failed) strecpy(err, strz(&initerr));
    return inited == .ok;
}

fn upmach() Error!*anyopaque {
    const m: ?*anyopaque = @ptrCast(hup().mach);
    return m orelse port.kerror("not an h9 process");
}

fn lookup(n: c_int) ?*Conv {
    if (n < 0 or n >= Maxconv)
        return null;
    const cv = &convs[@intCast(n)];
    if (!cv.inuse or cv.mach == null or cv.mach != @as(?*anyopaque, @ptrCast(hup().mach)))
        return null;
    return cv;
}

fn convno(cv: *Conv) c_int {
    return @intCast(cv - &convs[0]);
}

fn newconv(plan: GpuPlan) Error!*Conv {
    const mach = try upmach();
    c.lock(&convlk);
    defer c.unlock(&convlk);
    for (&convs) |*cv| {
        c.lock(&cv.lk);
        if (!cv.inuse and cv.refs == 0) {
            cv.inuse = true;
            cv.mach = mach;
            cv.opens = 1;
            cv.refs = 1;
            cv.closing = false;
            cv.kp = null;
            cv.kpgone = false;
            cv.limit = if (plan.memory != 0) plan.memory else default_memory;
            cv.adapter_full = plan.adapter_full != 0;
            cv.gfx = plan.gfx != 0;
            cv.scanopen = false;
            cv.claimed = false;
            cv.unclaim = false;
            cv.replylen = 0;
            cv.used = 0;
            cv.state = .new;
            cv.versioned = false;
            cv.err[0] = 0;
            cv.in = .{};
            cv.out = .{};
            cv.ev = .{};
            cv.in_total = 0;
            cv.in_taken = 0;
            cv.in_whole = false;
            cv.pending = null;
            cv.ticking = false;
            cv.poked = false;
            cv.adapter[0] = 0;
            cv.cn = null;
            c.unlock(&cv.lk);
            return cv;
        }
        c.unlock(&cv.lk);
    }
    return port.kerror("no free devices");
}

/// Drops a reference; the last frees the connection.
fn convdecref(cv: *Conv) void {
    c.lock(&cv.lk);
    cv.refs -= 1;
    if (cv.refs > 0) {
        c.unlock(&cv.lk);
        return;
    }
    cv.inuse = false;
    cv.kp = null;
    c.unlock(&cv.lk);
    sync.qlock(&cv.ql);
    cv.in.free();
    cv.out.free();
    cv.ev.free();
    sync.qunlock(&cv.ql);
}

/// Marks the connection lost with why, and wakes everyone waiting on it.
/// Under ql.
fn lose(cv: *Conv, why: [*:0]const u8) void {
    if (cv.state != .lost) {
        cv.state = .lost;
        strecpy(&cv.err, why);
    }
    wakeall(cv);
}

fn wakeall(cv: *Conv) void {
    _ = sync.wakeup(&cv.kr);
    _ = sync.wakeup(&cv.wr);
    _ = sync.wakeup(&cv.rr);
    _ = sync.wakeup(&cv.cr);
    _ = sync.wakeup(&cv.er);
}

fn vol(comptime T: type, p: *T) T {
    return @as(*volatile T, p).*;
}

// The backend's callbacks, on the kproc.

fn outcb(ctx: ?*anyopaque, f: [*]const u8, len: usize) callconv(.c) void {
    const cv: *Conv = @ptrCast(@alignCast(ctx.?));
    var hdr: [4]u8 = undefined;
    std.mem.writeInt(u32, &hdr, @intCast(len), .little);
    sync.qlock(&cv.ql);
    (blk: {
        cv.out.append(&hdr) catch |e| break :blk e;
        cv.out.append(f[0..len]) catch |e| break :blk e;
    }) catch lose(cv, "out of memory for return frames");
    sync.qunlock(&cv.ql);
    _ = sync.wakeup(&cv.rr);
}

fn chargecb(ctx: ?*anyopaque, delta: i64) callconv(.c) c_int {
    const cv: *Conv = @ptrCast(@alignCast(ctx.?));
    c.lock(&convlk);
    defer c.unlock(&convlk);
    if (delta <= 0) {
        cv.used -|= @intCast(-delta);
        return 0;
    }
    const total = machused(cv.mach);
    if (total + @as(u64, @intCast(delta)) > cv.limit)
        return -1;
    cv.used += @intCast(delta);
    return 0;
}

/// What machine mach's connections hold. Under convlk.
fn machused(mach: ?*anyopaque) u64 {
    var t: u64 = 0;
    for (&convs) |*o| if (o.refs > 0 and o.mach == mach) {
        t += o.used;
    };
    return t;
}

/// From any thread: Dawn finished work (Metal's completion, say) and its
/// return frames wait in the backend, so the kproc ticks now rather than
/// at its next timed tick.
fn wakecb(ctx: ?*anyopaque) callconv(.c) void {
    const cv: *Conv = @ptrCast(@alignCast(ctx.?));
    @atomicStore(bool, &cv.poked, true, .release);
    _ = sync.wakeup(&cv.kr);
}

fn eventcb(ctx: ?*anyopaque, line: [*:0]const u8) callconv(.c) void {
    const cv: *Conv = @ptrCast(@alignCast(ctx.?));
    const s = std.mem.sliceTo(line, 0);
    sync.qlock(&cv.ql);
    // A reader that falls behind loses the oldest lines.
    if (cv.ev.len + s.len + 1 <= Evmax) {
        cv.ev.append(s) catch {};
        cv.ev.append("\n") catch {};
    }
    sync.qunlock(&cv.ql);
    _ = sync.wakeup(&cv.er);
}

/// The calling connection's backend events, a line each, for gpu-screen's
/// scanout file. Sleeps until there are some, or the connection is lost.
pub fn readEvents(n_: c_int, va: [*]u8, n: c_int) Error!c_int {
    const cv = lookup(n_) orelse return port.kerror(&port.Ehungup);
    sync.qlock(&cv.el);
    defer sync.qunlock(&cv.el);
    try sync.sleep(&cv.er, &evready, cv);
    sync.qlock(&cv.ql);
    defer sync.qunlock(&cv.ql);
    const k = @min(cv.ev.len, @as(usize, @intCast(n)));
    @memcpy(va[0..k], cv.ev.data()[0..k]);
    cv.ev.consume(k);
    return @intCast(k);
}

fn evready(a: ?*anyopaque) callconv(.c) c_int {
    const cv: *Conv = @ptrCast(@alignCast(a.?));
    return @intFromBool(vol(usize, &cv.ev.len) > 0 or vol(State, &cv.state) == .lost or vol(bool, &cv.closing));
}

// The kproc.

/// Whether the kproc has something to do: a whole frame it may take, an
/// item whose turn has come, or the connection is ending.
fn haswork(a: ?*anyopaque) callconv(.c) c_int {
    const cv: *Conv = @ptrCast(@alignCast(a.?));
    if (vol(bool, &cv.closing)) return 1;
    if (@atomicLoad(bool, &cv.poked, .acquire)) return 1;
    if (vol(bool, &cv.unclaim)) return 1;
    if (vol(State, &cv.state) == .lost) return @intFromBool(vol(?*Item, &cv.pending) != null);
    if (vol(?*Item, &cv.pending)) |it| if (vol(u64, &cv.in_taken) >= it.at) return 1;
    // Unlocked reads of the queue: a stale answer only means another
    // turn, since every change to it wakes kr after.
    if (vol(usize, &cv.out.len) >= Outmax) return 0;
    return @intFromBool(vol(bool, &cv.in_whole));
}

fn closing(cv: *Conv) bool {
    c.lock(&cv.lk);
    defer c.unlock(&cv.lk);
    return cv.closing;
}

fn kprocmain(a: ?*anyopaque) callconv(.c) void {
    const cv: *Conv = @ptrCast(@alignCast(a.?));
    h9_kprocdetach();
    var err: [port.ERRMAX]u8 = @splat(0);
    var frame: []u8 = &.{};

    const cfg: be.ConnConfig = .{
        .adapter_full = @intFromBool(cv.adapter_full),
        .out = &outcb,
        .charge = &chargecb,
        .event = &eventcb,
        .ctx = cv,
        .machine = cv.mach,
        .wake = &wakecb,
    };
    cv.cn = be.h9gpu_conn_new(&cfg, &err, err.len);
    sync.qlock(&cv.ql);
    if (cv.cn) |cn| {
        _ = be.h9gpu_conn_adapter(cn, &cv.adapter, cv.adapter.len);
    } else lose(cv, strz(&err));
    sync.qunlock(&cv.ql);

    var tick: u64 = Tickmin;
    while (!closing(cv)) {
        const sl = if (vol(bool, &cv.ticking))
            tsleep.tsleepNs(&cv.kr, &haswork, cv, tick)
        else
            sync.sleep(&cv.kr, &haswork, cv);
        sl catch {
            up().notepending = 0;
            continue;
        };
        if (closing(cv)) break;
        @atomicStore(bool, &cv.poked, false, .release);
        // The item whose turn has come first, then one frame, so items
        // run between the frames written around them.
        sync.qlock(&cv.ql);
        const it: ?*Item = if (cv.pending) |p| (if (cv.in_taken >= p.at or cv.state == .lost) p else null) else null;
        var take: ?usize = null;
        if (it == null and cv.state != .lost and cv.out.len < Outmax and cv.in.wholeFrame()) {
            const n: usize = cv.in.frameLen().?;
            if (frame.len < n) {
                if (frame.len > 0) std.heap.c_allocator.free(frame);
                frame = std.heap.c_allocator.alloc(u8, @max(n, 64 * 1024)) catch &.{};
            }
            if (frame.len < n) {
                lose(cv, "out of memory for a frame");
            } else {
                @memcpy(frame[0..n], cv.in.data()[4..][0..n]);
                cv.in.consume(4 + n);
                cv.in_taken += 4 + n;
                cv.in_whole = cv.in.wholeFrame();
                take = n;
                _ = sync.wakeup(&cv.wr);
            }
        }
        const unclaim = cv.unclaim;
        cv.unclaim = false;
        sync.qunlock(&cv.ql);

        if (unclaim) letgo(cv);
        // Back to fast ticks after work, slower while there's none.
        tick = if (it != null or take != null) Tickmin else @min(tick * 2, Tickmax);
        if (it) |item| runitem(cv, item) else if (take) |n| {
            err[0] = 0;
            if (be.h9gpu_conn_handle(cv.cn.?, frame.ptr, n, &err, err.len) < 0) {
                sync.qlock(&cv.ql);
                lose(cv, if (err[0] != 0) strz(&err) else "protocol error");
                sync.qunlock(&cv.ql);
            }
        }
        if (cv.cn) |cn| {
            const t = be.h9gpu_conn_tick(cn) != 0;
            sync.qlock(&cv.ql);
            if (be.h9gpu_conn_lost(cn)) |why| lose(cv, why);
            cv.ticking = t and cv.state != .lost;
            sync.qunlock(&cv.ql);
        }
    }
    if (frame.len > 0) std.heap.c_allocator.free(frame);
    // An item nobody will answer now.
    sync.qlock(&cv.ql);
    if (cv.pending) |it| {
        cv.pending = null;
        if (it.abandoned) std.heap.c_allocator.destroy(it) else {
            it.rc = -1;
            strecpy(&it.err, &port.Ehungup);
            it.done = true;
        }
    }
    sync.qunlock(&cv.ql);
    _ = sync.wakeup(&cv.cr);
    letgo(cv);
    if (cv.cn) |cn| be.h9gpu_conn_free(cn);
    cv.cn = null;
    c.lock(&cv.lk);
    cv.kp = null;
    cv.kpgone = true;
    c.unlock(&cv.lk);
    convdecref(cv);
}

/// Gives the screen back to devdraw, if the connection holds it. On the
/// kproc.
fn letgo(cv: *Conv) void {
    sync.qlock(&cv.ql);
    const had = cv.claimed;
    cv.claimed = false;
    sync.qunlock(&cv.ql);
    var err: [port.ERRMAX]u8 = undefined;
    if (had) if (cv.cn) |cn| {
        _ = be.h9gpu_conn_scanout(cn, 0, &err, err.len);
    };
}

/// Runs item it on the kproc, and hands it back to its writer.
fn runitem(cv: *Conv, it: *Item) void {
    var rc: c_int = -1;
    it.err[0] = 0;
    if (cv.cn == null or vol(State, &cv.state) == .lost) {
        strecpy(&it.err, if (cv.err[0] != 0) strz(&cv.err) else &port.Ehungup);
    } else switch (it.kind) {
        .instance => rc = be.h9gpu_conn_inject(cv.cn.?, it.id, it.gen, &it.err, it.err.len),
        .backend => {
            rc = be.h9gpu_conn_ctl(cv.cn.?, it.argc, &it.argv, &it.err, it.err.len);
            if (rc == be.EUNKNOWN) strecpy(&it.err, &port.Ebadctl);
            if (rc == 0) it.replylen = be.h9gpu_conn_reply(cv.cn.?, &it.reply, it.reply.len);
        },
        .claim => rc = be.h9gpu_conn_scanout(cv.cn.?, 1, &it.err, it.err.len),
    }
    sync.qlock(&cv.ql);
    cv.pending = null;
    if (rc == 0 and it.kind == .instance) cv.state = .ready;
    if (rc == 0 and it.kind == .claim) cv.claimed = true;
    if (it.abandoned) std.heap.c_allocator.destroy(it) else {
        it.rc = rc;
        it.done = true;
    }
    sync.qunlock(&cv.ql);
    _ = sync.wakeup(&cv.cr);
}

fn itemdone(a: ?*anyopaque) callconv(.c) c_int {
    const it: *Item = @ptrCast(@alignCast(a.?));
    return @intFromBool(vol(bool, &it.done));
}

/// Queues it behind every byte written to wire so far, and waits for the
/// kproc's answer. A note interrupts the wait; the command may still run.
fn submit(cv: *Conv, it: *Item) Error!void {
    sync.qlock(&cv.cl);
    defer sync.qunlock(&cv.cl);
    sync.qlock(&cv.ql);
    it.at = cv.in_total;
    cv.pending = it;
    sync.qunlock(&cv.ql);
    _ = sync.wakeup(&cv.kr);
    sync.sleep(&cv.cr, &itemdone, it) catch |e| {
        sync.qlock(&cv.ql);
        if (it.done) {
            sync.qunlock(&cv.ql);
            std.heap.c_allocator.destroy(it);
        } else {
            it.abandoned = true;
            sync.qunlock(&cv.ql);
        }
        return e;
    };
    defer std.heap.c_allocator.destroy(it);
    if (it.rc < 0) return port.kerror(strz(&it.err));
    if (it.replylen > 0) {
        c.lock(&cv.lk);
        @memcpy(cv.reply[0..it.replylen], it.reply[0..it.replylen]);
        cv.replylen = it.replylen;
        c.unlock(&cv.lk);
    }
}

// The files.

fn wireroom(a: ?*anyopaque) callconv(.c) c_int {
    const cv: *Conv = @ptrCast(@alignCast(a.?));
    if (vol(State, &cv.state) == .lost or vol(bool, &cv.closing)) return 1;
    return @intFromBool(vol(usize, &cv.in.len) < Inmax or !vol(bool, &cv.in_whole));
}

fn wirewrite(cv: *Conv, va: [*]const u8, n: c_int) Error!c_int {
    sync.qlock(&cv.wl);
    defer sync.qunlock(&cv.wl);
    var rest: []const u8 = va[0..@intCast(n)];
    while (rest.len > 0) {
        try sync.sleep(&cv.wr, &wireroom, cv);
        sync.qlock(&cv.ql);
        defer sync.qunlock(&cv.ql);
        switch (cv.state) {
            .new => return port.kerror("not ready: write version and instance to ctl first"),
            .lost => return port.kerror(strz(&cv.err)),
            .ready => {},
        }
        // As much as fits, or what the frame at the head still needs.
        var room: usize = if (cv.in.len < Inmax) Inmax - cv.in.len else 0;
        if (!cv.in.wholeFrame()) {
            const need: usize = if (cv.in.frameLen()) |fl| 4 + @as(usize, fl) - cv.in.len else 4 - cv.in.len;
            room = @max(room, need);
        }
        if (room == 0) continue;
        const k = @min(room, rest.len);
        try cv.in.append(rest[0..k]);
        cv.in_total += k;
        cv.in_whole = cv.in.wholeFrame();
        rest = rest[k..];
        if (cv.in.frameLen()) |fl| if (fl > be.FRAME_MAX) {
            lose(cv, "frame too large");
            return port.kerror(strz(&cv.err));
        };
        _ = sync.wakeup(&cv.kr);
    }
    return n;
}

fn wirereadable(a: ?*anyopaque) callconv(.c) c_int {
    const cv: *Conv = @ptrCast(@alignCast(a.?));
    return @intFromBool(vol(usize, &cv.out.len) > 0 or vol(State, &cv.state) == .lost or vol(bool, &cv.closing));
}

fn wireread(cv: *Conv, va: [*]u8, n: c_int) Error!c_int {
    sync.qlock(&cv.rl);
    defer sync.qunlock(&cv.rl);
    if (vol(State, &cv.state) == .new)
        return port.kerror("not ready: write version and instance to ctl first");
    try sync.sleep(&cv.rr, &wirereadable, cv);
    sync.qlock(&cv.ql);
    const k = @min(cv.out.len, @as(usize, @intCast(n)));
    @memcpy(va[0..k], cv.out.data()[0..k]);
    cv.out.consume(k);
    sync.qunlock(&cv.ql);
    // The kproc may have stopped for room.
    if (k > 0) _ = sync.wakeup(&cv.kr);
    return @intCast(k);
}

fn fields(cb: *c.Cmdbuf) [*]const [*:0]const u8 {
    return @ptrCast(cb.f);
}

fn parseu32(s: [*:0]const u8) Error!u32 {
    return std.fmt.parseInt(u32, std.mem.sliceTo(s, 0), 0) catch port.kerror("not a number");
}

fn ctlwrite(cv: *Conv, a: [*]const u8, n: c_int) Error!void {
    const cb: *c.Cmdbuf = c.parsecmd(@constCast(a), n);
    defer c.free(cb);
    const nf: usize = @intCast(cb.nf);
    const f = fields(cb);
    // A stale reply never answers a later command.
    c.lock(&cv.lk);
    cv.replylen = 0;
    c.unlock(&cv.lk);
    if (nf == 0) return port.kerror(&port.Ebadctl);
    if (dev.streq(f[0], "version")) {
        if (nf != 2) return port.kerror("version takes the client's Dawn revision");
        sync.qlock(&cv.ql);
        defer sync.qunlock(&cv.ql);
        if (cv.state != .new) return port.kerror("version: already ready");
        const want = be.h9gpu_revision();
        if (!dev.streq(f[1], want)) {
            var buf: [port.ERRMAX]u8 = undefined;
            return port.kerror(bprint(&buf, "dawn revision {s}, want {s}", .{ std.mem.sliceTo(f[1], 0), std.mem.sliceTo(want, 0) }).ptr);
        }
        cv.versioned = true;
        return;
    }
    if (dev.streq(f[0], "instance")) {
        if (nf != 3) return port.kerror("instance takes ID GEN");
        sync.qlock(&cv.ql);
        const st = cv.state;
        const v = cv.versioned;
        sync.qunlock(&cv.ql);
        if (st == .lost) return port.kerror(strz(&cv.err));
        if (st == .ready) return port.kerror("instance: already ready");
        if (!v) return port.kerror("instance: write version first");
        const it = std.heap.c_allocator.create(Item) catch return port.kerror(&port.Enomem);
        it.* = .{ .at = 0, .kind = .instance, .id = try parseu32(f[1]), .gen = try parseu32(f[2]) };
        return submit(cv, it);
    }
    // The backend's, in order.
    sync.qlock(&cv.ql);
    const st = cv.state;
    sync.qunlock(&cv.ql);
    if (st == .new) return port.kerror("not ready: write version and instance first");
    if (st == .lost) return port.kerror(strz(&cv.err));
    const it = std.heap.c_allocator.create(Item) catch return port.kerror(&port.Enomem);
    it.* = .{ .at = 0, .kind = .backend };
    var w: usize = 0;
    var i: usize = 0;
    while (i < nf and i < it.argv.len) : (i += 1) {
        const s = std.mem.sliceTo(f[i], 0);
        if (w + s.len + 1 > it.text.len) {
            std.heap.c_allocator.destroy(it);
            return port.kerror("ctl: command too long");
        }
        @memcpy(it.text[w..][0..s.len], s);
        it.text[w + s.len] = 0;
        it.argv[i] = @ptrCast(&it.text[w]);
        w += s.len + 1;
    }
    it.argc = @intCast(i);
    return submit(cv, it);
}

fn statustext(cv: *Conv, buf: []u8) [:0]const u8 {
    sync.qlock(&cv.ql);
    defer sync.qunlock(&cv.ql);
    c.lock(&convlk);
    const used = machused(cv.mach);
    c.unlock(&convlk);
    var w: std.Io.Writer = .fixed(buf[0 .. buf.len - 1]);
    switch (cv.state) {
        .new => w.writeAll("state new\n") catch {},
        .ready => w.writeAll("state ready\n") catch {},
        .lost => w.print("state lost {s}\n", .{std.mem.sliceTo(&cv.err, 0)}) catch {},
    }
    w.print("backend {s}\nrevision {s}\n", .{ std.mem.sliceTo(be.h9gpu_backend(), 0), std.mem.sliceTo(be.h9gpu_revision(), 0) }) catch {};
    if (cv.adapter[0] != 0) w.print("adapter {s}\n", .{std.mem.sliceTo(&cv.adapter, 0)}) catch {};
    w.print("memory {d} {d}\n", .{ used, cv.limit }) catch {};
    buf[w.end] = 0;
    return buf[0..w.end :0];
}

fn convdir(ch: *Chan, n: c_int, dp: *Dir) void {
    var q: Qid = undefined;
    const g = &up().genbuf;
    _ = bprint(g, "{d}", .{n});
    dev.mkqid(&q, QID(n, Qconvdir), 0, c.QTDIR);
    dev.devdir(ch, q, g, 0, c.eve, dev.dmdir | 0o555, dp);
}

fn convfile(ch: *Chan, n: c_int, t: u32, dp: *Dir) c_int {
    const name: [*:0]const u8 = switch (t) {
        Qctl => "ctl",
        Qwire => "wire",
        Qstatus => "status",
        Qscanout => "scanout",
        else => return -1,
    };
    var q: Qid = undefined;
    dev.mkqid(&q, QID(n, t), 0, c.QTFILE);
    dev.devdir(ch, q, @constCast(name), 0, c.eve, if (t == Qstatus or t == Qscanout) 0o444 else 0o666, dp);
    return 1;
}

fn topdir(ch: *Chan, dp: *Dir) void {
    var q: Qid = undefined;
    dev.mkqid(&q, Qtopdir, 0, c.QTDIR);
    dev.devdir(ch, q, @constCast("#G"), 0, c.eve, dev.dmdir | 0o555, dp);
}

fn gpudir(ch: *Chan, dp: *Dir) void {
    var q: Qid = undefined;
    dev.mkqid(&q, Qgpudir, 0, c.QTDIR);
    dev.devdir(ch, q, @constCast("gpu"), 0, c.eve, dev.dmdir | 0o555, dp);
}

fn gpugen(ch_: [*c]Chan, name: [*c]u8, tab: [*c]Dirtab, ntab: c_int, s_: c_int, dp_: [*c]Dir) callconv(.c) c_int {
    _ = .{ name, tab, ntab };
    const ch: *Chan = ch_;
    const dp: *Dir = dp_;
    var s = s_;
    switch (TYPE(ch.qid)) {
        Qtopdir => {
            if (s == c.DEVDOTDOT) {
                topdir(ch, dp);
                return 1;
            }
            if (s == 0) {
                gpudir(ch, dp);
                return 1;
            }
            return -1;
        },
        Qgpudir => {
            if (s == c.DEVDOTDOT) {
                topdir(ch, dp);
                return 1;
            }
            if (s == 0) {
                var q: Qid = undefined;
                dev.mkqid(&q, Qclone, 0, c.QTFILE);
                dev.devdir(ch, q, @constCast("clone"), 0, c.eve, 0o666, dp);
                return 1;
            }
            s -= 1;
            var i: c_int = 0;
            while (i < Maxconv) : (i += 1) {
                if (lookup(i) == null)
                    continue;
                if (s == 0) {
                    convdir(ch, i, dp);
                    return 1;
                }
                s -= 1;
            }
            return -1;
        },
        Qclone => {
            var q: Qid = undefined;
            dev.mkqid(&q, Qclone, 0, c.QTFILE);
            dev.devdir(ch, q, @constCast("clone"), 0, c.eve, 0o666, dp);
            return 1;
        },
        Qconvdir => {
            if (s == c.DEVDOTDOT) {
                gpudir(ch, dp);
                return 1;
            }
            if (s < 0) return -1;
            return convfile(ch, CONV(ch.qid), Qctl + @as(u32, @intCast(s)), dp);
        },
        else => return convfile(ch, CONV(ch.qid), TYPE(ch.qid), dp),
    }
}

fn gpuattach(spec: [*:0]const u8) Error!*Chan {
    if (spec[0] != 0)
        return port.kerror(&port.Ebadspec);
    const ch = dev.devattach(Gpudc, spec);
    dev.mkqid(&ch.qid, Qtopdir, 0, c.QTDIR);
    return ch;
}

fn gpuwalk(ch: *Chan, nc: ?*Chan, name: [*]const [*:0]const u8, nname: c_int) Error!?*Walkqid {
    return dev.devwalk(ch, nc, name, nname, null, 0, &gpugen);
}

fn gpustat(ch: *Chan, db: [*]u8, n: c_int) Error!c_int {
    return dev.devstat(ch, db, n, null, 0, &gpugen);
}

fn chanconv(ch: *Chan) Error!*Conv {
    return lookup(CONV(ch.qid)) orelse port.kerror(&port.Ehungup);
}

/// Makes a connection and starts its kproc.
fn clone() Error!*Conv {
    var plan: GpuPlan = .{};
    if (h9_plan_gpu(&plan) < 0)
        return port.kerror("no GPU: the machine's plan has no gpu line");
    var err: [port.ERRMAX]u8 = @splat(0);
    if (!backendInit(plan.low_power != 0, &err))
        return port.kerror(strz(&err));
    const cv = try newconv(plan);
    c.lock(&cv.lk);
    cv.refs += 1; // the kproc's
    c.unlock(&cv.lk);
    const kp: ?*Proc = @ptrCast(@alignCast(c.kproc(@constCast("gpu"), &kprocmain, cv)));
    c.lock(&cv.lk);
    if (!cv.kpgone) cv.kp = kp;
    c.unlock(&cv.lk);
    return cv;
}

fn gpuopen(ch: *Chan, omode: c_int) Error!*Chan {
    var mode: ?c_int = null;
    switch (TYPE(ch.qid)) {
        Qtopdir, Qgpudir, Qconvdir, Qstatus => {
            if ((omode & 3) != c.OREAD)
                return port.kerror(&port.Eperm);
        },
        Qclone => {
            mode = try sysfile.openmode(@bitCast(omode));
            const cv = try clone();
            ch.qid.path = QID(convno(cv), Qctl);
        },
        Qscanout => {
            if ((omode & 3) != c.OREAD)
                return port.kerror(&port.Eperm);
            const cv = try chanconv(ch);
            try claim(cv);
        },
        Qctl, Qwire => {
            mode = try sysfile.openmode(@bitCast(omode));
            const cv = try chanconv(ch);
            c.lock(&cv.lk);
            if (cv.closing) {
                c.unlock(&cv.lk);
                return port.kerror(&port.Ehungup);
            }
            cv.opens += 1;
            cv.refs += 1;
            c.unlock(&cv.lk);
        },
        else => {},
    }
    ch.mode = @intCast(mode orelse try sysfile.openmode(@bitCast(omode)));
    ch.flag |= c.COPEN;
    ch.offset = 0;
    return ch;
}

/// Opening N/scanout: the connection claims the screen, in its order.
/// The open counts as one of the connection's, so it lasts while scanout
/// is held.
fn claim(cv: *Conv) Error!void {
    if (!cv.gfx) return port.kerror("no screen");
    sync.qlock(&cv.ql);
    const st = cv.state;
    const busy = cv.scanopen;
    if (st == .ready and !busy) cv.scanopen = true;
    sync.qunlock(&cv.ql);
    if (st == .new) return port.kerror("not ready: write version and instance first");
    if (st == .lost) return port.kerror(strz(&cv.err));
    if (busy) return port.kerror("scanout is open");
    c.lock(&cv.lk);
    if (cv.closing) {
        c.unlock(&cv.lk);
        return port.kerror(&port.Ehungup);
    }
    cv.opens += 1;
    cv.refs += 1;
    c.unlock(&cv.lk);
    const it = std.heap.c_allocator.create(Item) catch {
        unclaimed(cv);
        return port.kerror(&port.Enomem);
    };
    it.* = .{ .at = 0, .kind = .claim };
    submit(cv, it) catch |e| {
        unclaimed(cv);
        return e;
    };
}

/// Undoes claim's open, after it failed or at the scanout file's close.
fn unclaimed(cv: *Conv) void {
    sync.qlock(&cv.ql);
    cv.scanopen = false;
    cv.unclaim = true;
    sync.qunlock(&cv.ql);
    _ = sync.wakeup(&cv.kr);
    dropopen(cv);
}

fn dropopen(cv: *Conv) void {
    c.lock(&cv.lk);
    cv.opens -= 1;
    if (cv.opens == 0) {
        cv.closing = true;
        cv.inuse = false;
        if (cv.kp) |kp|
            sync.procinterrupt(kp);
    }
    c.unlock(&cv.lk);
    if (closing(cv)) wakeall(cv);
    convdecref(cv);
}

fn gpuclose(ch: *Chan) Error!void {
    if ((ch.flag & c.COPEN) == 0)
        return;
    switch (TYPE(ch.qid)) {
        Qscanout => unclaimed(&convs[@intCast(CONV(ch.qid))]),
        Qctl, Qwire => {
            const cv = &convs[@intCast(CONV(ch.qid))];
            c.lock(&cv.lk);
            cv.opens -= 1;
            if (cv.opens == 0) {
                cv.closing = true;
                cv.inuse = false;
                if (cv.kp) |kp|
                    sync.procinterrupt(kp);
            }
            c.unlock(&cv.lk);
            if (closing(cv)) wakeall(cv);
            convdecref(cv);
        },
        else => {},
    }
}

fn readstr(off: i64, va: ?*anyopaque, n: c_int, s: [*:0]const u8) c_int {
    return c.readstr(@truncate(@as(u64, @bitCast(off))), @ptrCast(va), @bitCast(n), @constCast(s));
}

fn gpuread(ch: *Chan, va: ?*anyopaque, n: c_int, off: i64) Error!c_int {
    var buf: [512]u8 = undefined;
    switch (TYPE(ch.qid)) {
        Qtopdir, Qgpudir, Qconvdir => return dev.devdirread(ch, @ptrCast(va.?), n, null, 0, &gpugen),
        Qctl => {
            // The last command's reply (an export's token), once, from
            // any offset; then N again.
            const cv = &convs[@intCast(CONV(ch.qid))];
            c.lock(&cv.lk);
            const rn = cv.replylen;
            if (rn > 0) {
                @memcpy(buf[0..rn], cv.reply[0..rn]);
                buf[rn] = 0;
                cv.replylen = 0;
            }
            c.unlock(&cv.lk);
            if (rn > 0) return readstr(0, va, n, @ptrCast(&buf));
            return readstr(off, va, n, bprint(&buf, "{d}", .{CONV(ch.qid)}));
        },
        Qstatus => return readstr(off, va, n, statustext(try chanconv(ch), &buf)),
        Qwire => return wireread(&convs[@intCast(CONV(ch.qid))], @ptrCast(va.?), n),
        Qscanout => return readEvents(CONV(ch.qid), @ptrCast(va.?), n),
        else => return port.kerror(&port.Egreg),
    }
}

fn gpuwrite(ch: *Chan, va: ?*const anyopaque, n: c_int, off: i64) Error!c_int {
    _ = off;
    switch (TYPE(ch.qid)) {
        Qctl => {
            try ctlwrite(&convs[@intCast(CONV(ch.qid))], @ptrCast(va.?), n);
            return n;
        },
        Qwire => return wirewrite(&convs[@intCast(CONV(ch.qid))], @ptrCast(va.?), n),
        else => return port.kerror(&port.Eperm),
    }
}

pub const Device = dev.Native(Gpudc, "gpu", .{
    .attach = gpuattach,
    .walk = gpuwalk,
    .stat = gpustat,
    .open = gpuopen,
    .create = dev.devcreate,
    .close = gpuclose,
    .read = gpuread,
    .write = gpuwrite,
    .remove = dev.devremove,
    .wstat = dev.devwstat,
    .gens = &.{&gpugen},
});

/// For Machine.init: sets up the backend, so --gpu fails before the
/// guest runs when it can't start. 0, or -1 with why in err.
fn h9_gpu_init(low_power: c_int, err: [*]u8, nerr: usize) callconv(.c) c_int {
    return if (backendInit(low_power != 0, err[0..nerr])) 0 else -1;
}

fn h9_gpu_backend() callconv(.c) [*:0]const u8 {
    return be.h9gpu_backend();
}

fn h9_gpu_revision() callconv(.c) [*:0]const u8 {
    return be.h9gpu_revision();
}

/// For Machine.deinit: waits, up to ms, for every connection's kproc to
/// free its backend connection. The kproc frees it after the guest closes
/// the connection, so a process can reach exit while one is still in
/// Dawn's device teardown; a Vulkan driver's own exit-time teardown
/// (NVIDIA's) then races it and crashes.
fn h9_gpu_quiesce(ms: c_int) callconv(.c) void {
    var left = ms;
    while (left > 0) : (left -= 1) {
        var busy = false;
        for (&convs) |*cv| {
            c.lock(&cv.lk);
            if (cv.refs > 0) busy = true;
            c.unlock(&cv.lk);
        }
        if (!busy) return;
        c.osmsleep(1);
    }
}

pub fn exportC() void {
    @export(&Device.dev, .{ .name = "gpudevtab" });
    @export(&h9_gpu_init, .{ .name = "h9_gpu_init" });
    @export(&h9_gpu_quiesce, .{ .name = "h9_gpu_quiesce" });
    @export(&h9_gpu_backend, .{ .name = "h9_gpu_backend" });
    @export(&h9_gpu_revision, .{ .name = "h9_gpu_revision" });
}
