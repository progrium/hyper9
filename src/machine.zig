//! One machine: a VM running 9front processes whose syscalls are served by
//! drawterm's kern. See SPEC.md, "Process model" and "Filesystem, boot
//! and I/O".
//!
//! Each guest process runs on its own kernel thread with its own vCPU. The
//! first is spawned into the run's kern.Kernel: it builds the machine's
//! namespace, loads the program and runs the exit loop. rfork makes the
//! others with kern.fork, and they run the same loop. Machine.run waits
//! for the first to exit, then stops the rest.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine.zig");
const loader = @import("abi/plan9/loader.zig");
const aout = @import("abi/plan9/aout.zig");
const kern = @import("kern.zig");
const syscall = @import("abi/plan9/syscall.zig");
const policy = @import("policy.zig");
const segment = @import("segment.zig");
const newns = @import("newns.zig");
const executor = @import("executor.zig");
const gm = @import("guestmem.zig");
const consin = @import("consin.zig");
const web = @import("web.zig");
const hstream = @import("hstream.zig");
const dotl = @import("dotl/kern.zig");
const rootindex = @import("rootindex.zig");
const hidx = @import("rootindex/kern.zig");
const ws = @import("ws.zig");
const cred = @import("cred.zig");
const statictree = @import("statictree.zig");
const serve = @import("serve.zig");
const resolver = @import("resolver.zig");
const lsys = @import("abi/linux/sys.zig");
const lsig = @import("abi/linux/signal.zig");
const lexec = @import("abi/linux/exec.zig");
const lmm = @import("abi/linux/mm.zig");
const vclock = @import("abi/linux/vclock.zig");
const lsysvshm = @import("abi/linux/sysvshm.zig");
const lpagecache = @import("abi/linux/pagecache.zig");
const elf = @import("abi/linux/elf.zig");
const kc = @import("abi/linux/kc.zig");
const attr = @import("dotl/attr.zig");
const gfx = @import("gfx.zig");
const hostpty = @import("hostpty.zig");
const handles = @import("host/host.zig");
const child = @import("child.zig");
const build_options = @import("build_options");
// src/kern/dev/gpu.zig
extern fn h9_gpu_init(low_power: c_int, err: [*]u8, nerr: usize) c_int;
extern fn h9_gpu_quiesce(ms: c_int) void;

pub const Status = union(enum) {
    /// The `exits` string; empty means success.
    exited: []const u8,
    /// The process died; the message is in Plan 9 note form.
    killed: []const u8,
};

/// What a run's guest changed in the root's overlay, which is discarded
/// when the machine ends (design/epoch-0/overlay.md). Counting starts once
/// the namespace is built, so the `$home` the builder makes isn't a
/// change. A value type: it holds its names.
pub const RootChanges = struct {
    /// Whether the guest changed the root outside `$home`.
    changed: bool = false,
    /// Whether it changed `$home` (`/usr/$user`).
    home: bool = false,
    /// The top-level names it changed outside `$home`, in byte order:
    /// `lib` for `/lib/x`; empty for `/` itself.
    names: [max_names]Name = undefined,
    count: u8 = 0,
    /// More top-level names changed than `names` holds.
    more: bool = false,

    pub const max_names = 16;
    pub const Name = struct {
        buf: [64]u8 = undefined,
        len: u8 = 0,
        pub fn slice(n: *const Name) []const u8 {
            return n.buf[0..n.len];
        }
    };

    /// The changed top-level names (see `names`).
    pub fn dirs(r: *const RootChanges) []const Name {
        return r.names[0..r.count];
    }

    /// Records a change at `path`, relative to the root, with `home` the
    /// home directory's path relative to the root (`usr/glenda`).
    pub fn note(r: *RootChanges, path: []const u8, home: []const u8) void {
        if (home.len > 0 and std.mem.startsWith(u8, path, home) and (path.len == home.len or path[home.len] == '/')) {
            r.home = true;
            return;
        }
        r.changed = true;
        const top = path[0 .. std.mem.indexOfScalar(u8, path, '/') orelse path.len];
        for (r.dirs()) |*n| if (std.mem.eql(u8, n.slice(), top)) return;
        if (r.count == max_names or top.len > @as(Name, .{}).buf.len) {
            r.more = true;
            return;
        }
        var i: usize = r.count;
        while (i > 0 and std.mem.order(u8, r.names[i - 1].slice(), top) == .gt) : (i -= 1) r.names[i] = r.names[i - 1];
        const n = &r.names[i];
        n.* = .{};
        @memcpy(n.buf[0..top.len], top);
        n.len = @intCast(top.len);
        r.count += 1;
    }
};

/// What to run.
pub const Program = union(enum) {
    /// The bytes of an a.out read on the host (`./prog`).
    bytes: []const u8,
    /// A guest path or name, resolved in the machine's namespace: names
    /// without a leading `/`, `./` or `../` are searched along `$path`.
    guest: []const u8,
};

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const RunError = error{
    /// The guest program wasn't found (exit code 127).
    NotFound,
    /// The program isn't a runnable a.out for this machine (exit code 126).
    NotExecutable,
    /// The namespace couldn't be built (bad root or cwd); see `err_msg`.
    NamespaceFailed,
    TooManyMachines,
    NoSpaceLeft,
    /// The machine's last run timed out and its process is still stuck in
    /// a host call, so the machine can't run another.
    Stuck,
    /// A `--serve` listener couldn't listen (exit code 125); see `err_msg`
    /// (design/epoch-0/serve.md).
    ServeFailed,
} || kern.Error || engine.CreateError || loader.Error;

/// The built-in root `#Hroot` serves (design/epoch-0/builtin-root.md): what it
/// was built from, for the plan, `--version` and `--check`.
pub const builtin_root = struct {
    const t = kern.builtin_root;
    /// The 9front release multicall's trees were built from.
    pub const release: []const u8 = t.release;
    /// multicall's set (src/9box).
    pub const set: []const u8 = t.set;
    /// The architectures with commands, in 9front's names; empty for the
    /// skeleton only.
    pub const arches: []const []const u8 = &t.arches;
    /// Commands per architecture.
    pub const commands: usize = t.commands;

    /// Whether `arch` has commands in it.
    pub fn has(arch: engine.Arch) bool {
        for (arches) |a| if (std.mem.eql(u8, a, arch.name())) return true;
        return false;
    }

    /// `h9 <version>, 9front <release> <set>`, or `skeleton only`.
    pub fn describe(arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        const v = @import("build_options").version;
        if (arches.len == 0) return std.fmt.allocPrint(arena, "h9 {s}, skeleton only", .{v});
        return std.fmt.allocPrint(arena, "h9 {s}, 9front {s} {s}", .{ v, release, set });
    }
};

pub const Machine = struct {
    /// A mount (design/epoch-0/mounts.md): a host directory, a 9P server's URL,
    /// an archive, the built-in root, or an empty tree, with its
    /// destination and options. `Mount.parse` reads the flag syntax.
    pub const Mount = policy.mount.Mount;
    /// A `--bind` line: a path already in the machine, bound elsewhere.
    pub const Bind = policy.mount.Bind;

    /// Proxies for the connections the machine makes itself: a WebSocket
    /// root and namespace-file mounts. Guest connections always go direct.
    pub const Proxy = ws.ProxyConfig;

    /// A `--cred PATTERN=COMMAND` entry (design/epoch-0/credential-helpers.md).
    pub const CredHelper = cred.Helper;
    /// Whether metadata indexes are used (design/epoch-0/mount-index.md): `auto`
    /// uses one wherever one is found, `none` never.
    pub const IndexMode = enum { auto, none };

    /// An index for the 9P root given with the mount, instead of its
    /// server's `.fs/index` (`index=`): a host file, or an
    /// `https://` or `http://` URL.
    pub const RootIndex = union(enum) {
        path: []const u8,
        url: []const u8,
    };

    /// A `--serve` listener's address (design/epoch-0/serve.md): a unix
    /// socket's host path, `host!port` for TCP, or `host:port/path` from
    /// a ws:// URL. Port 0 picks a free port.
    pub const Listen = serve.Listen;

    pub const Options = struct {
        engine: engine.Choice = .auto,
        /// Architecture of the binaries this machine runs; null means the host's.
        arch: ?engine.Arch = null,
        /// The mounts, in order (design/epoch-0/mounts.md). Mounts on `/` stack
        /// into the root, and mounts on `#L` into the Linux tree. With
        /// nothing on `/` the root is an empty tree in memory, so only
        /// host-path programs can run. `.dir` and `.archive` sources are host paths,
        /// absolute and resolved.
        mounts: []const Mount = &.{},
        /// `--bind` lines, run after every mount, in order.
        binds: []const Bind = &.{},
        /// Credential helpers for host-made WebSocket handshakes: its
        /// mounts and a namespace file's, never a guest's
        /// (design/epoch-0/credential-helpers.md).
        cred_helpers: []const CredHelper = &.{},
        /// Metadata indexes for the 9P root and namespace-file mounts
        /// (design/epoch-0/mount-index.md).
        index: IndexMode = .auto,
        /// The 9P root's index (`index=` on a `--url` on `/`), instead of
        /// its server's `.fs/index`. Needs a 9P member on `/`.
        root_index: ?RootIndex = null,
        /// Where compiled indexes are cached; null caches nothing. The
        /// CLI's default is `$XDG_CACHE_HOME/h9/index` and the like.
        index_cache: ?[]const u8 = null,
        /// A host directory for the sockets h9 serves static trees on, in
        /// private directories of their own. The CLI's is `$TMPDIR`.
        tmp_dir: []const u8 = default_tmp_dir,
        /// For the plan only (`--print`): an `index=` file's counts,
        /// which the CLI reads it for.
        root_index_counts: ?struct { entries: u32, dirs: u32 } = null,
        /// Notes on `stdio.err` about how the run went (`-v`): the
        /// index's validation, and the 9P requests it saved.
        verbose: bool = false,
        /// The host's DNS servers, as addresses: a Linux root without an
        /// /etc/resolv.conf gets one naming them, and the network policy
        /// lets port 53 reach them even when they're link-local
        /// (design/epoch-0/linux-net.md). A machine that resolves for the
        /// guest forwards its queries to them, in order
        /// (design/linux-dns.md). Each may give a port, `ADDR!PORT`, for a
        /// server of an embedder's or a test's own; resolv.conf names
        /// the address. The CLI reads the host's resolv.conf.
        nameservers: []const []const u8 = &.{},
        /// Resolve a guest program in the 9front view even with a Linux
        /// root: `--rc` always means 9front's rc.
        nine_prog: bool = false,
        /// Whether the console is a terminal, for a Linux program's
        /// isatty: the CLI sets it when its stdin and stdout both are.
        console_tty: bool = true,
        /// An `/etc/passwd`-format file's contents, mapping user names to
        /// the numbers a 9P2000.L server is sent (design/epoch-0/dotl.md,
        /// "The user map"). Without it, the machine's user is the host's
        /// uid, never 0.
        user_map: ?[]const u8 = null,
        /// Proxies for host-made connections; null goes direct. The CLI
        /// fills it from HTTPS_PROXY, HTTP_PROXY and NO_PROXY.
        proxy: ?Proxy = null,
        /// Host directory bound at /mnt/term/cwd and made the guest's cwd.
        cwd: ?[]const u8 = null,
        /// Guest environment variables, beyond the defaults.
        env: []const EnvVar = &.{},
        /// The sandbox policy (SPEC.md, "Sandbox policy"). Host paths in
        /// it, like `root` and `cwd`, must be absolute and resolved.
        policy: policy.Policy = .{},
        /// The handles the kernel reaches outside through
        /// (design/host-handles.md), for an embedder that supplies its
        /// own: an in-memory tree, a dialer through its own proxy, or a
        /// clock it controls. A handle left null is a capability the
        /// machine doesn't have; `.{}` reaches nothing. The policy is
        /// still compiled and checked beside it, and the embedder keeps
        /// its handles open for the Machine's life and closes them after.
        /// Its console, when it has one, replaces `stdio`'s. Null builds
        /// the host the policy describes, as the CLI does.
        host: ?handles.Host = null,
        /// Bind h9's own commands, `#H/bin`, after /bin; false leaves the
        /// bind out and masks `#H` (design/epoch-0/guest-tools.md).
        guest_tools: bool = true,
        /// Receives a ratrace-style line per syscall and, when a program
        /// faults, the Ureg and a symbolized PC.
        trace: ?*std.Io.Writer = null,
        /// Namespaces (newns syntax, src/newns.zig, with `;` between
        /// lines) to replay in order in the first process, after the
        /// policy's namespace is built and before the program is looked
        /// up (design/epoch-0/mounts.md, "Namespace files"). They're text: the
        /// CLI reads `--ns @FILE` on the host.
        ns: []const []const u8 = &.{},
        /// Host events to deliver while a run is in progress (Ctrl-C,
        /// hangup); see `Signals`.
        signals: ?*Signals = null,
        /// A host window (design/epoch-0/gfx.md): `#i`, `#m` and `#b` on
        /// /dev, drawn by the GUI backend built in. One machine in the
        /// process can have it at a time; closing the window is a hangup.
        /// On macOS the program must run `h9.gfx.main` on its main thread.
        gfx: ?Gfx = null,
        /// The host's GPU, as WebGPU over Dawn Wire (design/gpu-device.md):
        /// `#G` on /dev, masked without it. Init fails with GpuNotBuilt
        /// when h9 has no GPU backend, and GpuUnavailable when the backend
        /// can't start.
        gpu: ?Gpu = null,
        /// Listeners that serve the machine's namespace over 9P while a run
        /// is in progress, each connection served by the kernel's 9P server
        /// (design/epoch-0/serve.md, design/epoch-0/kernel-serve.md). With an empty `argv`, `run` only serves,
        /// until a note ends it.
        serve: []const Listen = &.{},
        /// The guest path each connection exports.
        serve_root: []const u8 = "/",
        /// Required on WebSocket listeners when set.
        serve_token: ?[]const u8 = null,
        /// Origins WebSocket listeners accept; "*" for any.
        serve_origins: []const []const u8 = &.{},
        /// Export `/net` too; without it, clients don't see it.
        serve_net: bool = false,
        /// Pseudoterminals the embedder holds the master of, opened with
        /// `Ptys.open` while a run is in progress (src/hostpty.zig). Not
        /// on the web host.
        ptys: ?*Ptys = null,
        /// On the web host, serve the namespace on each port the page
        /// hands the machine to serve (design/epoch-0/port-streams.md), as
        /// `serve`'s connections are served, with no listener.
        serve_ports: bool = false,
        /// A plan (design/plan-format.md), the text `h9 --plan` takes. Its
        /// lines replace the fields a plan covers (the mounts, binds, and
        /// namespace lines, the policy, the engine and architecture, the
        /// environment, the cwd, the window, and serving), and the rest
        /// (stdio, trace, signals, caches, credential helpers, and the
        /// like) are taken from these options, as are `serve_token`, when
        /// the plan has no `servetoken`, and `.fd` mounts, which a plan
        /// can't hold as text. Host paths in it are taken as written, so
        /// they're absolute. Its run line is `Machine.planRun`. A plan
        /// that doesn't parse is `error.BadPlan`, with the line and why in
        /// `initExplained`'s `conflict`.
        plan: ?[]const u8 = null,
        stdio: Stdio,

        /// The plan these options describe (design/plan-format.md), as
        /// its lines would give it. A token in `serve_token`, which a plan
        /// names by its file, and an embedder's `.fd` connections are left
        /// out, with a note. Allocations go in `arena`.
        pub fn toSpec(o: Options, arena: std.mem.Allocator) error{OutOfMemory}!policy.Spec {
            const env = try arena.alloc([]const u8, o.env.len);
            for (o.env, env) |e, *out| out.* = try std.fmt.allocPrint(arena, "{s}={s}", .{ e.name, e.value });
            const listen = try arena.alloc([]const u8, o.serve.len);
            for (o.serve, listen) |l, *out| out.* = try std.fmt.allocPrint(arena, "{f}", .{l});
            var notes: std.ArrayList([]const u8) = .empty;
            if (o.serve_token != null) try notes.append(arena, "servetoken: the embedder's, which a plan names by its file (servetoken @FILE)");
            return .{
                .mounts = o.mounts,
                .binds = o.binds,
                .ns = o.ns,
                .policy = o.policy,
                .guest_tools = o.guest_tools,
                .engine = std.meta.stringToEnum(policy.EngineChoice, @tagName(o.engine)).?,
                .arch = o.arch orelse engine.host_arch,
                .env = env,
                .cwd = o.cwd,
                .gfx = if (o.gfx) |g| .{
                    .headless = g.screen == .headless,
                    .clipboard = g.clipboard,
                    .scale = if (g.screen == .headless or g.scale == 1) null else g.scale,
                    .size = if (g.size) |sz| .{ sz.dx, sz.dy } else null,
                } else null,
                .gpu = o.gpu,
                .serve = listen,
                .serve_root = if (std.mem.eql(u8, o.serve_root, "/")) null else o.serve_root,
                .serve_origins = o.serve_origins,
                .serve_net = o.serve_net,
                .notes = notes.items,
            };
        }

        /// The plan's text: what `toSpec` gives, written as a plan file.
        pub fn toPlan(o: Options, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
            return (try o.toSpec(arena)).text(arena);
        }

        /// These options with plan `text`'s lines in place of the fields
        /// a plan covers (see `plan`), allocated in `arena`; the run line
        /// is in `run`. `io` reads a `servetoken @FILE`.
        pub fn withPlan(o: Options, arena: std.mem.Allocator, io: std.Io, text: []const u8, run_line: *?[]const []const u8, why: *[]const u8) error{ OutOfMemory, BadPlan }!Options {
            var perr: policy.PlanError = .{};
            const s = policy.parsePlan(arena, text, &perr) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                why.* = try std.fmt.allocPrint(arena, "plan: line {d}: {s}", .{ perr.line, perr.msg });
                return error.BadPlan;
            };
            var r = o;
            r.plan = null;
            var mounts: std.ArrayList(Mount) = .empty;
            try mounts.appendSlice(arena, s.mounts);
            for (o.mounts) |m| if (m.kind == .fd) try mounts.append(arena, m);
            r.mounts = mounts.items;
            // The root's `index=`, which the CLI takes from its mounts
            // too.
            r.root_index = null;
            for (s.mounts) |m| if (m.kind == .url) if (m.stack()) |st| if (st[0] == .root) {
                if (m.index) |ix| r.root_index = rootIndexOf(ix);
                break;
            };
            r.binds = s.binds;
            r.ns = s.ns;
            r.policy = s.policy;
            r.guest_tools = s.guest_tools;
            if (s.engine) |e| r.engine = std.meta.stringToEnum(engine.Choice, @tagName(e)).?;
            r.arch = s.arch orelse o.arch;
            const env = try arena.alloc(EnvVar, s.env.len);
            for (s.env, env) |e, *out| {
                const eq = std.mem.indexOfScalar(u8, e, '=').?;
                out.* = .{ .name = e[0..eq], .value = e[eq + 1 ..] };
            }
            r.env = env;
            r.cwd = s.cwd;
            r.gfx = if (s.gfx) |g| .{
                .screen = if (g.headless) .headless else .window,
                .clipboard = g.clipboard,
                .scale = g.scale orelse 1,
                .size = if (g.size) |sz| .{ .dx = sz[0], .dy = sz[1] } else null,
            } else null;
            r.gpu = s.gpu;
            const listen = try arena.alloc(Listen, s.serve.len);
            for (s.serve, listen) |a, *out| out.* = Listen.parse(a) catch {
                why.* = try std.fmt.allocPrint(arena, "plan: serve {s}: not an address h9 can listen on", .{a});
                return error.BadPlan;
            };
            r.serve = listen;
            r.serve_root = s.serve_root orelse "/";
            if (s.serve_token) |f| {
                const tok = std.Io.Dir.cwd().readFileAlloc(io, f[1..], arena, .limited(4096)) catch {
                    why.* = try std.fmt.allocPrint(arena, "plan: servetoken {s}: can't read it", .{f});
                    return error.BadPlan;
                };
                r.serve_token = std.mem.trim(u8, tok, " \t\r\n");
            }
            r.serve_origins = s.serve_origins;
            r.serve_net = s.serve_net;
            run_line.* = s.run;
            return r;
        }
    };

    /// Host-held pseudoterminals (src/hostpty.zig).
    pub const Ptys = hostpty.Ptys;
    pub const Pty = hostpty.Pty;

    pub const Gfx = gfx.Options;
    pub const Gpu = policy.Gpu;

    /// Host events an embedder delivers to a running machine, from any
    /// thread, including a signal handler's watcher (SPEC.md, "Signals
    /// and TTY"). Each call only sets a flag and wakes `run`, which posts
    /// the notes. Calls while no run is in progress are dropped.
    pub const Signals = struct {
        /// Bumped by each call, for `run` to wait on.
        seq: std.atomic.Value(u32) = .init(0),
        pending: std.atomic.Value(u8) = .init(0),
        /// A note `note` posts, for `run` to copy; guarded by `note_lock`.
        note_buf: [kern.ERRMAX]u8 = undefined,
        note_len: usize = 0,
        note_lock: std.atomic.Mutex = .unlocked,

        const interrupt_bit = 1;
        const hangup_bit = 2;
        const stop_bit = 4;
        const note_bit = 8;

        /// Posts `msg` to the foreground note group, as a host process's
        /// note (a child machine's `note` file, design/child-machines.md).
        pub fn note(s: *Signals, io: std.Io, msg: []const u8) void {
            while (!s.note_lock.tryLock()) std.atomic.spinLoopHint();
            s.note_len = @min(msg.len, s.note_buf.len - 1);
            @memcpy(s.note_buf[0..s.note_len], msg[0..s.note_len]);
            s.note_lock.unlock();
            s.raise(io, note_bit);
        }

        /// Posts `interrupt` to the foreground note group (Ctrl-C).
        pub fn interrupt(s: *Signals, io: std.Io) void {
            s.raise(io, interrupt_bit);
        }

        /// Posts `hangup` to every process, then tears the machine down
        /// after the grace period (terminal closed, SIGTERM).
        pub fn hangup(s: *Signals, io: std.Io) void {
            s.raise(io, hangup_bit);
        }

        /// Tears the machine down at once (a second Ctrl-C).
        pub fn stop(s: *Signals, io: std.Io) void {
            s.raise(io, stop_bit);
        }

        fn raise(s: *Signals, io: std.Io, bit: u8) void {
            _ = s.pending.fetchOr(bit, .acq_rel);
            _ = s.seq.fetchAdd(1, .release);
            io.futexWake(u32, &s.seq.raw, 1);
        }
    };

    pub const InitError = engine.CreateError || gfx.Error || error{ PolicyConflict, BadPlan, GpuNotBuilt, GpuUnavailable };

    /// Host streams behind the guest's console: reads from `in` (none means
    /// EOF), writes to fd 1 go to `out` and to fd 2 to `err`. They're the
    /// machine's `Host` console (design/host-handles.md).
    pub const Stdio = handles.Console;

    pub const Raw = kern.Console.Raw;

    gpa: std.mem.Allocator,
    io: std.Io,
    /// The engine, with this machine's quota on its memory.
    engine: engine.Engine,
    /// The engine itself, which child machines share with the machine
    /// that started them (design/child-machines.md): it's destroyed with
    /// the last machine that uses it.
    backend: *Backend,
    /// This machine's share of the engine's memory, which `engine`
    /// counts against: its `--memory`, or a child's reservation from its
    /// parent's. In `arena`.
    quota: *engine.Quota,
    /// A child machine's link to the machine that started it; null for a
    /// root machine. In `arena`.
    parent: ?*Parent = null,
    arch: engine.Arch,
    opts: Options,
    /// The compiled policy; allocated in `arena`.
    plan: policy.Plan,
    /// The host the plan describes (design/host-handles.md), or
    /// `Options.host`, in `arena`: the handles the kernel reaches outside
    /// through. Built at init, with its directories opened; `plan.host`
    /// points at the arena's copy.
    host: handles.Host,
    /// Whether `host`'s directory handles are the machine's to close: not
    /// an embedder's.
    owns_dirs: bool = true,
    arena: *std.heap.ArenaAllocator,
    msg_buf: [256]u8 = undefined,
    err_buf: [256]u8 = undefined,
    /// Why the last run failed with NamespaceFailed, NotFound or NotExecutable,
    /// or why init failed with PolicyConflict.
    err_msg: []const u8 = "",
    /// Set when a timed-out process couldn't be torn down; see `run`.
    stuck: bool = false,
    /// Holds a returned status message or `err_msg`.
    out_buf: [256]u8 = undefined,
    /// What the last run's guest changed in the root's overlay, discarded
    /// with it (design/epoch-0/overlay.md); empty without one.
    root_changes: RootChanges = .{},
    /// Whether the last run killed a Linux process for a page past
    /// `--memory`, as Linux's OOM killer would.
    out_of_memory: bool = false,
    /// The machine's claim on the screen, with `Options.gfx`; in `arena`.
    gfx_claim: ?*gfx.Claim = null,
    /// `Options.plan`'s run line, in `arena`.
    plan_run: ?[]const []const u8 = null,
    /// The listeners' bound addresses, once a run has opened them; in
    /// `arena`.
    serve_addrs: []const []const u8 = &.{},
    /// The 9P root's `#ι` conversation (design/epoch-0/mount-index.md), in a run.
    hidx_root: ?u32 = null,
    /// The root's first 9P member went through `indexRoot`.
    root_indexed: bool = false,
    /// The static dotfs trees h9 serves the kernel (design/epoch-0/mounts.md,
    /// "Static trees"), until the run ends.
    static_servers: std.ArrayList(*statictree.Server) = .empty,
    /// The last `connectUrl` connected to a static tree, which has no
    /// server for `#ι` to ask.
    conn_static: bool = false,

    /// An engine that one or more machines use (design/child-machines.md).
    const Backend = struct {
        gpa: std.mem.Allocator,
        engine: engine.Engine,
        refs: std.atomic.Value(u32) = .init(1),

        fn get(b: *Backend) void {
            _ = b.refs.fetchAdd(1, .acq_rel);
        }

        fn put(b: *Backend) void {
            if (b.refs.fetchSub(1, .acq_rel) != 1) return;
            b.engine.destroy();
            b.gpa.destroy(b);
        }
    };

    /// What a child machine (design/child-machines.md) has of the machine
    /// that started it.
    pub const Parent = struct {
        /// The parent's run, which waits for its children before it
        /// ends, and whose pool and process count the child's are under.
        job: *Job,
        /// The channels of the caller's paths (`policy.fromCaller`), held
        /// until the child's namespace is built, which the machine device
        /// hands out as `#μsN`.
        sources: []?*anyopaque,
        sources_taken: std.atomic.Value(bool) = .init(false),
        /// Where the child starts, in its own namespace: the caller's cwd,
        /// or the `cwd` line's. `/` if it isn't there.
        cwd: ?[]const u8,
    };

    /// The machine of the guest process making the current kernel call,
    /// for the machine device (design/child-machines.md).
    pub const Caller = struct {
        job: *Job,

        /// The calling thread's guest process's machine, or null for a
        /// thread that isn't one.
        pub fn current() ?Caller {
            const p: *Proc = @ptrCast(@alignCast(kern.aux() orelse return null));
            return .{ .job = p.job };
        }

        pub fn machine(c: Caller) *const Machine {
            return c.job.m;
        }

        /// What the machine device keys a machine's children by.
        pub fn key(c: Caller) usize {
            return @intFromPtr(c.job);
        }

        /// The bytes of memory the machine hasn't used or reserved.
        pub fn memoryLeft(c: Caller) u64 {
            return c.job.m.quota.left();
        }

        /// How many more processes the machine and its ancestors may
        /// start, or null for no cap.
        pub fn pidsLeft(c: Caller) ?u32 {
            var left: ?u32 = null;
            var a: ?*Job = c.job;
            while (a) |q| : (a = q.parent_job) {
                const cap = q.m.plan.pids orelse continue;
                q.lockSpin();
                const n = cap -| q.n_program;
                q.lock.unlock();
                left = if (left) |l| @min(l, n) else n;
            }
            return left;
        }

        /// The time left until the machine's deadline, or null for none.
        pub fn timeLeft(c: Caller) ?u64 {
            const t = c.job.m.plan.timeout_ns orelse return null;
            const gone: u64 = @intCast(@max(0, kern.monoNs() - c.job.start_ns));
            return @max(1, t -| gone);
        }

        /// The plan the machine was made from.
        pub fn spec(c: Caller, arena: std.mem.Allocator) error{OutOfMemory}!policy.Spec {
            return c.job.m.opts.toSpec(arena);
        }

        /// The machine's `#μsN`: the channel a child machine's plan named,
        /// while its namespace is being built.
        pub fn source(c: Caller, n: usize) ?*anyopaque {
            const pa = c.job.m.parent orelse return null;
            if (pa.sources_taken.load(.acquire) or n >= pa.sources.len) return null;
            return pa.sources[n];
        }
    };

    /// A child machine's plan (design/child-machines.md): `opts` compiled
    /// with its mounts' and paths' sources in the caller's namespace,
    /// whose paths are added to `paths` in the order the plan's `#μsN`
    /// name them, its devices masked as the parent's are and more, and
    /// devfs's checks of the parent's channels made by the parent's rules.
    pub fn compileChild(arena: std.mem.Allocator, caller: Caller, opts: Options, paths: *std.ArrayList([]const u8), err_msg: *[]const u8) policy.CompileError!policy.Plan {
        const pm = caller.job.m;
        // opts.cwd is a path in the caller's namespace: its cwd, or the
        // child's `cwd` line.
        const in: policy.Inputs = .{ .mounts = opts.mounts, .binds = opts.binds, .cwd = opts.cwd, .arch = pm.arch, .guest_tools = opts.guest_tools, .nameservers = opts.nameservers, .caller = true };
        var plan = try policy.compile(arena, in, opts.policy, err_msg);
        try policy.fromCaller(arena, &plan, paths);
        var mask: std.ArrayList(u8) = .empty;
        try mask.appendSlice(arena, plan.devmask);
        var dv = (std.unicode.Utf8View.init(pm.plan.devmask) catch unreachable).iterator();
        while (dv.nextCodepointSlice()) |d| if (std.mem.indexOf(u8, mask.items, d) == null) try mask.appendSlice(arena, d);
        plan.devmask = mask.items;
        plan.rules = pm.plan.rules;
        return plan;
    }

    /// The job a child machine's parent runs, for childGone.
    pub fn parentJob(m: *const Machine) ?*Job {
        return if (m.parent) |pa| pa.job else null;
    }

    /// Tells parent job `j` a child of it has ended and been freed, with
    /// everything it allocated, so the parent's run may end; the last
    /// thing a child's thread does (endChildren waits for it).
    pub fn childGone(j: *Job, io: std.Io) void {
        _ = j.kids.fetchSub(1, .acq_rel);
        io.futexWake(u32, &j.kids.raw, std.math.maxInt(u32));
    }

    /// A child machine (design/child-machines.md) of the machine `caller`
    /// runs in: it shares the parent's engine, its memory is reserved
    /// from the parent's (`opts.policy.memory`, which must be set), and
    /// its namespace is built from `sources`, the channels of the paths
    /// `compileChild` gave, which it holds until then. On PolicyConflict,
    /// `conflict` explains it. Free it with `deinit` and `gpa.destroy`, then `childGone`.
    pub fn initChild(gpa: std.mem.Allocator, io: std.Io, caller: Caller, opts: Options, sources: []?*anyopaque, cwd: ?[]const u8, conflict: *[]const u8) InitError!*Machine {
        const pj = caller.job;
        const pm = pj.m;
        const mem = opts.policy.memory orelse return error.PolicyConflict;
        if (!pm.quota.take(mem)) {
            conflict.* = "memory: more than the parent has left";
            return error.PolicyConflict;
        }
        errdefer pm.quota.give(mem);
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        var paths: std.ArrayList([]const u8) = .empty;
        var msg: []const u8 = "";
        const plan = compileChild(a, caller, opts, &paths, &msg) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Conflict => {
                conflict.* = msg;
                return error.PolicyConflict;
            },
        };
        if (paths.items.len != sources.len) return error.PolicyConflict;
        const quota = try a.create(engine.Quota);
        quota.* = .{ .limit = mem, .serial = engine.newSerial() };
        const pa = try a.create(Parent);
        pa.* = .{ .job = pj, .sources = try a.dupe(?*anyopaque, sources), .cwd = if (cwd) |c| try a.dupe(u8, c) else null };
        const plan_at = try a.create(policy.Plan);
        plan_at.* = plan;
        // No directory handles: the child's files are its caller's,
        // reached through the caller's namespace.
        const hst_at = try a.create(handles.Host);
        hst_at.* = try handles.fromPlan(a, io, plan_at, .{ .console = opts.stdio });
        var pl = plan;
        pl.host = hst_at;
        const m = try gpa.create(Machine);
        pm.backend.get();
        _ = pj.kids.fetchAdd(1, .acq_rel);
        m.* = .{ .gpa = gpa, .io = io, .opts = opts, .arch = pm.arch, .engine = pm.backend.engine.withQuota(quota), .backend = pm.backend, .quota = quota, .parent = pa, .plan = pl, .host = hst_at.*, .arena = arena };
        return m;
    }

    /// A child that never ran leaves the caller's channels held; they're
    /// leaked rather than closed off a kernel process.
    fn dropSourcesLeaked(m: *Machine) void {
        const pa = m.parent orelse return;
        pa.sources_taken.store(true, .release);
    }

    /// Closes the caller's channels a child machine holds, once its
    /// namespace has them, or it won't build one. On the child's first
    /// process.
    fn dropSources(m: *Machine) void {
        const pa = m.parent orelse return;
        if (pa.sources_taken.swap(true, .acq_rel)) return;
        for (pa.sources) |src| if (src) |ch| kern.childDropSource(ch);
    }

    /// Each `serve` listener's bound address, in the order given, with
    /// port 0 resolved, once a run has opened them; empty before.
    pub fn serving(m: *const Machine) []const []const u8 {
        return m.serve_addrs;
    }

    /// Compiles a policy for a machine with these options, as `init` does,
    /// without creating one (for `--print`).
    pub fn compilePlan(arena: std.mem.Allocator, opts: Options, err_msg: *[]const u8) policy.CompileError!policy.Plan {
        comptime {
            // A plan's engine names are engine.Choice's.
            for (std.meta.fieldNames(engine.Choice)) |f| std.debug.assert(@hasField(policy.EngineChoice, f));
        }
        const arch = opts.arch orelse engine.host_arch orelse .arm64;
        var in: policy.Inputs = .{ .mounts = opts.mounts, .binds = opts.binds, .cwd = opts.cwd, .arch = arch, .guest_tools = opts.guest_tools, .nameservers = opts.nameservers };
        if (opts.serve.len > 0 or opts.serve_ports) {
            const ls = try arena.alloc(policy.Serve.Listener, opts.serve.len + @intFromBool(opts.serve_ports));
            for (ls[0..opts.serve.len], opts.serve) |*l, a| l.* = .{
                .addr = try std.fmt.allocPrint(arena, "{f}", .{a}),
                .kind = switch (a) {
                    .unix => .unix,
                    .tcp => .tcp,
                    .ws => .ws,
                },
            };
            // The page's served ports (design/epoch-0/port-streams.md).
            if (opts.serve_ports) ls[opts.serve.len] = .{ .addr = "port", .kind = .port };
            in.serve = .{ .listeners = ls, .root = opts.serve_root, .token = opts.serve_token != null, .origins = opts.serve_origins, .net = opts.serve_net, .only = false };
        }
        for (opts.mounts) |mt| if (mt.kind == .builtin) {
            in.builtin_note = try builtin_root.describe(arena);
        };
        if (opts.gfx) |g| {
            in.gfx = .{ .backend = @tagName(gfx.backend), .clipboard = g.clipboard, .scale = g.scale };
            if (g.screen == .headless) {
                const sz = g.size orelse gfx.default_size;
                in.gfx.?.headless = .{ .dx = sz.dx, .dy = sz.dy };
            }
        }
        in.gpu = opts.gpu;
        if (opts.root_index != null) {
            var any = false;
            for (opts.mounts) |mt| if (mt.kind == .url or mt.kind == .fd) if (mt.stack()) |st| if (st[0] == .root) {
                any = true;
            };
            if (!any) {
                err_msg.* = "index= needs a 9P member on /";
                return error.Conflict;
            }
        }
        // A winsock SOCKET isn't a handle ReadFile and WriteFile work on
        // (design/epoch-0/fd-mounts.md, "Windows handles").
        if (builtin.os.tag == .windows) for (opts.mounts) |mt| if (mt.kind == .fd) {
            for ([_]?std.posix.fd_t{ mt.fd, mt.fd_write }) |h| if (h) |hd| if (isSocket(hd)) {
                err_msg.* = "an .fd mount on Windows takes pipe handles, not a socket";
                return error.Conflict;
            };
        };
        var plan = try policy.compile(arena, in, opts.policy, err_msg);
        // A WebSocket mount's credential helper, and the root's index,
        // for the plan and the connection.
        {
            const bs = try arena.dupe(policy.Bind, plan.binds);
            var root_done = false;
            for (bs) |*b| if (b.url) |*r| {
                if (r.kind == .ws) r.cred = if (ws.Url.parse(r.addr)) |url| if (cred.pick(opts.cred_helpers, url)) |h| try std.fmt.allocPrint(arena, "{f}", .{cred.describe(h.*)}) else null else |_| null;
                if (!root_done and std.mem.eql(u8, b.to, policy.mount.Stack.root.dev())) {
                    root_done = true;
                    r.index = if (opts.index == .none) .none else if (opts.root_index) |ri| .{ .given = .{
                        .from = switch (ri) {
                            inline else => |x| x,
                        },
                        .entries = if (opts.root_index_counts) |c| c.entries else null,
                        .dirs = if (opts.root_index_counts) |c| c.dirs else null,
                    } } else .auto;
                } else if (opts.index == .none) r.index = .none;
                b.note = try policy.rootNoteOf(arena, r.*);
            };
            plan.binds = bs;
        }
        // A WebSocket mount's proxy, for the plan and the connection.
        if (opts.proxy) |px| {
            const bs = try arena.dupe(policy.Bind, plan.binds);
            for (bs) |*b| if (b.url) |*r| if (r.kind == .ws) {
                r.proxy = if (ws.Url.parse(r.addr)) |url| px.pick(url) else |_| null;
                b.note = try policy.rootNoteOf(arena, r.*);
            };
            plan.binds = bs;
        }
        return plan;
    }

    /// Whether Windows handle `h` is a winsock SOCKET: `getsockopt`
    /// succeeds only on one.
    fn isSocket(h: std.posix.fd_t) bool {
        if (builtin.os.tag != .windows) return false;
        // WSAStartup's data, which isn't looked at: 400 bytes is more
        // than either layout of WSADATA.
        var data: [400]u8 align(8) = undefined;
        if (win.WSAStartup(0x0202, &data) != 0) return false;
        defer _ = win.WSACleanup();
        var v: i32 = 0;
        var len: i32 = @sizeOf(i32);
        const ws2 = std.os.windows.ws2_32;
        return win.getsockopt(h, ws2.SOL.SOCKET, ws2.SO.TYPE, @ptrCast(&v), &len) == 0;
    }

    /// The Windows calls `.fd` mounts make (design/epoch-0/fd-mounts.md).
    const win = struct {
        const w = std.os.windows;
        extern "ws2_32" fn WSAStartup(version: u16, data: *anyopaque) callconv(.winapi) i32;
        extern "ws2_32" fn WSACleanup() callconv(.winapi) i32;
        extern "ws2_32" fn getsockopt(s: w.HANDLE, level: i32, name: i32, val: [*]u8, len: *i32) callconv(.winapi) i32;
        extern "kernel32" fn DuplicateHandle(src_proc: w.HANDLE, src: w.HANDLE, dst_proc: w.HANDLE, dst: *w.HANDLE, access: w.DWORD, inherit: w.BOOL, options: w.DWORD) callconv(.winapi) w.BOOL;
        extern "kernel32" fn CloseHandle(h: w.HANDLE) callconv(.winapi) w.BOOL;
        extern "kernel32" fn GetCurrentProcess() callconv(.winapi) w.HANDLE;
        const DUPLICATE_SAME_ACCESS: w.DWORD = 2;
    };

    /// The run line of the plan the machine was made from
    /// (design/plan-format.md), or null: `m.run(.{ .guest = argv[0] },
    /// argv)` runs it.
    pub fn planRun(m: *const Machine) ?[]const []const u8 {
        return m.plan_run;
    }

    /// Whether the options put a tree on `#L`.
    pub fn hasLinux(opts: Options) bool {
        for (opts.mounts) |mt| if (mt.stack()) |st| if (st[0] == .linux) return true;
        return false;
    }

    /// On PolicyConflict, `conflict` (if given) explains it.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, opts: Options) InitError!Machine {
        return initExplained(gpa, io, opts, null);
    }

    pub fn initExplained(gpa: std.mem.Allocator, io: std.Io, given: Options, conflict: ?*[]const u8) InitError!Machine {
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        var msg: []const u8 = "";
        // A plan's lines in place of the fields it covers
        // (design/plan-format.md).
        var plan_run: ?[]const []const u8 = null;
        const opts = if (given.plan) |text| given.withPlan(arena.allocator(), io, text, &plan_run, &msg) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadPlan => {
                if (conflict) |c| c.* = msg;
                return error.BadPlan;
            },
        } else given;
        const arch = opts.arch orelse engine.host_arch orelse return error.WrongArch;
        const plan = compilePlan(arena.allocator(), opts, &msg) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Conflict => {
                if (conflict) |c| c.* = msg;
                return error.PolicyConflict;
            },
        };
        // The GPU device's backend starts now, so --gpu fails before the
        // guest runs (design/gpu-device.md).
        if (plan.gpu) |g| try gpuInit(g, conflict);
        var o = opts;
        // The host's handles read the plan through a pointer, so they get
        // a copy of it in the arena, which stays put when the Machine is
        // moved; the plan isn't changed after it's compiled.
        const plan_at = try arena.allocator().create(policy.Plan);
        plan_at.* = plan;
        // Its directory handles are opened now, before anything runs, and
        // devfs opens beneath them (design/host-handles.md); the plan the
        // machine's threads find holds it, in the arena.
        const hst_at = try arena.allocator().create(handles.Host);
        hst_at.* = if (o.host) |given_host| given_host else try handles.fromPlan(arena.allocator(), io, plan_at, .{ .console = o.stdio, .gfx = o.gfx, .open_dirs = !web.enabled });
        const owns_dirs = o.host == null;
        errdefer if (owns_dirs) handles.closeDirs(hst_at.*);
        var pl = plan;
        pl.host = hst_at;
        var claim: ?*gfx.Claim = null;
        if (hst_at.window) |window| {
            // Closing the window is a hangup, so a machine without
            // Signals gets its own.
            const sig = o.signals orelse blk: {
                const s = try arena.allocator().create(Signals);
                s.* = .{};
                break :blk s;
            };
            o.signals = sig;
            const cl = try arena.allocator().create(GfxClose);
            cl.* = .{ .signals = sig, .io = io, .claim = .{ .ctx = cl, .close = GfxClose.close } };
            try window.acquire(io, &cl.claim);
            claim = &cl.claim;
        }
        errdefer if (claim) |cl| hst_at.window.?.release(cl);
        const eng = try engine.create(gpa, io, opts.engine, .{ .arch = arch, .memory = plan.memory });
        errdefer eng.destroy();
        // The machine's quota is all of the engine's memory; its children
        // reserve theirs from it (design/child-machines.md).
        const quota = try arena.allocator().create(engine.Quota);
        quota.* = .{ .limit = plan.memory orelse engine.default_memory, .serial = engine.newSerial() };
        const backend = try gpa.create(Backend);
        backend.* = .{ .gpa = gpa, .engine = eng };
        return .{ .gpa = gpa, .io = io, .opts = o, .arch = arch, .engine = eng.withQuota(quota), .backend = backend, .quota = quota, .plan = pl, .host = hst_at.*, .owns_dirs = owns_dirs, .arena = arena, .gfx_claim = claim, .plan_run = plan_run };
    }

    /// Whether this h9 has a GPU backend (-Dgpu, design/gpu-device.md).
    pub const gpu_built = !std.mem.eql(u8, build_options.gpu, "none");

    /// Starts the GPU device's backend for a machine with `g`: GpuNotBuilt
    /// without one, or GpuUnavailable with the backend's reason in
    /// `conflict`.
    fn gpuInit(g: Gpu, conflict: ?*[]const u8) InitError!void {
        if (!gpu_built or web.enabled) return error.GpuNotBuilt;
        const S = struct {
            var why: [128]u8 = @splat(0);
        };
        if (h9_gpu_init(@intFromBool(g.low_power), &S.why, S.why.len) != 0) {
            if (conflict) |c| c.* = std.mem.sliceTo(&S.why, 0);
            return error.GpuUnavailable;
        }
    }

    /// Entropy from the machine's host (design/host-handles.md), for
    /// AT_RANDOM and /proc's uuids.
    fn entropy(m: *const Machine, buf: []u8) void {
        if (m.host.random) |r| r.fill(buf) else m.io.random(buf);
    }

    /// What closing the window does: a hangup, as for a closed terminal.
    const GfxClose = struct {
        signals: *Signals,
        io: std.Io,
        claim: gfx.Claim,

        fn close(ctx: *anyopaque) void {
            const g: *GfxClose = @ptrCast(@alignCast(ctx));
            g.signals.hangup(g.io);
        }
    };

    /// `Options.tmp_dir`'s default.
    pub const default_tmp_dir = if (builtin.os.tag == .windows) "C:\\Windows\\Temp" else "/tmp";

    pub fn deinit(m: *Machine) void {
        // A stuck process still uses the engine and the plan, so they're
        // leaked rather than freed under it.
        if (m.stuck) return;
        // The GPU device's connections are freed on their kprocs once the
        // guest closes them; the outermost machine waits for that, so the
        // process doesn't exit under a Vulkan device's teardown.
        if (gpu_built and !web.enabled and m.parent == null and m.plan.gpu != null) h9_gpu_quiesce(5000);
        if (m.gfx_claim) |cl| if (m.host.window) |w| w.release(cl) else gfx.release(cl);
        if (m.owns_dirs) handles.closeDirs(m.host);
        vclock.forget(m.engine);
        // The machine's System V segments and cached file pages go with
        // it: they're its engine's memory, which may go next, and no
        // later machine may find them (#375).
        lsysvshm.forget(m.engine);
        lpagecache.forget(m.engine);
        // A child gives its reservation back to its parent
        // (design/child-machines.md); childGone then lets the parent's
        // run end.
        if (m.parent) |pa| {
            m.dropSourcesLeaked();
            pa.job.m.quota.give(m.quota.limit);
        }
        m.backend.put();
        m.arena.deinit();
        m.gpa.destroy(m.arena);
    }

    /// The CPUs the machine may use, as /dev/sysstat lists them and
    /// `$NPROC` says: `--cpus`
    /// when given, else the host's CPU count, capped by the engine's vCPU
    /// limit.
    fn cpuCount(m: *const Machine) u32 {
        const host: u32 = @intCast(@min(std.Thread.getCpuCount() catch 1, std.math.maxInt(u32)));
        const want = m.plan.cpus orelse host;
        const max = m.engine.maxVcpus() catch want;
        return @max(1, @min(want, max));
    }

    /// Starts the machine's resolver when its plan resolves for the guest
    /// (design/linux-dns.md), forwarding to `Options.nameservers`. It's in
    /// the arena, so a stuck process that still asks for it finds its
    /// ports closed rather than freed memory.
    fn startResolver(m: *Machine) ?*resolver.Resolver {
        m.plan.dns = null;
        if (!m.plan.resolves or !resolver.supported) return null;
        const names = m.plan.names orelse return null;
        const a = m.arena.allocator();
        var servers: std.ArrayList(resolver.Server) = .empty;
        for (m.opts.nameservers) |ns| if (resolver.parseServer(ns)) |s| servers.append(a, s) catch return null;
        // Its sockets are the host's dialer's and listener's
        // (design/host-handles.md); a plan that resolves has a network,
        // so both are there.
        const dial = m.host.dial orelse return null;
        const listen = m.host.listen orelse return null;
        const r = a.create(resolver.Resolver) catch return null;
        r.* = .{ .gpa = m.gpa, .patterns = m.plan.net_allow, .names = names, .servers = servers.items, .dial = dial, .listen = listen };
        r.start() catch return null;
        m.plan.dns = r;
        return r;
    }

    /// Runs a program to completion. `argv[0]` is the program's name as it
    /// sees it.
    ///
    /// With a timeout in the policy, the process is stopped at the deadline:
    /// its vCPU is kicked and any blocking kernel call is interrupted, and
    /// it's killed with "h9: timeout". A console read waits in the kernel,
    /// so it's interrupted too, and the console's reader thread is stopped
    /// with `Stdio.in_cancel`. If a process is stuck in a host call that
    /// can't be interrupted, or `in` has no cancel and is blocked in a read,
    /// `run` returns after a short grace period anyway and the machine is
    /// left `stuck`: the
    /// engine, plan and run state are leaked rather than freed under the
    /// process, and the Machine itself may be dropped. The process can
    /// still touch `argv`, the program bytes, `Stdio` and the trace writer
    /// when its host call returns, so an embedder must keep those alive or
    /// exit, as the CLI does.
    pub fn run(m: *Machine, prog: Program, argv: []const []const u8) RunError!Status {
        if (m.stuck) return error.Stuck;
        m.root_changes = .{};
        m.out_of_memory = false;
        // The listeners are bound before anything runs, so one that can't
        // listen ends the run here (design/epoch-0/serve.md, "Flags").
        // The web host can't listen, so its build leaves serving out.
        const srv: ?*serve.Server = if (comptime web.enabled) blk: {
            // The page's ports are served with no listener
            // (design/epoch-0/port-streams.md).
            if (!m.opts.serve_ports) break :blk null;
            var len: usize = 0;
            break :blk serve.open(m.gpa, m.io, .{ .listens = &.{}, .ports = true, .trace = m.opts.trace }, &m.msg_buf, &len) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ServeFailed => {
                    m.err_msg = m.msg_buf[0..len];
                    return error.ServeFailed;
                },
            };
        } else if (m.opts.serve.len > 0) blk: {
            var len: usize = 0;
            const s = serve.open(m.gpa, m.io, .{
                .listens = m.opts.serve,
                .token = m.opts.serve_token,
                .origins = m.opts.serve_origins,
                .trace = m.opts.trace,
            }, &m.msg_buf, &len) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ServeFailed => {
                    m.err_msg = m.msg_buf[0..len];
                    return error.ServeFailed;
                },
            };
            const a = m.arena.allocator();
            const addrs = a.alloc([]const u8, s.serving().len) catch {
                s.close();
                return error.OutOfMemory;
            };
            for (addrs, s.serving()) |*d, src| d.* = a.dupe(u8, src) catch {
                s.close();
                return error.OutOfMemory;
            };
            m.serve_addrs = addrs;
            // A port the host picked is printed, so a caller can find it.
            for (m.opts.serve, addrs) |l, b| if (l.port() == 0) {
                m.opts.stdio.err.print("serve: {s}\n", .{b}) catch {};
                m.opts.stdio.err.flush() catch {};
            };
            break :blk s;
        } else null;
        defer if (srv) |s| s.close();
        // The machine's resolver, while it runs (design/linux-dns.md).
        // Without one, port 53 is refused.
        const dns = m.startResolver();
        defer if (dns) |r| r.stop();
        // Heap-allocated, with its own copy of the machine, so a stuck
        // process never refers to the caller's Machine.
        // The guest's console is the host's (design/host-handles.md): an
        // embedder's host's, or `Options.stdio` as it is for this run,
        // since an embedder may change it between runs.
        const given_console = if (m.opts.host) |h| h.console else null;
        m.host.console = given_console orelse m.opts.stdio;
        if (m.plan.host) |h| @constCast(h).console = m.host.console;
        const sc = m.host.console.?;
        const job = try m.gpa.create(Job);
        job.* = .{ .m = undefined, .mc = m.*, .prog = prog, .argv = argv, .con = .{ .in = null, .out = sc.out, .err = sc.err, .raw = sc.raw }, .srv = srv, .parent_job = if (m.parent) |pa| pa.job else null };
        // Host ptys can be asked for from here; the pty server takes them
        // once the namespace is built. Every process has exited (or is
        // stuck) by the time `end` fails the rest.
        const ptys: ?*Ptys = if (comptime no_threads) null else m.opts.ptys;
        if (ptys) |ps| ps.begin();
        defer if (ptys) |ps| ps.end();
        if (srv) |s| s.cfg.trace_lock = &job.trace_lock;
        job.ncpu = m.cpuCount();
        kern.setNoteKick(Proc.noteKick);
        kern.setProcStatus(Proc.status);
        kern.setProcThreads(Proc.threads);
        kern.setWantChld(Proc.wantChld);
        kern.setProcSegment(Proc.segments);
        kern.setStopKick(Proc.stopKick);
        kern.setProcDebug(Proc.debug);
        kc.setGen(linuxGen);
        kc.setPtySig(ptySig);
        job.start_ns = kern.monoNs();
        job.m = &job.mc;
        job.pages = .{ .ctx = job, .alloc = Job.allocPages, .free = Job.freePages };
        job.mc.err_msg = "";
        job.con_id = kern.addConsole(&job.con) catch |e| {
            m.gpa.destroy(job);
            return e;
        };
        if (sc.in) |src| {
            job.con_in = .{ .io = m.io, .src = src, .cancel = sc.in_cancel, .id = job.con_id, .wake = kern.wakeConsole };
            job.con.in = &job.con_in.?;
        }
        // The run's kernel (design/kernel-port.md): its processes, note
        // groups, #s board and /proc are this run's alone.
        const kernel = kern.Kernel.init(m.gpa, &m.host) catch |e| {
            kern.removeConsole(job.con_id);
            m.gpa.destroy(job);
            return e;
        };
        job.kernel = kernel;
        const first = job.newProc(.program) catch |e| {
            kernel.deinit();
            kern.removeConsole(job.con_id);
            m.gpa.destroy(job);
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                // The cap is at least 1, but a child machine's parent's
                // processes count too (design/child-machines.md).
                error.TooManyProcs => m.fail("too many processes: the parent's --pids is reached", .{}),
            };
        };
        // Its processes run on executors (design/scheduler.md), where the
        // engine has them.
        if (executor.enabled and executor.usable(m.engine.kind())) {
            job.sched = executor.Sched.create(m.gpa, m.io, m.engine, job.ncpu, .{ .thread_init = Job.threadInit, .init_ctx = job }) catch |e| {
                job.dropProc(first);
                kernel.deinit();
                kern.removeConsole(job.con_id);
                job.procs.deinit(m.gpa);
                m.gpa.destroy(job);
                return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => error.Kern,
                };
            };
            kernel.setScheduler(job.sched.?, executor.Sched.startC);
        }
        kernel.spawn("h9", Proc, firstMain, first) catch |e| {
            if (job.sched) |s| _ = s.shutdown(grace_ms);
            job.dropProc(first);
            kernel.deinit();
            kern.removeConsole(job.con_id);
            job.procs.deinit(m.gpa);
            m.gpa.destroy(job);
            return e;
        };

        const timed_out = job.waitFirst();
        // A machine that's ending doesn't redial: a 9P2000.L.Z mount whose
        // host stream drops as the processes stop would run its credential
        // helper and dial again for nothing, maybe still at it as h9 exits.
        hstream.unregisterHost(kernel);
        // The machine ends with its first process: any others are stopped,
        // as at a timeout.
        job.stopAll();
        if (!job.waitAll()) {
            // The executors stay for what's stuck, with the Job.
            if (job.sched) |s| _ = s.shutdown(0);
            m.stuck = true;
            m.root_changes = job.rootChanges();
            m.out_of_memory = job.out_of_memory.load(.acquire);
            kern.removeConsole(job.con_id);
            job.con.reset();
            return .{ .killed = if (timed_out) timeout_note else stopped_note };
        }
        // Children never outlive the machine that started them
        // (design/child-machines.md), and use its pool and engine.
        if (!job.endChildren()) {
            m.stuck = true;
            m.root_changes = job.rootChanges();
            kern.removeConsole(job.con_id);
            job.con.reset();
            return .{ .killed = if (timed_out) timeout_note else stopped_note };
        }
        kern.removeConsole(job.con_id);
        job.con.reset();
        m.root_changes = job.rootChanges();
        m.out_of_memory = job.out_of_memory.load(.acquire);
        if (job.sched) |s| if (!s.shutdown(grace_ms)) {
            m.stuck = true;
            return .{ .killed = if (timed_out) timeout_note else stopped_note };
        };
        if (job.mach.load(.acquire)) |mc| {
            hidx.unregister(@intFromPtr(mc));
            _ = hstream.waitConnects(@intFromPtr(mc), grace_ms);
            // An #ℓ reader on an embedder's descriptor (design/epoch-0/fd-mounts.md)
            // must be gone before the next run uses it, or it can take that
            // run's replies, and the run waits for them until it times out.
            // The #ι conversation above it closes it from its own kproc,
            // which can still be ending after the processes have exited.
            _ = waitDotlReaders(m.io, mc, grace_ms);
            mc.put();
        }
        kernel.deinit();
        // The static trees the run's mounts served, now nothing dials them.
        if (comptime !no_threads) for (job.mc.static_servers.items) |sv| sv.stop();
        job.mc.static_servers.deinit(m.gpa);
        // No process reads the console now. A reader thread still in a
        // host read that can't be cancelled keeps the Job, leaked.
        const freed = if (job.con_in) |*in| in.stop(grace_ms) else true;
        if (!freed) m.stuck = true;
        defer if (freed) {
            job.procs.deinit(m.gpa);
            m.gpa.destroy(job);
        };
        if (timed_out) return .{ .killed = timeout_note };
        m.err_msg = m.copyOut(job.mc.err_msg);
        const st = job.result catch |e| return e;
        return switch (st) {
            .exited => |t| .{ .exited = m.copyOut(t) },
            .killed => |t| .{ .killed = m.copyOut(t) },
        };
    }

    fn copyOut(m: *Machine, t: []const u8) []const u8 {
        const n = @min(t.len, m.out_buf.len);
        @memmove(m.out_buf[0..n], t[0..n]);
        return m.out_buf[0..n];
    }

    const timeout_note = "h9: timeout";
    const stopped_note = "h9: machine stopped";
    const grace_ms = 500;
    /// How long, past `grace_ms`, the machine waits for processes that
    /// are only tearing down.
    const teardown_ms = 30_000;
    /// How long processes have to handle `hangup` (at a timeout, a closed
    /// terminal or SIGTERM) before the machine is torn down. Shorter than
    /// the 5 s Windows gives a console process after CTRL_CLOSE_EVENT.
    const hangup_grace_ms = 2000;

    /// One run of the machine: its process tree and console.
    const Job = struct {
        /// Points at `mc`.
        m: *Machine,
        mc: Machine,
        /// The machine's pages for `#O` overlays: ephemeral files count
        /// against `--memory` (design/epoch-0/ephemeral-writes.md).
        pages: kern.Pages = undefined,
        prog: Program,
        argv: []const []const u8,
        con: kern.Console,
        con_id: u32 = 0,
        /// The console's input, when Stdio has one.
        con_in: ?consin.ConsoleInput = null,
        /// The first process's outcome, set before `first_done`.
        result: RunError!Status = error.Kern,
        first_done: std.Io.Event = .unset,
        /// The run's kernel; `run` deinits it once every process has
        /// ended (and leaks it with the rest when one is stuck).
        kernel: ?*kern.Kernel = null,
        /// The kernel's machine, set by the first process once it's a
        /// kernel process, for posting host-side notes. `run` releases it.
        mach: std.atomic.Value(?*kern.Mach) = .init(null),
        /// Bumped when `first_done` is set, so `run` can wait on one
        /// futex for it and for `Signals`.
        wake: std.atomic.Value(u32) = .init(0),
        /// Set when the last process has exited.
        all_done: std.Io.Event = .unset,
        timed_out: std.atomic.Value(bool) = .init(false),
        /// Set when a Linux process was killed for a page past --memory.
        out_of_memory: std.atomic.Value(bool) = .init(false),
        /// Set to end every process; exit loops check it after every exit.
        stopping: std.atomic.Value(bool) = .init(false),
        /// The executors its processes run on (design/scheduler.md), or
        /// null on the web host, whose processes are tasks on its one.
        sched: ?*executor.Sched = null,
        /// Guards `procs`, `next_pid` and each Proc's `kproc` and `lease`,
        /// and `bridges`.
        lock: std.atomic.Mutex = .unlocked,
        /// The window consoles' bridges (design/linux-window-tty.md), a
        /// list through `Bridge.next`. Each takes itself off as it ends.
        bridges: ?*Bridge = null,
        /// Live processes. A process is only made by a live one, so once
        /// this is empty it stays empty.
        procs: std.ArrayList(*Proc) = .empty,
        next_pid: u32 = 1,
        /// Of `procs`: the program's, which `--pids` caps. The server Proc
        /// isn't counted (design/epoch-0/kernel-serve.md, "Caps").
        n_program: u32 = 0,
        /// The listeners, with `--serve` (design/epoch-0/serve.md).
        srv: ?*serve.Server = null,
        trace_lock: std.atomic.Mutex = .unlocked,
        /// A child machine's parent's run (design/child-machines.md),
        /// whose `--pids` its processes count against too.
        parent_job: ?*Job = null,
        /// The child machines this run has started that haven't ended.
        kids: std.atomic.Value(u32) = .init(0),
        /// The CPUs /dev/sysstat lists (design/epoch-0/go-compat.md).
        ncpu: u32 = 1,
        /// When the run started, for /proc/uptime.
        start_ns: i64 = 0,
        /// The guest's changes to the root's overlay, reported by #O once
        /// the namespace is built. Guarded by `changes_lock`.
        changes: RootChanges = .{},
        changes_lock: std.atomic.Mutex = .unlocked,
        /// `$home` relative to the root, `usr/<user>`, for `changes`.
        home_buf: [96]u8 = undefined,
        home: []const u8 = "",
        track: kern.OverlayTrack = undefined,

        fn rootChanged(ctx: *anyopaque, path: []const u8) void {
            const j: *Job = @ptrCast(@alignCast(ctx));
            while (!j.changes_lock.tryLock()) std.atomic.spinLoopHint();
            defer j.changes_lock.unlock();
            j.changes.note(path, j.home);
        }

        fn rootChanges(j: *Job) RootChanges {
            while (!j.changes_lock.tryLock()) std.atomic.spinLoopHint();
            defer j.changes_lock.unlock();
            return j.changes;
        }

        fn allocPages(ctx: *anyopaque, n: usize) ?[*]u8 {
            const j: *Job = @ptrCast(@alignCast(ctx));
            const mem = j.m.engine.allocPages(n / engine.page_size) catch return null;
            return mem.ptr;
        }

        fn freePages(ctx: *anyopaque, p: [*]u8, n: usize) void {
            const j: *Job = @ptrCast(@alignCast(ctx));
            const a: [*]align(engine.page_size) u8 = @alignCast(p);
            j.m.engine.freePages(a[0..n]);
        }

        fn lockSpin(j: *Job) void {
            while (!j.lock.tryLock()) std.atomic.spinLoopHint();
        }

        /// Wakes `run` to look at `first_done` again.
        fn wakeRun(j: *Job) void {
            _ = j.wake.fetchAdd(1, .release);
            j.m.io.futexWake(u32, &j.wake.raw, 1);
            if (j.m.opts.signals) |s| {
                _ = s.seq.fetchAdd(1, .release);
                j.m.io.futexWake(u32, &s.seq.raw, 1);
            }
        }

        /// The engine's `LostHook`: address space `as` has lost its
        /// backing (a sud stub killed from outside h9), so every process
        /// in it is killed, as by SIGKILL. A process blocked in a system
        /// call is interrupted by the note; one running guest code finds
        /// its run failed (`runLoop`). Runs on the engine's thread.
        fn spaceLost(ctx: *anyopaque, as: engine.AddressSpace) void {
            const j: *Job = @ptrCast(@alignCast(ctx));
            const mc = j.mach.load(.acquire) orelse return;
            // A Linux process's threads and vfork children share a space:
            // at most a stub's threads, since each runs on one.
            var pids: [512]u32 = undefined;
            var n: usize = 0;
            {
                j.lockSpin();
                defer j.lock.unlock();
                for (j.procs.items) |q| {
                    const qa = q.as orelse continue;
                    if (n == pids.len) break;
                    if (std.meta.eql(qa, as)) {
                        pids[n] = q.pid;
                        n += 1;
                    }
                }
            }
            // Outside the job's lock, which the note's kick takes.
            for (pids[0..n]) |pid| _ = mc.postPid(pid, "kill");
        }

        /// Posts a host-side note, if the first process has started.
        /// Returns whether the note reached a process.
        fn post(j: *Job, to: kern.Mach.To, msg: [*:0]const u8) bool {
            const mc = j.mach.load(.acquire) orelse return false;
            return mc.post(to, msg) > 0;
        }

        /// Whose a new process is: the program's, or serving's: the server
        /// Proc (design/epoch-0/serve.md), which runs no guest code.
        const Owner = enum { program, serving };

        /// Allocates and registers a process with the next pid. Fails with
        /// TooManyProcs at the policy's `--pids` cap, which only the
        /// program's processes are counted against
        /// (design/epoch-0/kernel-serve.md, "Caps").
        fn newProc(j: *Job, owner: Owner) error{ OutOfMemory, TooManyProcs }!*Proc {
            const gpa = j.m.gpa;
            const p = try gpa.create(Proc);
            errdefer gpa.destroy(p);
            j.lockSpin();
            defer j.lock.unlock();
            if (owner == .program) {
                if (j.m.plan.pids) |cap| if (j.n_program >= cap) return error.TooManyProcs;
                if (!j.takeAncestors()) return error.TooManyProcs;
            }
            errdefer if (owner == .program) j.giveAncestors(null);
            try j.procs.append(gpa, p);
            if (owner == .program) j.n_program += 1;
            p.* = .{ .job = j, .pid = j.next_pid, .serving = owner == .serving };
            j.next_pid += 1;
            return p;
        }

        /// Unregisters and frees a process that never ran.
        fn dropProc(j: *Job, p: *Proc) void {
            j.lockSpin();
            for (j.procs.items, 0..) |q, i| if (q == p) {
                _ = j.procs.swapRemove(i);
                break;
            };
            j.uncount(p);
            j.lock.unlock();
            j.m.gpa.destroy(p);
        }

        /// Takes a leaving process out of the counts. Called with `lock`
        /// held.
        /// An executor's host thread, set up for the machine: devfs
        /// checks its accesses against the plan, as a process's thread's.
        fn threadInit(ctx: ?*anyopaque) void {
            const j: *Job = @ptrCast(@alignCast(ctx.?));
            kern.setPlan(&j.m.plan);
            kern.setPages(&j.pages);
            kern.setCpus(j.ncpu);
        }

        fn uncount(j: *Job, p: *Proc) void {
            if (p.serving) return;
            j.n_program -= 1;
            j.giveAncestors(null);
        }

        /// Counts a new process against each ancestor's `--pids`
        /// (design/child-machines.md), or none if one is full.
        fn takeAncestors(j: *Job) bool {
            var a = j.parent_job;
            while (a) |q| : (a = q.parent_job) {
                q.lockSpin();
                const full = if (q.m.plan.pids) |cap| q.n_program >= cap else false;
                if (!full) q.n_program += 1;
                q.lock.unlock();
                if (full) {
                    j.giveAncestors(q);
                    return false;
                }
            }
            return true;
        }

        /// Takes a process out of the ancestors' counts, up to `upto`.
        fn giveAncestors(j: *Job, upto: ?*Job) void {
            var a = j.parent_job;
            while (a) |q| : (a = q.parent_job) {
                if (q == upto) return;
                q.lockSpin();
                q.n_program -= 1;
                q.lock.unlock();
            }
        }

        /// Stops the run's child machines and waits for them to end.
        /// Returns false if some are stuck.
        fn endChildren(j: *Job) bool {
            if (j.kids.load(.acquire) == 0) return true;
            child.stopAll(@intFromPtr(j));
            var waited: u32 = 0;
            while (true) {
                const n = j.kids.load(.acquire);
                if (n == 0) return true;
                if (waited >= grace_ms + teardown_ms) return false;
                j.m.io.futexWaitTimeout(u32, &j.kids.raw, n, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
                waited += 10;
            }
        }

        /// Waits for the first process to exit, delivering host signals
        /// meanwhile. At the timeout or a hangup, posts `hangup` to every
        /// process and gives them `hangup_grace_ms` to finish before the
        /// teardown. Returns whether the run reached its timeout.
        fn waitFirst(j: *Job) bool {
            const m = j.m;
            const io = m.io;
            const sig = m.opts.signals;
            const futex = if (sig) |s| &s.seq.raw else &j.wake.raw;
            var deadline: ?std.Io.Timestamp = if (m.plan.timeout_ns) |ns| std.Io.Timestamp.now(io, .awake).addDuration(.fromNanoseconds(ns)) else null;
            var hung_up = false;
            while (true) {
                const seq = @atomicLoad(u32, futex, .acquire);
                if (j.first_done.isSet()) break;
                // A note sent before the first process is up reaches
                // nobody: it stays pending, and is tried again shortly.
                var held: u8 = 0;
                if (sig) |s| {
                    const bits = s.pending.swap(0, .acq_rel);
                    if (bits & Signals.stop_bit != 0) break;
                    if (bits & Signals.interrupt_bit != 0 and !j.post(.foreground, "interrupt")) held |= Signals.interrupt_bit;
                    if (bits & Signals.note_bit != 0) {
                        var nb: [kern.ERRMAX]u8 = undefined;
                        while (!s.note_lock.tryLock()) std.atomic.spinLoopHint();
                        const msg = std.fmt.bufPrintSentinel(&nb, "{s}", .{s.note_buf[0..s.note_len]}, 0) catch "interrupt";
                        s.note_lock.unlock();
                        if (!j.post(.foreground, msg)) held |= Signals.note_bit;
                    }
                    if (bits & Signals.hangup_bit != 0 and !hung_up) {
                        hung_up = true;
                        _ = j.post(.all, "hangup");
                        deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(hangup_grace_ms));
                    }
                    if (held != 0) _ = s.pending.fetchOr(held, .acq_rel);
                }
                const retry: std.Io.Duration = .fromMilliseconds(10);
                const d = deadline orelse {
                    if (held != 0) {
                        io.futexWaitTimeout(u32, futex, seq, .{ .duration = .{ .raw = retry, .clock = .awake } }) catch {};
                    } else io.futexWaitUncancelable(u32, futex, seq);
                    continue;
                };
                const left = std.Io.Timestamp.now(io, .awake).durationTo(d);
                if (left.nanoseconds > 0) {
                    const wait = if (held != 0 and left.nanoseconds > retry.nanoseconds) retry else left;
                    io.futexWaitTimeout(u32, futex, seq, .{ .duration = .{ .raw = wait, .clock = .awake } }) catch {};
                    continue;
                }
                // The grace period after a hangup is over.
                if (hung_up) break;
                // The timeout: hangup first, then the grace period.
                hung_up = true;
                j.timed_out.store(true, .release);
                _ = j.post(.all, "hangup");
                deadline = std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(hangup_grace_ms));
            }
            return j.timed_out.load(.acquire);
        }

        /// Stops every process: kicks vCPUs and interrupts blocking
        /// kernel calls. Safe from any thread.
        fn stopAll(j: *Job) void {
            j.stopping.store(true, .release);
            if (j.srv) |s| s.stop();
            j.lockSpin();
            defer j.lock.unlock();
            for (j.procs.items) |p| {
                if (p.lease) |l| l.kick();
                if (p.kproc) |k| kern.interrupt(k);
            }
        }

        /// Waits for every process to exit after `stopAll`, kicking again
        /// for a grace period. Returns false if some are stuck.
        fn waitAll(j: *Job) bool {
            var waited: u32 = 0;
            while (waited < grace_ms) : (waited += 10) {
                const tick: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(10), .clock = .awake };
                if (j.all_done.waitTimeout(j.m.io, .{ .duration = tick })) |_| return true else |_| j.stopAll();
            }
            // Processes already tearing down aren't stuck, only slow: an
            // hcpu engine with thousands of regions takes seconds to
            // close. Wait for those, up to a bound.
            while (waited < teardown_ms and j.allExiting()) : (waited += 10) {
                const tick: std.Io.Clock.Duration = .{ .raw = .fromMilliseconds(10), .clock = .awake };
                if (j.all_done.waitTimeout(j.m.io, .{ .duration = tick })) |_| return true else |_| {}
            }
            return j.all_done.isSet();
        }

        fn allExiting(j: *Job) bool {
            j.lockSpin();
            defer j.lock.unlock();
            for (j.procs.items) |p| if (!p.exiting) return false;
            return true;
        }
    };

    /// One guest process: a kernel process with its own host thread, an
    /// address space and segments, and a vCPU while it runs.
    const Proc = struct {
        job: *Job,
        /// Machine-local pid.
        pid: u32,
        /// The server Proc (design/epoch-0/serve.md), not counted against
        /// `--pids`.
        serving: bool = false,
        /// For a host pty's control and reader processes: the pair, and
        /// (for the reader) the master's fd.
        pty: ?*Pty = null,
        pty_fd: u31 = 0,
        /// For a window console bridge's processes, the bridge.
        bridge: ?*Bridge = null,
        /// Set on the process's own thread; guarded by `job.lock`.
        kproc: ?*kern.Proc = null,
        /// How it runs guest code, while it does.
        lease: ?*executor.Lease = null,
        lease_store: executor.Lease = undefined,
        as: ?engine.AddressSpace = null,
        /// A 9front process's memory: its segments, as mappings in the
        /// kernel's Mms (src/segment.zig), mapped into `as`. Swapped by
        /// exec under `dbg_lock`.
        space: ?segment.Space = null,
        sys: syscall.Process = undefined,
        /// Registers to start from.
        ureg: engine.Ureg = undefined,
        extra: engine.Extra = .{ .arm64 = .{} },
        /// The Tos address, for the pid at fork.
        tos: u64 = 0,
        /// The a.out, for symbolizing faults in the trace.
        image: ?[]u8 = null,
        msg_buf: [256]u8 = undefined,
        /// Set under `job.lock` once the process is tearing down
        /// (`Job.waitAll`).
        exiting: bool = false,
        /// Set when a note may be waiting: by the kernel's kick hook when a
        /// note is posted to the process, and after noted. The exit loop
        /// checks it before each run.
        note_flag: std.atomic.Value(bool) = .init(false),
        /// The guest address of the Ureg saved for the note handler, or 0
        /// (9front's noteureg); the word under each saved Ureg holds the
        /// one before it.
        noteureg: u64 = 0,
        /// The FP/SIMD state when the handler was entered, which noted
        /// restores (9front's fpunotify and fpunoted).
        note_extra: ?engine.Extra = null,
        /// Set in an rfork child: its notes wait until it has made a
        /// syscall or taken a fault (or `fork_hold_ms` has passed). 9front's
        /// child enters user mode through forkret, which doesn't deliver
        /// notes, so a note posted to it before then waits for a trap.
        /// h9's child joins its note group before its thread first runs,
        /// which under load is a while, and a note delivered at its first
        /// run, or at a kick a few instructions in, ran the handler on the
        /// parent's state. A Go program's child keeps the parent's g in
        /// its copy of the stack until tstart_plan9 sets its own, so the
        /// handler used the parent's M and gsignal stack, alongside the
        /// parent's own handler for the same Ctrl-C.
        fork_hold: bool = false,
        /// For /proc/n/status: the syscall being served plus 1, or 0 while
        /// running guest code, and the mapped memory in KiB.
        in_sys: web.Atomic(u64) = .init(0),
        mem_kb: web.Atomic(u64) = .init(0),
        /// The Linux ABI's state, while the process runs a Linux
        /// binary (design/epoch-0/linux-personality.md). Its Mm owns `as`.
        lx: ?*lsys.Process = null,
        /// Set in a vfork child: its parent waits on it until the child
        /// execs or exits.
        vfork_done: ?*executor.Event = null,
        /// A 9front process's Linux process group, kept from the Linux
        /// program that exec'd it (or its rfork parent), so that a signal
        /// to the group reaches it and the 9front processes it starts, and
        /// a Linux program it execs stays in the group. 0 when it has
        /// none: its group is then its own pid, as linuxPgid says.
        pgid: u32 = 0,
        /// Set by the stop kick hook when a debugger asks the process to
        /// stop, so the exit loop asks the kernel at its next stop point.
        stop_flag: std.atomic.Value(bool) = .init(false),
        /// Debugging state (design/epoch-0/self-host.md), guarded by
        /// `dbg_lock`, which /proc/n/mem, regs and fpregs take on the
        /// reading thread. It also guards `as` against exec swapping it.
        dbg_lock: std.atomic.Mutex = .unlocked,
        /// The registers at the last syscall entry, or at the stop while
        /// `dbg_stopped`; /proc/n/regs serves them in a syscall
        /// (`in_sys`) or stopped, as 9front serves its dbgreg.
        dbg_ureg: engine.Ureg = undefined,
        /// The FP registers while `dbg_stopped`.
        dbg_extra: engine.Extra = undefined,
        dbg_stopped: bool = false,
        /// A debugger wrote `dbg_ureg` or `dbg_extra` while stopped.
        dbg_ureg_set: bool = false,
        dbg_extra_set: bool = false,

        fn dbgLock(p: *Proc) void {
            while (!p.dbg_lock.tryLock()) std.atomic.spinLoopHint();
        }

        fn noteMem(p: *Proc) void {
            const n = if (p.lx) |l| l.mm.bytes() else if (p.space) |*s| s.bytes() else 0;
            p.mem_kb.store(n / 1024, .release);
        }

        /// Wakes a vfork parent.
        fn vforkRelease(p: *Proc) void {
            if (p.vfork_done) |ev| {
                p.vfork_done = null;
                ev.set(p.job.m.io);
            }
        }

        /// Drops the Linux state and its address space.
        fn dropLinux(p: *Proc) void {
            const l = p.lx orelse return;
            p.job.lockSpin();
            p.lx = null;
            p.job.lock.unlock();
            const m = l.mm;
            l.deinit();
            p.job.m.gpa.destroy(l);
            m.put();
            p.as = null;
        }

        /// The kernel's hook for /proc/n/segment. Runs on the reading
        /// thread.
        fn segments(aux: ?*anyopaque, buf: [*]u8, n: c_int) callconv(.c) c_int {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return 0));
            p.dbgLock();
            defer p.dbg_lock.unlock();
            const s = if (p.space) |*sp| sp else return 0;
            return @intCast(s.segmentText(buf[0..@intCast(n)]));
        }

        /// The kernel's hook for /proc/n/status: the state, as 9front's
        /// psstate (the syscall's name, capitalized, or Running), and the
        /// memory. Runs on the reading thread.
        fn status(aux: ?*anyopaque, buf: [*]u8, n: c_int, mem: *c_uint) callconv(.c) void {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return));
            mem.* = @truncate(p.mem_kb.load(.acquire));
            const out = buf[0..@intCast(n)];
            const nr = p.in_sys.load(.acquire);
            var name: []const u8 = "Running";
            if (nr != 0) name = std.enums.tagName(syscall.Nr, @fromBackingInt(@intCast(nr - 1))) orelse "Syscall";
            const len = @min(name.len, out.len - 1);
            @memcpy(out[0..len], name[0..len]);
            if (nr != 0 and len > 0) out[0] = std.ascii.toUpper(out[0]);
            out[len] = 0;
        }

        /// The kernel's hook for Linux's /proc/n/status: the thread group
        /// and its size (design/epoch-0/linux-threads.md).
        fn threads(aux: ?*anyopaque, tgid: *c_uint, n: *c_uint) callconv(.c) void {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return));
            p.job.lockSpin();
            defer p.job.lock.unlock();
            const l = p.lx orelse return;
            tgid.* = @intCast(l.tgid());
            n.* = @intCast(l.g.count());
        }

        /// A Linux parent gets SIGCHLD when a child exits, unless it
        /// ignores it.
        fn wantChld(aux: ?*anyopaque) callconv(.c) c_int {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return 0));
            const l = p.lx orelse return 0;
            return @intFromBool(lsys.load64(&l.sig.actions[lsig.SIGCHLD].handler) != lsig.SIG_IGN);
        }

        fn setKproc(p: *Proc) void {
            {
                p.job.lockSpin();
                defer p.job.lock.unlock();
                p.kproc = kern.self();
            }
            // From now on a note posted to the process kicks it; one posted
            // before (to a child just forked, say) is caught here.
            kern.setAux(p);
            if (kern.notePending()) p.note_flag.store(true, .release);
        }

        /// The kernel's hook for a note posted to process `aux`: flags it,
        /// and kicks its vCPU if it's running guest code, so the exit loop
        /// delivers the note. Runs on the posting thread.
        fn noteKick(aux: ?*anyopaque) callconv(.c) void {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return));
            p.note_flag.store(true, .release);
            p.job.lockSpin();
            defer p.job.lock.unlock();
            if (p.lease) |l| l.kick();
        }

        /// The kernel's hook for ctl stop and startstop: flags process
        /// `aux` to check for a stop request, and kicks it out of guest
        /// code. Runs on the debugger's thread, as `noteKick` does.
        fn stopKick(aux: ?*anyopaque) callconv(.c) void {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return));
            p.stop_flag.store(true, .release);
            p.job.lockSpin();
            defer p.job.lock.unlock();
            if (p.lease) |l| l.kick();
        }

        /// The kernel's hook for /proc/n/mem, regs and fpregs. Runs on the
        /// reading or writing thread with the target's note lock held,
        /// and only while it's set as `aux`, so the Proc is alive.
        fn debug(aux: ?*anyopaque, file: c_int, write: c_int, off: u64, buf: ?*anyopaque, n: c_long) callconv(.c) c_long {
            const p: *Proc = @ptrCast(@alignCast(aux orelse return 0));
            const b: [*]u8 = @ptrCast(buf orelse return 0);
            const data = b[0..@intCast(@max(n, 0))];
            p.dbgLock();
            defer p.dbg_lock.unlock();
            const r: kern.DebugError!usize = switch (@as(kern.DebugFile, @fromBackingInt(@intCast(file)))) {
                .mem => p.memIo(off, data, write != 0),
                .regs => p.regsIo(off, data, write != 0),
                .fpregs => p.fpregsIo(off, data, write != 0),
            };
            return if (r) |got| @intCast(got) else |e| kern.debugCode(e);
        }

        /// /proc/n/mem: the process's memory at `addr`, as 9front's
        /// procctlmemio, through its mappings, so only what's mapped
        /// there, a page at a time. A write goes in whatever the mapping
        /// allows, text included, into the process's own copy of a page a
        /// fork shares (9front's txt2data, by copy-on-write), and then
        /// makes its vCPU fetch the new code. Called with `dbg_lock` held.
        fn memIo(p: *Proc, addr: u64, data: []u8, write: bool) kern.DebugError!usize {
            if (p.lx != null) return p.memIoAs(addr, data, write);
            const as = p.as orelse return error.BadAddress;
            const sp = if (p.space) |*s| s else return error.BadAddress;
            var done: usize = 0;
            while (done < data.len) {
                const va = addr +% done;
                if (va < addr) break;
                const chunk = @min(data.len - done, engine.page_size - va % engine.page_size);
                const piece = data[done..][0..chunk];
                const mm = sp.mmFor(va);
                if (!mm.mapped(va)) break;
                if (write) {
                    mm.hostWrite(va, piece) catch |e| return if (e == error.NoSpace) error.NoMemory else error.BadAddress;
                } else {
                    sp.read(va, piece) catch break;
                }
                done += chunk;
            }
            if (done == 0 and data.len > 0) return error.BadAddress;
            if (write) as.codeChanged(addr, done);
            return done;
        }

        /// /proc/n/mem for a Linux process, through its address space,
        /// so only what's mapped there.
        fn memIoAs(p: *Proc, addr: u64, data: []u8, write: bool) kern.DebugError!usize {
            const as = p.as orelse return error.BadAddress;
            var done: usize = 0;
            while (done < data.len) {
                const va = addr +% done;
                if (va < addr) break;
                const chunk = @min(data.len - done, engine.page_size - va % engine.page_size);
                if (!as.copy(va, data[done..][0..chunk], if (write) .write else .read)) break;
                done += chunk;
            }
            if (done == 0 and data.len > 0) return error.BadAddress;
            return done;
        }

        /// /proc/n/regs: the saved Ureg, in a syscall or stopped. A write
        /// (only while stopped) goes through the architecture's sanitize,
        /// as noted's does, so it can't set privileged state.
        fn regsIo(p: *Proc, off: u64, data: []u8, write: bool) kern.DebugError!usize {
            if (!p.dbg_stopped and p.in_sys.load(.acquire) == 0) return error.NoRegs;
            const cur = p.dbg_ureg.bytes();
            if (off >= cur.len) return 0;
            const o: usize = @intCast(off);
            const n = @min(data.len, cur.len - o);
            if (!write) {
                @memcpy(data[0..n], cur[o..][0..n]);
                return n;
            }
            var tmp: [@sizeOf(engine.Ureg)]u8 = undefined;
            @memcpy(tmp[0..cur.len], cur);
            @memcpy(tmp[o..][0..n], data[0..n]);
            p.dbg_ureg = p.dbg_ureg.restored(tmp[0..cur.len]);
            p.dbg_ureg_set = true;
            return n;
        }

        /// /proc/n/fpregs: the FP registers in 9front's FPsave layout,
        /// while stopped.
        fn fpregsIo(p: *Proc, off: u64, data: []u8, write: bool) kern.DebugError!usize {
            if (!p.dbg_stopped) return error.NoRegs;
            var buf: [fpsave_max]u8 = undefined;
            const img = fpsave(&p.dbg_extra, &buf);
            if (off >= img.len) return 0;
            const o: usize = @intCast(off);
            const n = @min(data.len, img.len - o);
            if (!write) {
                @memcpy(data[0..n], img[o..][0..n]);
                return n;
            }
            @memcpy(img[o..][0..n], data[0..n]);
            setFpsave(&p.dbg_extra, img);
            p.dbg_extra_set = true;
            return n;
        }

        fn setLease(p: *Proc, l: ?*executor.Lease) void {
            p.job.lockSpin();
            defer p.job.lock.unlock();
            p.lease = l;
        }

        fn initSys(p: *Proc) void {
            const m = p.job.m;
            p.sys = .{
                .pid = p.pid,
                .gpa = m.gpa,
                .engine = m.engine,
                .as = p.as.?,
                .space = &p.space.?,
                .io = m.io,
                .trace = m.opts.trace,
                .trace_lock = &p.job.trace_lock,
            };
        }

        /// Copies a note into the process's message buffer, for its status.
        fn keepNote(p: *Proc, msg: *const [kern.ERRMAX]u8) []const u8 {
            const t = std.mem.sliceTo(msg, 0);
            @memcpy(p.msg_buf[0..t.len], t);
            return p.msg_buf[0..t.len];
        }

        fn keepImage(p: *Proc, bytes: []const u8) void {
            if (p.image) |old| p.job.m.gpa.free(old);
            p.image = if (p.job.m.opts.trace != null) p.job.m.gpa.dupe(u8, bytes) catch null else null;
        }

        /// Frees the process and unregisters it. Called last on its thread;
        /// the job may be gone once it returns.
        fn exit(p: *Proc) void {
            const j = p.job;
            const gpa = j.m.gpa;
            const io = j.m.io;
            j.lockSpin();
            p.exiting = true;
            j.lock.unlock();
            // No kick hook may run on the Proc once it's freed.
            kern.setAux(null);
            if (p.lease) |l| {
                p.setLease(null);
                l.release();
            }
            p.vforkRelease();
            if (p.lx != null) {
                p.dropLinux();
            } else if (p.as) |as| {
                if (p.space) |*s| s.release(as);
                p.space = null;
                as.destroy();
            }
            // The namespace and fds can hold overlays, whose pages are the
            // machine's: they go now, not after the machine stops waiting.
            // After the memory, since the last unmap of a shared file
            // mapping writes it back by path, through the namespace.
            kern.release();
            if (p.image) |b| gpa.free(b);
            j.lockSpin();
            for (j.procs.items, 0..) |q, i| if (q == p) {
                _ = j.procs.swapRemove(i);
                break;
            };
            const empty = j.procs.items.len == 0;
            j.uncount(p);
            j.lock.unlock();
            gpa.destroy(p);
            if (empty) j.all_done.set(io);
        }
    };

    /// The first process's thread: builds the namespace, loads the program
    /// and runs it.
    fn firstMain(p: *Proc) void {
        const j = p.job;
        const m = j.m;
        // devfs checks this thread's accesses against the plan.
        kern.setPlan(&m.plan);
        kern.setPages(&j.pages);
        kern.setCpus(j.ncpu);
        kern.setGuestPid(p.pid);
        p.setKproc();
        const mc = kern.mach();
        j.mach.store(mc, .release);
        // The kernel keeps what its devices look up for the machine:
        // what #ℓ's translators send as the machine's user.
        if (mc != null) {
            const k = j.kernel.?;
            dotl.register(k, .{ .user = kern.user(), .user_map = m.opts.user_map, .io = m.io });
            // Where #ι caches compiled indexes.
            hidx.register(k, .{ .cache_dir = m.opts.index_cache, .io = m.io });
            // What #ℓ redials a WebSocket root or mount with.
            hstream.registerHost(k, if (m.rootUrl()) |r| if (r.kind == .ws) r.addr else null else null, m.rootStreamOptions(), m.mountStreamOptions());
        }
        const r = m.startFirst(p);
        m.dropSources();
        // What the root's index saved, for -v.
        if (m.opts.verbose) if (m.hidx_root) |n| m.indexCounts(n);
        // The status and err_msg can point into the Proc or its errstr,
        // which go when it exits.
        j.result = if (r) |st| switch (st) {
            .exited => |t| .{ .exited = m.keep(t) },
            .killed => |t| .{ .killed = m.keep(t) },
        } else |e| e;
        const e = m.err_msg;
        if (e.len > 0 and !(@intFromPtr(e.ptr) >= @intFromPtr(&m.msg_buf) and @intFromPtr(e.ptr) < @intFromPtr(&m.msg_buf) + m.msg_buf.len)) {
            m.err_msg = m.keep2(e);
        }
        j.first_done.set(m.io);
        j.wakeRun();
        p.exit();
    }

    /// Reads the first process's 9front program, following #!, and
    /// returns its bytes, with argv updated.
    fn loadNine(m: *Machine, p: *Proc, arena: std.mem.Allocator, name: []const u8, argv: *[]const []const u8, text_path: *?[]const u8) RunError![]const u8 {
        _ = p;
        const g = try m.readGuest(arena, name);
        const img = interpret(arena, g.path, g.bytes, argv.*) catch |err| {
            m.err_msg = switch (err) {
                error.NotFound => kern.errstr(),
                error.OutOfMemory => "no memory",
                else => ebadexec,
            };
            return if (err == error.NotFound) error.NotFound else error.NotExecutable;
        };
        argv.* = img.argv;
        text_path.* = img.path;
        return img.bytes;
    }

    fn startFirst(m: *Machine, p: *Proc) RunError!Status {
        const j = p.job;
        if (j.stopping.load(.acquire)) return .{ .killed = timeout_note };
        const built = m.buildNamespace(j.con_id) catch |e| {
            m.dropSources();
            return e;
        };
        // A child machine's namespace holds the caller's channels now,
        // and it starts where the caller is (design/child-machines.md).
        m.dropSources();
        if (m.parent) |pa| if (pa.cwd) |cwd| {
            var cb: [std.fs.max_path_bytes + 1]u8 = undefined;
            const at = std.fmt.bufPrintSentinel(&cb, "{s}", .{cwd}, 0) catch "/";
            kern.chdir(at) catch kern.chdir("/") catch {};
        };
        const root_ov = built.root_overlay;
        if (m.opts.ns.len > 0) {
            var cd = false;
            for (m.opts.ns) |text| {
                if (try m.replayNamespace(text, j.con_id)) cd = true;
            }
            // The cwd is a chan from before the replay. Without a `cd` of
            // its own, the replay ends in the cwd as its binds left it: an
            // overlay over / (design/epoch-0/overlay.md) puts the cwd's
            // mount point under the overlay, and the replay's binds onto
            // it are made there.
            if (!cd) if (built.cwd) |at| kern.chdir(at) catch {};
        }
        if (std.mem.indexOf(u8, m.plan.devmask, policy.hidx_dev) != null) kern.devmask(policy.hidx_dev);
        // The guest's changes to the root count from here
        // (design/epoch-0/overlay.md).
        if (root_ov) |id| {
            j.home = std.fmt.bufPrint(&j.home_buf, "usr/{s}", .{kern.user()}) catch "";
            j.track = .{ .ctx = j, .changed = Job.rootChanged };
            kern.overlayTrack(id, &j.track);
        }
        // The server Proc gets a copy of the namespace as it is now, the
        // plan's, before the program can change it (design/epoch-0/serve.md).
        if (j.srv != null) {
            try m.startServer(p);
            if (j.argv.len == 0) return serveOnly(j);
        }
        if (comptime !no_threads) if (m.opts.ptys != null) try m.startPtyServer(p);

        var arena: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena.deinit();
        // A guest program goes through #! as exec does, so `h9 man` runs
        // the rc script /rc/bin/man (bound on /bin) like a binary.
        var argv = j.argv;
        // The guest path of the binary, for /proc/n/text.
        var text_path: ?[]const u8 = null;
        const bytes = switch (j.prog) {
            .bytes => |b| b,
            .guest => |name| blk: {
                if (hasLinux(m.opts) and !m.opts.nine_prog) {
                    // In the Linux view (design/0018, "CLI and API").
                    const a = arena.allocator();
                    const envp = linuxEnv(a) catch return error.OutOfMemory;
                    var path_var: []const u8 = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";
                    for (envp) |e| if (std.mem.startsWith(u8, e, "PATH=")) {
                        path_var = e[5..];
                    };
                    const found = findLinux(a, name, path_var) orelse {
                        m.err_msg = "file does not exist";
                        return error.NotFound;
                    };
                    // A 9front program named by its Linux path (/9/bin/ls)
                    // runs as it would from the 9front view.
                    const head = readLinux(a, found) catch "";
                    const nine = head.len > 0 and !elf.isElf(head) and !std.mem.startsWith(u8, head, "#!");
                    if (nine and std.mem.startsWith(u8, found, "/9/")) break :blk try m.loadNine(p, a, found[2..], &argv, &text_path);
                    var name_buf: [kern.ERRMAX]u8 = undefined;
                    kern.setText(std.fmt.bufPrintSentinel(&name_buf, "{s}", .{basename(found)}, 0) catch "a.out");
                    m.linuxExecPath(p, null, found, argv, envp) catch {
                        m.err_msg = kern.errstr();
                        return if (attr.errno(m.err_msg) == attr.E.NOENT) error.NotFound else error.NotExecutable;
                    };
                    return m.loop(p);
                }
                break :blk try m.loadNine(p, arena.allocator(), name, &argv, &text_path);
            },
        };
        if (elf.isElf(bytes)) {
            const path = switch (j.prog) {
                .guest => |n| n,
                .bytes => if (j.argv.len > 0) j.argv[0] else "a.out",
            };
            const envp = linuxEnv(arena.allocator()) catch return error.OutOfMemory;
            m.execLinux(p, null, arena.allocator(), path, bytes, argv, envp) catch {
                m.err_msg = kern.errstr();
                return error.NotExecutable;
            };
            return m.loop(p);
        }
        const hdr = aout.parse(bytes) catch {
            m.err_msg = "not a 9front executable";
            return error.NotExecutable;
        };
        if (hdr.arch != m.arch) {
            m.err_msg = "wrong architecture";
            return error.NotExecutable;
        }
        var name_buf: [kern.ERRMAX]u8 = undefined;
        const name = switch (j.prog) {
            .guest => |n| n,
            .bytes => if (j.argv.len > 0) j.argv[0] else "a.out",
        };
        kern.setText(std.fmt.bufPrintSentinel(&name_buf, "{s}", .{basename(name)}, 0) catch "a.out");

        p.as = try m.engine.newAddressSpace();
        const img = try loader.load(m.gpa, m.engine, p.as.?, bytes, argv, p.pid, null);
        // Under the lock, since /proc/n/segment may be read already.
        p.dbgLock();
        p.space = img.space;
        p.dbg_lock.unlock();
        p.tos = img.tos;
        p.ureg = .initExec(img.arch, img.entry, img.sp, img.tos);
        p.extra = .initExec(img.arch);
        p.keepImage(bytes);
        p.initSys();
        p.noteMem();
        kern.setArgs(argv);
        if (text_path) |t| kern.setTextPath(arena.allocator().dupeSentinel(u8, t, 0) catch null);
        return m.loop(p);
    }

    /// Forks the server Proc (design/epoch-0/serve.md, "Each connection"):
    /// a copy of the first Proc's namespace, without `/net` unless
    /// `serve_net`, in a note group of its own, with no wait record for
    /// the program to see. It runs no guest code; it hands each ready
    /// stream to the kernel's 9P server (design/epoch-0/kernel-serve.md).
    fn startServer(m: *Machine, first: *Proc) RunError!void {
        const j = first.job;
        const p = j.newProc(.serving) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyProcs => unreachable, // the cap is at least 1
        };
        // It waits in the host for connections: a host thread of its own.
        const flags = kern.RF.PROC | kern.RF.NAMEG | kern.RF.FDG | kern.RF.ENVG | kern.RF.NOTEG | kern.RF.NOWAIT | kern.RF.HOSTTHREAD;
        kern.fork(flags, p.pid, Proc, serverMain, p) catch {
            j.dropProc(p);
            return m.fail("serve: can't start the server process: {s}", .{kern.errstr()});
        };
    }

    /// The server Proc's thread.
    fn serverMain(p: *Proc) void {
        const j = p.job;
        const m = j.m;
        kern.setPlan(&m.plan);
        kern.setPages(&j.pages);
        kern.setCpus(j.ncpu);
        p.setKproc();
        kern.setText("serve");
        defer p.exit();
        const srv = j.srv.?;
        if (!m.opts.serve_net) kern.unmount(null, "/net") catch {};
        var root_buf: [std.fs.max_path_bytes]u8 = undefined;
        const root = std.fmt.bufPrintSentinel(&root_buf, "{s}", .{m.opts.serve_root}, 0) catch "/";
        // A --serve-root that can't be walked hangs up each connection,
        // as exportfs -r of it did by exiting.
        const ks: ?*kern.Kserve = kern.Kserve.new(m.plan.write == .none, root, serveEnded, srv) catch null;
        defer if (ks) |k| k.close();
        const mc = kern.mach() orelse return;
        const owner = @intFromPtr(mc);
        mc.put();
        srv.start(owner, kern.currentPages());
        while (srv.next()) |id| {
            if (ks) |k| serveConn(srv, k, id) else {
                hstream.release(id);
                srv.connEnded();
            }
            if (j.stopping.load(.acquire)) break;
        }
    }

    /// Forks the pty server (src/hostpty.zig), a kernel-only process that
    /// starts a control process for each pair the host asks for.
    fn startPtyServer(m: *Machine, first: *Proc) RunError!void {
        const j = first.job;
        const p = j.newProc(.serving) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooManyProcs => unreachable, // the cap is at least 1
        };
        // It waits in the host for the host's requests, as do the control
        // processes it starts: host threads of their own.
        const flags = kern.RF.PROC | kern.RF.NAMEG | kern.RF.FDG | kern.RF.ENVG | kern.RF.NOTEG | kern.RF.NOWAIT | kern.RF.HOSTTHREAD;
        kern.fork(flags, p.pid, Proc, ptyServerMain, p) catch {
            j.dropProc(p);
            return m.fail("ptys: can't start the pty server: {s}", .{kern.errstr()});
        };
    }

    fn ptyServerMain(p: *Proc) void {
        const j = p.job;
        const m = j.m;
        kern.setPlan(&m.plan);
        kern.setPages(&j.pages);
        kern.setCpus(j.ncpu);
        p.setKproc();
        kern.setText("ptys");
        defer p.exit();
        const ps = m.opts.ptys.?;
        while (ps.next(&j.stopping)) |pty| {
            const c = j.newProc(.serving) catch {
                pty.finish(.failed);
                pty.unref();
                continue;
            };
            // The server's reference becomes the control process's.
            c.pty = pty;
            kern.fork(kern.RF.PROC | kern.RF.FDG | kern.RF.NOWAIT | kern.RF.HOSTTHREAD, c.pid, Proc, ptyCtlMain, c) catch {
                j.dropProc(c);
                pty.finish(.failed);
                pty.unref();
            };
        }
    }

    fn interruptKproc(k: *anyopaque) void {
        kern.interrupt(@ptrCast(k));
    }

    /// A host pty's control process: opens the pair, starts its reader,
    /// then writes what the host queues and applies its window sizes
    /// until the host closes it or the machine stops.
    fn ptyCtlMain(p: *Proc) void {
        const j = p.job;
        const m = j.m;
        kern.setPlan(&m.plan);
        kern.setPages(&j.pages);
        kern.setCpus(j.ncpu);
        p.setKproc();
        kern.setText("pty");
        defer p.exit();
        const pty = p.pty.?;
        defer pty.unref();
        defer pty.finish(.gone);
        if (!pty.setProc(.ctl, kern.self(), interruptKproc)) return pty.finish(.failed);
        defer _ = pty.setProc(.ctl, null, interruptKproc);
        const S = kc.PtyState;
        const fd = kern.open("#τ/ptmx", kern.ORDWR) catch return pty.finish(.failed);
        defer kern.close(fd) catch {};
        var st = kc.ptyGet(fd) orelse return pty.finish(.failed);
        // Unlocked, at the host's size, before the host hears its number.
        st.locked = 0;
        st.winsz = .{ pty.size.rows, pty.size.cols, pty.size.xpixel, pty.size.ypixel };
        _ = kc.ptySet(fd, &st, S.lock_bit | S.winsz_bit, .set) catch return pty.finish(.failed);
        pty.n = @intCast(st.n);
        const r = j.newProc(.serving) catch return pty.finish(.failed);
        r.pty = pty.ref();
        r.pty_fd = fd;
        // The reader shares this process's fds: closing the master here
        // is closing it for both.
        kern.fork(kern.RF.PROC | kern.RF.NOWAIT, r.pid, Proc, ptyReaderMain, r) catch {
            j.dropProc(r);
            pty.unref();
            return pty.finish(.failed);
        };
        pty.finish(.open);
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(m.gpa);
        while (!j.stopping.load(.acquire)) {
            const w = pty.take(&buf) catch break;
            if (w.size) |sz| ptyResize(j, fd, sz);
            var rest = w.bytes;
            while (rest.len > 0) {
                const n = kern.pwrite(fd, rest, -1) catch break;
                rest = rest[n..];
            }
            // A write that failed was interrupted by `close` or the stop,
            // or the slave hung up: what's left is dropped.
            if (w.closing or pty.isClosing()) break;
        }
    }

    /// TIOCSWINSZ from the host: a new size sends SIGWINCH to the pair's
    /// foreground group.
    fn ptyResize(j: *Job, fd: u31, sz: hostpty.Winsize) void {
        var st = kc.ptyGet(fd) orelse return;
        const new: [4]u16 = .{ sz.rows, sz.cols, sz.xpixel, sz.ypixel };
        if (std.mem.eql(u16, &st.winsz, &new)) return;
        st.winsz = new;
        _ = kc.ptySet(fd, &st, kc.PtyState.winsz_bit, .set) catch return;
        if (st.fg != 0) _ = postSignal(j, null, -@as(i64, st.fg), lsig.SIGWINCH, null);
    }

    /// A host pty's reader: hands what the master reads to the host until
    /// the host closes the pair or the machine stops. Each time the
    /// slave's last open closes it tells the host, and it reads again once
    /// a program opens the slave.
    fn ptyReaderMain(p: *Proc) void {
        const j = p.job;
        const m = j.m;
        kern.setPlan(&m.plan);
        kern.setPages(&j.pages);
        kern.setCpus(j.ncpu);
        p.setKproc();
        kern.setText("pty");
        defer p.exit();
        const pty = p.pty.?;
        defer pty.unref();
        if (!pty.setProc(.reader, kern.self(), interruptKproc)) return;
        defer _ = pty.setProc(.reader, null, interruptKproc);
        var buf: [8192]u8 = undefined;
        var hung = false;
        while (true) {
            if (hung) {
                // The master reads EIO until a program opens the slave
                // again (devpty's qreopen): look every 50 ms.
                kern.sleep(50) catch return;
                if (pty.isClosing() or j.stopping.load(.acquire)) return;
                const st = kc.ptyGet(p.pty_fd) orelse return;
                if (st.slaveopen == 0) continue;
                hung = false;
            }
            // An end of file, or EIO (devpty's Eptyio), is the slave's
            // last close; any other error is an interrupt from `close` or
            // the machine's stop.
            var gone = true;
            const n = kern.pread(p.pty_fd, &buf, -1) catch blk: {
                gone = std.mem.eql(u8, kern.errstr(), "errno 5");
                break :blk 0;
            };
            if (n == 0) {
                if (pty.isClosing()) return;
                // A program that closes its side as the machine ends
                // still hung up.
                if (gone) pty.out.hangup(pty.out.ctx);
                if (j.stopping.load(.acquire)) return;
                hung = true;
                continue;
            }
            pty.out.data(pty.out.ctx, buf[0..n]);
        }
    }

    // Window consoles (design/linux-window-tty.md). A Linux program's
    // first terminal call on a 9front window's cons (src/abi/linux/sys.zig,
    // connectWindow) connects it to a pty pair through the window's
    // bridge: three kernel processes of the machine, which hold the
    // window's consctl and copy bytes between the window and the pair's
    // master. The note process makes the bridge and then handles the
    // terminal's resize notes; it shares the program's note group, as the
    // terminal's other processes do. The input and output processes have
    // note groups of their own, so a resize doesn't interrupt their reads.
    // The three share one fd table, which has only the bridge's fds.
    //
    // The window is raw, and read, only while a program on the slave wants
    // input: a read or poll of the slave waiting, or canonical mode off
    // (devpty's h9_pty_wantinput). Otherwise it's cooked and unread, so
    // keys typed for rc while a Linux job runs in the background reach rc
    // as rc reads them, and Delete interrupts a foreground program that
    // isn't reading as it does a 9front one.

    const Bridge = struct {
        job: *Job,
        key: lsys.ConsKey,
        /// The window's cons, in the 9front namespace.
        path_buf: [256]u8 = undefined,
        path_len: usize = 0,
        /// Set by `linuxBridge`, which waits on it, until the bridge is
        /// made or fails; the note process sets `setup.n` and then
        /// `setup.done`, and doesn't touch it again.
        setup: ?*Setup = null,
        /// The pair's number, once it's made.
        n: u32 = 0,
        master: u31 = 0,
        cons: u31 = 0,
        ctl: u31 = 0,
        /// The WINCH value the note process last acted on.
        winch: u32 = 0,
        /// Whether the window is raw (the input process's), and whether
        /// the input process is reading it.
        raw: std.atomic.Value(bool) = .init(false),
        reading: std.atomic.Value(bool) = .init(false),
        /// Set when the bridge is ending: the slave's last fd closed, the
        /// window went, or the machine is stopping.
        closing: std.atomic.Value(bool) = .init(false),
        /// The window's cons failed: it isn't put back in cooked mode.
        gone: std.atomic.Value(bool) = .init(false),
        /// The input and output processes still running.
        loops: std.atomic.Value(u32) = .init(0),
        /// Guards the kernel processes below, for `end` to interrupt.
        mu: std.atomic.Mutex = .unlocked,
        note_proc: ?*kern.Proc = null,
        in_proc: ?*kern.Proc = null,
        out_proc: ?*kern.Proc = null,
        /// The next in `Job.bridges`.
        next: ?*Bridge = null,

        const Setup = struct {
            done: executor.Event = .{},
            n: i64 = -attr.E.NOTTY,
        };

        fn lock(b: *Bridge) void {
            while (!b.mu.tryLock()) std.atomic.spinLoopHint();
        }

        fn path(b: *const Bridge) []const u8 {
            return b.path_buf[0..b.path_len];
        }

        /// Records (or forgets, with null) one of the bridge's processes.
        /// Returns false if the bridge is already ending.
        fn setProc(b: *Bridge, slot: *?*kern.Proc, k: ?*kern.Proc) bool {
            b.lock();
            defer b.mu.unlock();
            slot.* = k;
            return k == null or !b.closing.load(.acquire);
        }

        /// Ends the bridge: every process of it is interrupted, and the
        /// note process tears it down. `gone` says the window went.
        fn end(b: *Bridge, gone: bool) void {
            if (gone) b.gone.store(true, .release);
            b.closing.store(true, .release);
            b.lock();
            defer b.mu.unlock();
            for ([_]?*kern.Proc{ b.note_proc, b.in_proc, b.out_proc }) |k| if (k) |kp| {
                if (kp != kern.self()) kern.interrupt(kp);
            };
        }

        fn ending(b: *Bridge) bool {
            return b.closing.load(.acquire) or b.job.stopping.load(.acquire);
        }
    };

    /// lsys.Host.bridge: the pair of window console `key`'s bridge,
    /// making the bridge if there's none.
    fn linuxBridge(ctx: *anyopaque, from: *lsys.Process, key: lsys.ConsKey, path: []const u8) i64 {
        _ = from;
        const j: *Job = @ptrCast(@alignCast(ctx));
        const m = j.m;
        if (path.len > 255) return -attr.E.NOTTY;
        {
            j.lockSpin();
            defer j.lock.unlock();
            var it = j.bridges;
            while (it) |b| : (it = b.next) {
                if (b.key.eql(key) and !b.closing.load(.acquire)) return b.n;
            }
        }
        const b = m.gpa.create(Bridge) catch return -attr.E.NOMEM;
        b.* = .{ .job = j, .key = key };
        @memcpy(b.path_buf[0..path.len], path);
        b.path_len = path.len;
        var setup: Bridge.Setup = .{};
        b.setup = &setup;
        const p = j.newProc(.serving) catch {
            m.gpa.destroy(b);
            return -attr.E.AGAIN;
        };
        p.bridge = b;
        // A clean fd table: the bridge's own fds only, so it holds none
        // of the program's pipes or files open.
        kern.fork(kern.RF.PROC | kern.RF.CFDG | kern.RF.NOWAIT, p.pid, Proc, bridgeMain, p) catch {
            j.dropProc(p);
            m.gpa.destroy(b);
            return -attr.E.AGAIN;
        };
        setup.done.wait(m.io);
        return setup.n;
    }

    fn bridgeProcInit(p: *Proc) void {
        const m = p.job.m;
        kern.setPlan(&m.plan);
        kern.setPages(&p.job.pages);
        kern.setCpus(p.job.ncpu);
        p.setKproc();
    }

    /// A bridge's note process: makes the bridge, then handles resizes
    /// until it ends, and tears it down.
    fn bridgeMain(p: *Proc) void {
        const j = p.job;
        const m = j.m;
        bridgeProcInit(p);
        kern.setText("wtty");
        defer p.exit();
        const b = p.bridge.?;
        const setup = b.setup.?;
        _ = b.setProc(&b.note_proc, kern.self());
        if (!bridgeOpen(p, b)) {
            setup.done.set(m.io);
            m.gpa.destroy(b);
            return;
        }
        {
            j.lockSpin();
            defer j.lock.unlock();
            b.next = j.bridges;
            j.bridges = b;
        }
        setup.n = b.n;
        b.setup = null;
        setup.done.set(m.io);

        kern.setNotify(true);
        var tick: u32 = 0;
        while (!b.ending()) : (tick += 1) {
            kern.sleep(100) catch {};
            bridgeNotes(j, b);
            if (b.ending()) break;
            // A read of the window that nothing on the slave waits for
            // any more is flushed, so the window goes cooked again.
            if (b.reading.load(.acquire) and kc.ptyWantInput(b.master, false) == .no) {
                b.lock();
                if (b.in_proc) |k| kern.interrupt(k);
                b.mu.unlock();
            }
            // A window that's gone while nothing reads it (its terminal
            // exited, or rio deleted it) is noticed here: its stat fails.
            if (tick % 10 == 9) {
                var sb: [512]u8 = undefined;
                _ = kern.fstat(b.cons, &sb) catch {
                    if (std.mem.eql(u8, kern.errstr(), "interrupted")) continue;
                    b.end(true);
                };
            }
        }
        bridgeClose(j, b);
    }

    /// The note process's notes: an `interrupt` is a resize when WINCH
    /// has moved past the last one acted on, and a hangup ends the bridge.
    fn bridgeNotes(j: *Job, b: *Bridge) void {
        var msg: [kern.ERRMAX]u8 = undefined;
        while (true) {
            switch (kern.popNote(&msg, 0)) {
                .none => return,
                .kill, .kill_debug => return b.end(false),
                .handle => {},
            }
            var tmp: [kern.ERRMAX]u8 = undefined;
            _ = kern.noted(.cont, &tmp) catch {};
            const text = std.mem.sliceTo(&msg, 0);
            if (std.mem.eql(u8, text, "interrupt")) {
                const w = lsys.envU32("WINCH") orelse continue;
                if (w <= b.winch) continue;
                b.winch = w;
                ptyResize(j, b.master, bridgeSize(b));
            } else if (std.mem.eql(u8, text, "hangup")) {
                b.end(true);
            }
        }
    }

    /// Opens the window, puts it raw, and makes the pair. False if any
    /// of it fails, with everything it opened closed again.
    fn bridgeOpen(p: *Proc, b: *Bridge) bool {
        const j = p.job;
        // The path is the 9front namespace's.
        kc.setSlash(false) catch {};
        var pb: [264]u8 = undefined;
        const cons_path = std.fmt.bufPrintSentinel(&pb, "{s}", .{b.path()}, 0) catch return false;
        b.cons = kern.open(cons_path, kern.ORDWR) catch return false;
        var ok = false;
        defer if (!ok) kern.close(b.cons) catch {};
        // The same window the program has open, or none.
        const info = kc.fdInfo(b.cons) catch return false;
        if (!lsys.ConsKey.of(info).eql(b.key)) return false;
        const ctl_path = std.fmt.bufPrintSentinel(&pb, "{s}ctl", .{b.path()}, 0) catch return false;
        // rio lets one process at a time open a window's consctl: a
        // bridge that's ending may still hold it.
        var tries: u32 = 0;
        b.ctl = while (true) : (tries += 1) {
            break kern.open(ctl_path, kern.OWRITE) catch {
                if (tries == 20 or j.stopping.load(.acquire)) return false;
                kern.sleep(50) catch return false;
                continue;
            };
        };
        defer if (!ok) kern.close(b.ctl) catch {};
        // Only terminals that follow vt's protocol take it.
        _ = kern.pwrite(b.ctl, "winchon", -1) catch {};
        b.master = kern.open("#τ/ptmx", kern.ORDWR) catch return false;
        defer if (!ok) kern.close(b.master) catch {};
        var st = kc.ptyGet(b.master) orelse return false;
        const sz = bridgeSize(b);
        st.locked = 0;
        st.winsz = .{ sz.rows, sz.cols, sz.xpixel, sz.ypixel };
        st.bridge = kc.PtyState.bridged;
        var tb: [8]u8 = undefined;
        if (!bridgeEnv("TERM", &tb)) st.bridge |= kc.PtyState.dumb;
        // 9front's terminals send Backspace as ^H, where Linux's default
        // erase character is ^?: a line read in canonical mode, by `read`
        // or `cat`, would get ^H in it rather than lose a character.
        st.termios[17 + 2] = 0x08; // c_cc[VERASE]
        const S = kc.PtyState;
        _ = kc.ptySet(b.master, &st, S.lock_bit | S.winsz_bit | S.bridge_bit | S.termios_bit, .set) catch return false;
        b.n = @intCast(st.n);
        b.winch = lsys.envU32("WINCH") orelse 0;
        // The input and output processes, sharing these fds.
        b.loops.store(2, .release);
        for ([_]*const fn (*Proc) void{ bridgeInMain, bridgeOutMain }) |f| {
            const c = j.newProc(.serving) catch {
                bridgeLoopDone(b);
                b.end(false);
                continue;
            };
            c.bridge = b;
            const flags = kern.RF.PROC | kern.RF.NOTEG | kern.RF.NOWAIT;
            const r = if (f == &bridgeInMain)
                kern.fork(flags, c.pid, Proc, bridgeInMain, c)
            else
                kern.fork(flags, c.pid, Proc, bridgeOutMain, c);
            r catch {
                j.dropProc(c);
                bridgeLoopDone(b);
                b.end(false);
            };
        }
        if (b.closing.load(.acquire)) {
            bridgeWaitLoops(b);
            _ = kern.pwrite(b.ctl, "winchoff", -1) catch {};
            bridgeRaw(b, false);
            return false;
        }
        ok = true;
        return true;
    }

    fn bridgeLoopDone(b: *Bridge) void {
        _ = b.loops.fetchSub(1, .acq_rel);
    }

    /// Waits for the input and output processes to finish, interrupting
    /// them again while they don't.
    fn bridgeWaitLoops(b: *Bridge) void {
        var waited: u32 = 0;
        while (b.loops.load(.acquire) > 0) : (waited += 1) {
            if (waited % 20 == 0) b.end(false);
            kern.sleep(5) catch {
                var msg: [kern.ERRMAX]u8 = undefined;
                while (kern.popNote(&msg, 0) == .handle) {
                    var tmp: [kern.ERRMAX]u8 = undefined;
                    _ = kern.noted(.cont, &tmp) catch {};
                }
            };
        }
    }

    /// The note process's teardown: the window goes back to cooked mode
    /// (unless it's gone), and the master closes, which hangs the slave
    /// up if a program still has it.
    fn bridgeClose(j: *Job, b: *Bridge) void {
        {
            j.lockSpin();
            defer j.lock.unlock();
            var l: *?*Bridge = &j.bridges;
            while (l.*) |q| : (l = &q.next) {
                if (q == b) {
                    l.* = b.next;
                    break;
                }
            }
        }
        b.end(false);
        bridgeWaitLoops(b);
        if (!b.gone.load(.acquire)) {
            _ = kern.pwrite(b.ctl, "winchoff", -1) catch {};
            bridgeRaw(b, false);
        }
        kern.close(b.ctl) catch {};
        kern.close(b.cons) catch {};
        kern.close(b.master) catch {};
        _ = b.setProc(&b.note_proc, null);
        j.m.gpa.destroy(b);
    }

    /// Takes the notes an interrupted call left, so the next call blocks.
    fn dropNotes() void {
        var msg: [kern.ERRMAX]u8 = undefined;
        while (true) switch (kern.popNote(&msg, 0)) {
            .none, .kill, .kill_debug => return,
            .handle => {
                var tmp: [kern.ERRMAX]u8 = undefined;
                _ = kern.noted(.cont, &tmp) catch {};
            },
        };
    }

    /// Puts the window in raw mode, or back in cooked mode.
    fn bridgeRaw(b: *Bridge, on: bool) void {
        if (b.raw.load(.acquire) == on) return;
        _ = kern.pwrite(b.ctl, if (on) "rawon" else "rawoff", -1) catch return;
        b.raw.store(on, .release);
    }

    /// A bridge's input process: reads the window, raw, while a program
    /// on the slave wants input (devpty's h9_pty_wantinput), and writes
    /// what it reads to the master. Otherwise the window is cooked and
    /// unread, so keys typed for rc, or for a 9front program, stay theirs.
    fn bridgeInMain(p: *Proc) void {
        bridgeProcInit(p);
        kern.setText("wtty");
        defer p.exit();
        const b = p.bridge.?;
        defer bridgeLoopDone(b);
        if (!b.setProc(&b.in_proc, kern.self())) return;
        defer _ = b.setProc(&b.in_proc, null);
        var buf: [1024]u8 = undefined;
        while (!b.ending()) {
            var want = kc.ptyWantInput(b.master, false);
            if (want == .no) {
                bridgeRaw(b, false);
                want = kc.ptyWantInput(b.master, true);
            }
            switch (want) {
                .want => {},
                .no => continue,
                .not_master => return b.end(false),
                .interrupted => {
                    dropNotes();
                    continue;
                },
            }
            bridgeRaw(b, true);
            b.reading.store(true, .release);
            const r = kern.pread(b.cons, &buf, -1);
            b.reading.store(false, .release);
            const n = r catch {
                if (b.ending()) return;
                if (std.mem.eql(u8, kern.errstr(), "interrupted")) {
                    dropNotes();
                    continue;
                }
                return b.end(true);
            };
            if (n == 0) return b.end(true);
            var rest = buf[0..n];
            while (rest.len > 0) {
                const w = kern.pwrite(b.master, rest, -1) catch return b.end(false);
                rest = rest[w..];
            }
        }
    }

    /// A bridge's output process: writes what the master reads to the
    /// window, until the slave's last fd closes (an end of file, or EIO)
    /// or the window goes.
    fn bridgeOutMain(p: *Proc) void {
        bridgeProcInit(p);
        kern.setText("wtty");
        defer p.exit();
        const b = p.bridge.?;
        defer bridgeLoopDone(b);
        if (!b.setProc(&b.out_proc, kern.self())) return;
        defer _ = b.setProc(&b.out_proc, null);
        var buf: [8192]u8 = undefined;
        while (!b.ending()) {
            const n = kern.pread(b.master, &buf, -1) catch {
                if (b.ending()) return;
                if (std.mem.eql(u8, kern.errstr(), "interrupted")) {
                    dropNotes();
                    continue;
                }
                return b.end(false);
            };
            if (n == 0) return b.end(false);
            _ = kern.pwrite(b.cons, buf[0..n], -1) catch return b.end(true);
        }
    }

    /// Environment variable `name` of the bridge's environment group,
    /// into buf; false if it isn't set.
    fn bridgeEnv(name: []const u8, buf: []u8) bool {
        var pb: [64]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pb, "#e/{s}", .{name}, 0) catch return false;
        const fd = kern.open(path, kern.OREAD) catch return false;
        defer kern.close(fd) catch {};
        _ = kern.pread(fd, buf, 0) catch return false;
        return true;
    }

    /// The window's size: LINES and COLS (with XPIXELS and YPIXELS) from
    /// the terminal's environment, as vt and Run Command keep them;
    /// otherwise the window's rectangle from the wctl beside its cons
    /// over the font's character size, less rio's border, scroll bar and
    /// margin; otherwise 80x24.
    fn bridgeSize(b: *Bridge) hostpty.Winsize {
        const E = lsys.envU32;
        if (E("LINES")) |rows| if (E("COLS")) |cols| return .{
            .rows = @intCast(@min(rows, std.math.maxInt(u16))),
            .cols = @intCast(@min(cols, std.math.maxInt(u16))),
            .xpixel = @intCast(@min(E("XPIXELS") orelse 0, std.math.maxInt(u16))),
            .ypixel = @intCast(@min(E("YPIXELS") orelse 0, std.math.maxInt(u16))),
        };
        return wctlSize(b) orelse .{ .rows = 24, .cols = 80 };
    }

    fn wctlSize(b: *Bridge) ?hostpty.Winsize {
        const dir = b.path()[0 .. b.path().len - "cons".len];
        var pb: [264]u8 = undefined;
        const wpath = std.fmt.bufPrintSentinel(&pb, "{s}wctl", .{dir}, 0) catch return null;
        // rio lets one fd at a time read wctl, and a second read waits
        // for a change: one read, and closed again.
        const fd = kern.open(wpath, kern.OREAD) catch return null;
        var wb: [128]u8 = undefined;
        const n = kern.pread(fd, &wb, -1) catch 0;
        kern.close(fd) catch {};
        var it = std.mem.tokenizeAny(u8, wb[0..n], " \t\n");
        var r: [4]i32 = undefined;
        for (&r) |*v| v.* = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
        const ch = fontHeight() orelse 16;
        const cw = @max(1, @divTrunc(ch, 2));
        // rio's Selborder (4) on each side, and its scroll bar and gap
        // (12 and 4) on the left.
        const w = r[2] - r[0] - 2 * 4 - 12 - 4;
        const h = r[3] - r[1] - 2 * 4;
        if (w <= 0 or h <= 0) return null;
        return .{
            .rows = @intCast(@max(1, @min(@divTrunc(h, ch), std.math.maxInt(u16)))),
            .cols = @intCast(@max(1, @min(@divTrunc(w, cw), std.math.maxInt(u16)))),
            .xpixel = @intCast(@min(w, std.math.maxInt(u16))),
            .ypixel = @intCast(@min(h, std.math.maxInt(u16))),
        };
    }

    /// The height of $font's characters: the first number in its font
    /// file. Their width is taken as half of it, as for the fixed fonts
    /// a terminal uses (design/linux-window-tty.md, "rio's margins").
    fn fontHeight() ?i32 {
        var fb: [256]u8 = undefined;
        @memset(&fb, 0);
        if (!bridgeEnv("font", fb[0 .. fb.len - 1])) return null;
        const name = std.mem.trim(u8, std.mem.sliceTo(&fb, 0), " \t\n");
        if (name.len == 0) return null;
        var pb: [264]u8 = undefined;
        const fpath = std.fmt.bufPrintSentinel(&pb, "{s}", .{name}, 0) catch return null;
        const fd = kern.open(fpath, kern.OREAD) catch return null;
        defer kern.close(fd) catch {};
        var hb: [64]u8 = undefined;
        const n = kern.pread(fd, &hb, 0) catch return null;
        var it = std.mem.tokenizeAny(u8, hb[0..n], " \t\n");
        const h = std.fmt.parseInt(i32, it.next() orelse return null, 10) catch return null;
        return if (h > 0) h else null;
    }

    /// A kserve connection has ended: its slot is free.
    fn serveEnded(arg: ?*anyopaque) callconv(.c) void {
        const srv: *serve.Server = @ptrCast(@alignCast(arg.?));
        srv.connEnded();
    }

    /// Hands a ready stream to the kernel's 9P server, through a `#ℓ`
    /// conversation's server side (design/epoch-0/dotl.md), so a 9P2000.L
    /// client is translated and a 9P2000 one passes.
    fn serveConn(srv: *serve.Server, ks: *kern.Kserve, id: u32) void {
        const fd = kern.hstreamFd(id) catch {
            hstream.release(id);
            srv.connEnded();
            return;
        };
        hstream.release(id);
        const data = dotlConv("serve {d}", fd);
        kern.close(fd) catch {};
        const sfd = data catch {
            srv.connEnded();
            return;
        };
        defer kern.close(sfd) catch {};
        ks.conn(sfd) catch srv.connEnded();
    }

    /// A run with `serve` and no program: the first Proc sleeps in the
    /// kernel until a note (an interrupt, a hangup, the timeout) ends it,
    /// and the run exits 0, as a server its operator stops does.
    fn serveOnly(j: *Job) RunError!Status {
        kern.setText("serve");
        while (!j.stopping.load(.acquire)) kern.sleep(60_000) catch break;
        return .{ .exited = "" };
    }

    /// A forked process's thread.
    fn childMain(p: *Proc) void {
        const m = p.job.m;
        kern.setPlan(&m.plan);
        kern.setPages(&p.job.pages);
        kern.setCpus(p.job.ncpu);
        p.setKproc();
        if (p.lx != null) kern.setNotify(true);
        const st = m.loop(p) catch |e| Status{ .killed = std.fmt.bufPrint(&p.msg_buf, "h9: {t}", .{e}) catch "h9: error" };
        setExits(switch (st) {
            .exited => |t| t,
            .killed => |t| t,
        });
        p.exit();
    }

    fn setExits(msg: []const u8) void {
        var buf: [kern.ERRMAX]u8 = undefined;
        const n = @min(msg.len, buf.len - 1);
        @memcpy(buf[0..n], msg[0..n]);
        buf[n] = 0;
        kern.setExits(buf[0..n :0]);
    }

    /// The exit loop: runs the process on its vCPU and serves its exits
    /// until it exits or dies. Notes are delivered before each run, so at
    /// the end of a syscall, after a kick or fault, and after noted, as
    /// 9front delivers them on the way back to user mode. Runs on the
    /// process's thread.
    fn loop(m: *Machine, p: *Proc) RunError!Status {
        const st = m.runLoop(p) catch |e| {
            if (p.lx) |l| _ = m.linuxEnd(p, l, .{ .killed = std.fmt.bufPrint(&p.msg_buf, "h9: {t}", .{e}) catch "h9: error" });
            return e;
        };
        const l = p.lx orelse return st;
        return m.linuxEnd(p, l, st);
    }

    /// How a Linux thread's end ends its group (design/0049-linux-
    /// threads.md). exit ends only the thread, but the leader waits for
    /// the others, since its wait record is the group's. exit_group and a
    /// fatal signal end the group: the first sets the status, the other
    /// threads are killed, and the leader exits with it once they're gone.
    fn linuxEnd(m: *Machine, p: *Proc, l: *lsys.Process, st: Status) Status {
        _ = m;
        lsys.threadExiting(l);
        lsys.threadCpuEnd(l);
        const g = l.g;
        const group_ends = switch (st) {
            .exited => |t| if (l.thread_exit) false else g.setEnd(t, false),
            .killed => |t| g.setEnd(t, true),
        };
        if (group_ends) {
            var buf: [256]u32 = undefined;
            for (g.others(l.pid, &buf)) |tid| _ = kern.postNote(tid, "kill", .user) catch {};
        }
        if (!l.isLeader()) return st;
        // The leader goes last. A kill while it waits (another thread's
        // exit_group) only ends the wait early.
        while (g.count() > 1 and !p.job.stopping.load(.acquire)) kern.sleep(5) catch {};
        lsys.reportCpu(l);
        lsys.releaseAllLocks(l);
        g.lockSpin();
        defer g.lock.unlock();
        const e = g.end orelse return st;
        const n = @min(e.msg.len, p.msg_buf.len);
        @memcpy(p.msg_buf[0..n], e.msg[0..n]);
        return if (e.killed) .{ .killed = p.msg_buf[0..n] } else .{ .exited = p.msg_buf[0..n] };
    }

    fn runLoop(m: *Machine, p: *Proc) RunError!Status {
        const j = p.job;
        p.lease_store = .{ .eng = j.m.engine };
        p.setLease(&p.lease_store);
        const vcpu = &p.lease_store;
        try vcpu.setAddressSpace(p.as.?);
        vcpu.setExtra(&p.extra);
        var u = p.ureg;
        vcpu.setUreg(&u);
        // A clone or fork child's time starts here, on its own thread.
        if (p.lx) |l| l.cpu0 = lsys.cputime.thread();
        // A thread joins its group before its kernel process exists, so an
        // exit_group in between posts it a kill note that's lost. It looks
        // here, once it exists: a later exit_group's note reaches it.
        if (p.lx) |l| if (!l.isLeader() and l.g.ending()) return .{ .killed = "kill" };
        // A guest that spins without a syscall gets its notes after about
        // ten of 9front's clock ticks.
        var hold_until: ?std.Io.Timestamp = if (p.fork_hold) std.Io.Timestamp.now(m.io, .awake).addDuration(.fromMilliseconds(fork_hold_ms)) else null;
        var last_fault: struct { addr: u64 = 0, access: @FieldType(engine.Fault, "access") = .read, pc: u64 = 0, gen: u64 = 0 } = .{};
        while (true) {
            if (j.stopping.load(.acquire)) return .{ .killed = if (j.timed_out.load(.acquire)) timeout_note else stopped_note };
            if (p.lx) |l| {
                const flagged = p.note_flag.swap(false, .acq_rel);
                if (flagged or l.restart != null or l.sig.deliverable()) {
                    if (try m.deliverLinux(p, vcpu, &u, flagged)) |msg| return .{ .killed = msg };
                }
            } else if (try stopPoint(p, vcpu, &u)) |st| {
                // 9front stops a debugged process on its way back to user
                // mode, before delivering a note.
                return st;
            } else if (hold_until != null) {
                // A new child (see `fork_hold`): a note waits, with
                // note_flag still set.
            } else if (p.note_flag.swap(false, .acq_rel)) {
                if (try deliver(p, vcpu, &u)) |msg| return .{ .killed = msg };
            }
            // Every space this process runs in (exec makes new ones) tells
            // the job if its backing is lost (`spaceLost`).
            p.as.?.setLostHook(.{ .ctx = j, .call = Job.spaceLost });
            const exit = vcpu.run() catch |err| {
                // The space's backing died from outside h9 (a sud stub
                // killed by the OOM killer or a kill -9): the process is
                // killed by SIGKILL, as on Linux, not failed.
                if (err == error.HypervisorFailed and p.as.?.lost())
                    return .{ .killed = if (p.lx != null) lsig.deathNote(lsig.SIGKILL, &p.msg_buf) else "kill" };
                return err;
            };
            vcpu.getUreg(&u);
            if (hold_until) |t| if (exit != .interrupted or t.durationTo(std.Io.Timestamp.now(m.io, .awake)).nanoseconds >= 0) {
                hold_until = null;
            };
            if (exit != .fault) last_fault = .{};
            if (p.lx) |l| switch (exit) {
                .syscall => {
                    if (try m.linuxSyscall(p, l, vcpu, &u)) |st| return st;
                    continue;
                },
                .fault => |f| {
                    // An EL0 read of an ID register, which Linux emulates
                    // (lexec.emulateIdRead): HVF reports it as a system
                    // register trap, the emulator as an invalid instruction.
                    // Only on a page that's there: the first fetch from a
                    // page is a fault that allocates it, and reading the
                    // instruction here would allocate it first, as the
                    // host's copy rather than the page cache's
                    // (pagecache.zig). An ID read there traps again once
                    // the page is in.
                    if (m.arch == .arm64 and f.access == .exec and f.addr == u.pc() and l.mm.touched(f.addr)) {
                        var w: [4]u8 = undefined;
                        if (l.readMem(f.addr, &w)) |_| {
                            if (lexec.emulateIdRead(std.mem.readInt(u32, &w, .little), .{ .hwcap = l.hwcap, .hwcap2 = l.hwcap2 })) |r| {
                                if (r.rt != 31) u.arm64.r[r.rt] = r.value;
                                u.arm64.pc += 4;
                                vcpu.setUreg(&u);
                                last_fault = .{};
                                continue;
                            }
                        } else |_| {}
                    }
                    // A CPU exception that isn't a page fault (an
                    // instruction the CPU doesn't have, a divide by zero)
                    // is its own signal, as on Linux, not a fault to
                    // retry: every x86 engine reports it at the PC with
                    // the vector in Ureg.type and the syndrome, and every
                    // arm64 one with the ESR as the syndrome. On arm64 the
                    // page must be in, as for an ID read above; a fault
                    // that brings it in comes back here.
                    const exc: ?lsig.Exception = switch (u) {
                        .amd64 => |r| if (f.syndrome == r.type) lsig.x86Exception(r.type) else null,
                        .i386 => |r| if (f.syndrome == r.trap) lsig.x86Exception(r.trap) else null,
                        .arm64 => if (l.mm.touched(f.addr)) lsig.a64Exception(f.syndrome) else null,
                    };
                    if (f.access == .exec and f.addr == u.pc()) if (exc) |e| {
                        if (m.opts.trace) |w| dumpFault(w, &p.job.trace_lock, &u, f, "");
                        const a = l.sig.actions[e.signo];
                        if (a.handler == lsig.SIG_DFL or a.handler == lsig.SIG_IGN or l.sig.mask & lsig.bit(e.signo) != 0) {
                            return .{ .killed = lsig.deathNote(e.signo, &p.msg_buf) };
                        }
                        _ = l.sig.post(e.signo, .{ .code = e.code, .addr = f.addr });
                        last_fault = .{};
                        continue;
                    };
                    // An arm64 data abort no page can fix, an alignment
                    // fault, is its own signal (lsig.a64DataAbort), not a
                    // fault to retry: SIGBUS, as on Linux.
                    if (u == .arm64 and f.access != .exec) if (lsig.a64DataAbort(f.syndrome)) |e| {
                        if (m.opts.trace) |w| dumpFault(w, &p.job.trace_lock, &u, f, "");
                        const a = l.sig.actions[e.signo];
                        if (a.handler == lsig.SIG_DFL or a.handler == lsig.SIG_IGN or l.sig.mask & lsig.bit(e.signo) != 0) {
                            return .{ .killed = lsig.deathNote(e.signo, &p.msg_buf) };
                        }
                        _ = l.sig.post(e.signo, .{ .code = e.code, .addr = f.addr });
                        last_fault = .{};
                        continue;
                    };
                    // The same fault again at once, with no remap of the
                    // address space in between, means the retry didn't
                    // help: it's real. A remap between them (another
                    // thread's mmap or mprotect in the same chunk) may have
                    // caught the retry with the page briefly unmapped.
                    const same = f.addr == last_fault.addr and f.access == last_fault.access and u.pc() == last_fault.pc;
                    // A page the VMA allows but that can't be allocated
                    // (the machine's --memory is used up) ends the process
                    // with SIGKILL, as Linux's OOM killer does, and h9 says
                    // why after the run. A SIGSEGV, which it was, read as
                    // a crash in the program: an npm install script exited
                    // 139 under a small --memory, with nothing saying why.
                    var alloc_failed = false;
                    // A page of a file mapping wholly past the file's end
                    // (a file truncated under it, or a read that failed)
                    // is SIGBUS, as on Linux.
                    var bus = false;
                    if (l.mm.fault(f.addr, switch (f.access) {
                        .read => .read,
                        .write => .write,
                        .exec => .exec,
                    }) catch |e| blk: {
                        if (e == error.Bus) bus = true else alloc_failed = true;
                        break :blk null;
                    }) |gen| if (!same or gen != last_fault.gen) {
                        last_fault = .{ .addr = f.addr, .access = f.access, .pc = u.pc(), .gen = gen };
                        p.noteMem();
                        continue;
                    };
                    if (m.opts.trace) |w| {
                        if (alloc_failed) traceLine(w, &p.job.trace_lock, "h9: fault: virtual memory allocation failed (out of --memory)\n");
                        if (bus) traceLine(w, &p.job.trace_lock, "h9: fault: file mapping past the file's end (SIGBUS)\n");
                        dumpFault(w, &p.job.trace_lock, &u, f, "");
                    }
                    if (alloc_failed) {
                        j.out_of_memory.store(true, .release);
                        return .{ .killed = lsig.deathNote(lsig.SIGKILL, &p.msg_buf) };
                    }
                    const signo: u32 = if (bus) lsig.SIGBUS else lsig.SIGSEGV;
                    // A fault while the signal is blocked or ignored kills,
                    // as Linux's force_sig does.
                    const a = l.sig.actions[signo];
                    if (a.handler == lsig.SIG_DFL or a.handler == lsig.SIG_IGN or l.sig.mask & lsig.bit(signo) != 0) {
                        return .{ .killed = lsig.deathNote(signo, &p.msg_buf) };
                    }
                    const code: i32 = if (bus) lsig.BUS_ADRERR else if (!l.mm.mapped(f.addr)) lsig.SEGV_MAPERR else lsig.SEGV_ACCERR;
                    _ = l.sig.post(signo, .{ .code = code, .addr = f.addr });
                    continue;
                },
                else => {},
            };
            // On 386, int 0x80 (Linux's call) is a general protection
            // fault for a 9front process, as its IDT gate allows only
            // INT $64 from user mode (design/epoch-0/linux-i386.md).
            if (exit == .syscall and u == .i386 and u.i386.trap != engine.ia32.vector_syscall) {
                const note = "sys: trap: general protection violation";
                if (!(kern.postNote(p.pid, note, .debug) catch false)) {
                    return .{ .killed = try std.fmt.bufPrint(&p.msg_buf, "{s} pc=0x{x}", .{ note, u.pc() }) };
                }
                continue;
            }
            switch (exit) {
                .syscall => switch (blk: {
                    // /proc/n/regs serves these while the call runs.
                    p.dbgLock();
                    p.dbg_ureg = u;
                    p.dbg_lock.unlock();
                    if (try stopPoint(p, vcpu, &u)) |st| return st;
                    // A note posted during the last call had its interrupt
                    // cleared when that call returned (drawterm's wrappers
                    // clear it after every call). If the guest's next exit
                    // is this call, it must still be interrupted, as in
                    // 9front, where notepending holds until the note is
                    // delivered. `noteKick` sets the flag before the
                    // interrupt, so a note missed here interrupts the call.
                    if (p.note_flag.load(.acquire)) kern.interrupt(kern.self());
                    p.in_sys.store(u.syscallNumber() +% 1, .release);
                    defer p.in_sys.store(0, .release);
                    const out = syscall.dispatch(&p.sys, &u);
                    p.noteMem();
                    break :blk out;
                }) {
                    .ret => |r| {
                        u.sysReturn(r);
                        vcpu.setUreg(&u);
                    },
                    .exits => |s| {
                        setExits(s);
                        return .{ .exited = s };
                    },
                    .rfork => |flags| {
                        try vcpu.getExtra(&p.extra);
                        const r: i64 = if (m.fork(p, flags, &u)) |pid| pid else |_| -1;
                        p.sys.traceRet("rfork", r);
                        u.sysReturn(@bitCast(r));
                        vcpu.setUreg(&u);
                    },
                    .exec => |e| {
                        defer e.deinit(m.gpa);
                        if (m.exec(p, vcpu, e)) |_| {
                            p.sys.traceRet("exec", 0);
                            u = p.ureg;
                            vcpu.setExtra(&p.extra);
                        } else |_| {
                            p.sys.traceRet("exec", -1);
                            u.sysReturn(@bitCast(@as(i64, -1)));
                        }
                        vcpu.setUreg(&u);
                    },
                    .noted => |arg| {
                        if (try noted(p, vcpu, &u, arg)) |msg| return .{ .killed = msg };
                    },
                },
                .fault => |f| {
                    // A first touch fills the page, and a write to one a
                    // fork shares copy-on-write copies it. The same fault
                    // again at once, with no remap of the Mm in between,
                    // means the retry didn't help: it's real, as for a
                    // Linux process (an exception at the PC, or another
                    // process's change caught in the middle).
                    const same = f.addr == last_fault.addr and f.access == last_fault.access and u.pc() == last_fault.pc;
                    var alloc_failed = false;
                    if (p.space.?.mmFor(f.addr).fault(f.addr, switch (f.access) {
                        .read => .read,
                        .write => .write,
                        .exec => .exec,
                    }) catch |e| blk: {
                        alloc_failed = e != error.Bus;
                        break :blk null;
                    }) |gen| if (!same or gen != last_fault.gen) {
                        last_fault = .{ .addr = f.addr, .access = f.access, .pc = u.pc(), .gen = gen };
                        p.noteMem();
                        continue;
                    };
                    last_fault = .{};
                    if (m.opts.trace) |w| {
                        if (alloc_failed) traceLine(w, &p.job.trace_lock, "h9: fault: virtual memory allocation failed (out of --memory)\n");
                        dumpFault(w, &p.job.trace_lock, &u, f, p.image orelse "");
                    }
                    // A page the mapping allows but that can't be had (the
                    // machine's --memory is used up) is a fault note too,
                    // as 9front's when it can't get a page, and h9 says
                    // why after the run.
                    if (alloc_failed) j.out_of_memory.store(true, .release);
                    // 9front's faultnote; popnote adds the pc. If the note
                    // can't be queued, the fault would only repeat.
                    var buf: [kern.ERRMAX]u8 = undefined;
                    const note = std.fmt.bufPrintSentinel(&buf, "sys: trap: fault {t} addr=0x{x}", .{ f.access, f.addr }, 0) catch unreachable;
                    if (!(kern.postNote(p.pid, note, .debug) catch false)) {
                        return .{ .killed = try std.fmt.bufPrint(&p.msg_buf, "{s} pc=0x{x}", .{ note, u.pc() }) };
                    }
                },
                .breakpoint => {
                    // 9front's trap table posts this for BRK and INT3; a
                    // debugger stops the process at the next stop point
                    // before it's delivered.
                    const note = "sys: breakpoint";
                    if (!(kern.postNote(p.pid, note, .debug) catch false)) {
                        return .{ .killed = try std.fmt.bufPrint(&p.msg_buf, "{s} pc=0x{x}", .{ note, u.pc() }) };
                    }
                },
                .interrupted => {},
                .halted => return .{ .killed = "halted" },
                .other => |code| return .{ .killed = try std.fmt.bufPrint(&p.msg_buf, "sys: trap: unexpected exit 0x{x} pc=0x{x}", .{ code, u.pc() }) },
            }
        }
    }

    /// A stop point (design/epoch-0/self-host.md): if a debugger asked the
    /// process to stop here, saves its registers for /proc/n/regs and
    /// fpregs, and parks on the process's own thread until ctl start,
    /// holding no vCPU. Registers the debugger wrote are loaded back
    /// before it runs on. Returns the status it ends with if the machine
    /// is torn down meanwhile. A note doesn't end the stop; ctl kill does,
    /// and the note delivery after it kills the process.
    fn stopPoint(p: *Proc, vcpu: *executor.Lease, u: *engine.Ureg) RunError!?Status {
        // A stop request flags the process, and Ptraceme waits for a note,
        // which flags it too; the kernel decides.
        if (!p.stop_flag.swap(false, .acq_rel) and !p.note_flag.load(.acquire)) return null;
        if (!kern.wantStop()) return null;
        const j = p.job;
        var x: engine.Extra = undefined;
        try vcpu.getExtra(&x);
        p.dbgLock();
        p.dbg_ureg = u.*;
        p.dbg_extra = x;
        p.dbg_ureg_set = false;
        p.dbg_extra_set = false;
        p.dbg_stopped = true;
        p.dbg_lock.unlock();
        defer {
            p.dbgLock();
            p.dbg_stopped = false;
            if (p.dbg_ureg_set) {
                u.* = p.dbg_ureg;
                vcpu.setUreg(u);
            }
            if (p.dbg_extra_set) vcpu.setExtra(&p.dbg_extra);
            p.dbg_lock.unlock();
        }
        while (!kern.stopWait()) {
            if (j.stopping.load(.acquire)) {
                kern.unstop();
                return .{ .killed = if (j.timed_out.load(.acquire)) timeout_note else stopped_note };
            }
            if (kern.killed()) {
                kern.unstop();
                p.note_flag.store(true, .release);
                break;
            }
        }
        return null;
    }

    /// Delivers the process's next note, as 9front's donotify does: with a
    /// handler, pushes the Ureg and the note on the user stack (growing it)
    /// and enters the handler; without one, or for a note that arrives in
    /// the handler, or if the frame doesn't fit, returns the note the
    /// process dies with. `u` holds the current registers.
    fn deliver(p: *Proc, vcpu: *executor.Lease, u: *engine.Ureg) engine.Error!?[]const u8 {
        var msg: [kern.ERRMAX]u8 = undefined;
        switch (kern.popNote(&msg, u.pc())) {
            .none => return null,
            .kill, .kill_debug => return p.keepNote(&msg),
            .handle => {},
        }
        const f = u.notifyFrame(p.sys.notify, kern.ERRMAX) orelse return p.keepNote(&msg);
        const end = f.nureg + u.size();
        const sp = &p.space.?;
        if (!sp.writable(f.sp, end -% f.sp)) return p.keepNote(&msg);
        const w: usize = @intCast(u.wordSize());
        var words: [3 * 8]u8 = undefined;
        putWords(&words, w, &.{ 0, f.nureg, f.msg });
        var prev: [8]u8 = undefined;
        putWords(&prev, w, &.{p.noteureg});
        const zmsg = std.mem.sliceTo(&msg, 0);
        @memset(msg[zmsg.len..], 0);
        sp.write(f.nureg, u.bytes()) catch return p.keepNote(&msg);
        sp.write(f.msg, &msg) catch return p.keepNote(&msg);
        // The word under the Ureg is the previous saved Ureg.
        sp.write(f.nureg - w, prev[0..w]) catch return p.keepNote(&msg);
        sp.write(f.sp, words[0 .. 3 * w]) catch return p.keepNote(&msg);
        var x: engine.Extra = undefined;
        try vcpu.getExtra(&x);
        p.note_extra = x;
        p.noteureg = f.nureg;
        u.* = f.regs;
        vcpu.setUreg(u);
        return null;
    }

    /// noted(arg), as 9front's sysnoted and noted: restores the registers
    /// the handler was entered with (keeping the privileged state), or
    /// for NSAVE re-enters the handler's frame, or kills the process with
    /// the note for NDFLT. Outside a handler, anything but NRSTR fails
    /// with "bad arg in system call". Returns the note the process dies
    /// with, if it does.
    fn noted(p: *Proc, vcpu: *executor.Lease, u: *engine.Ureg, arg: i32) engine.Error!?[]const u8 {
        var msg: [kern.ERRMAX]u8 = undefined;
        const how: kern.Noted = @fromBackingInt(@intCast(arg));
        switch (kern.noted(how, &msg) catch {
            p.sys.traceRet("noted", -1);
            u.sysReturn(@bitCast(@as(i64, -1)));
            vcpu.setUreg(u);
            return null;
        }) {
            .kill, .kill_debug => return p.keepNote(&msg),
            .none, .handle => {},
        }
        if (p.note_extra) |x| {
            vcpu.setExtra(&x);
            p.note_extra = null;
        }
        const space = &p.space.?;
        const nureg = p.noteureg;
        var saved: [@sizeOf(engine.Ureg)]u8 = undefined;
        const w = u.wordSize();
        const n = u.size();
        if (nureg < w or nureg % w != 0) return suicide;
        const prev = space.readWord(nureg - w, w) catch return suicide;
        space.read(nureg, saved[0..n]) catch return suicide;
        var r = u.restored(saved[0..n]);
        switch (how) {
            .cont, .rstr => {
                p.noteureg = prev;
                if (!r.aligned() or !space.mapped(r.pc()) or !space.mapped(r.stackPointer())) return suicide;
            },
            .save => {
                const sp = nureg - 4 * w - kern.ERRMAX;
                var words: [2 * 8]u8 = undefined;
                putWords(&words, w, &.{ 0, nureg });
                if (!space.mapped(r.pc()) or sp % w != 0 or !space.writable(sp, 4 * w)) return suicide;
                space.write(sp, words[0 .. 2 * @as(usize, @intCast(w))]) catch return suicide;
                r.setNoteSave(sp, nureg);
            },
            // kern.noted kills for every other argument.
            else => unreachable,
        }
        p.sys.traceRet("noted", 0);
        u.* = r;
        vcpu.setUreg(u);
        // A note held while in the handler is delivered now, not at some
        // later exit (9front would take it at the next clock tick).
        p.note_flag.store(true, .release);
        return null;
    }

    /// Little-endian words of `w` bytes (4 or 8) from `vals` into `out`.
    fn putWords(out: []u8, w: u64, vals: []const u64) void {
        for (vals, 0..) |v, i| {
            if (w == 4) std.mem.writeInt(u32, out[i * 4 ..][0..4], @truncate(v), .little) else std.mem.writeInt(u64, out[i * 8 ..][0..8], v, .little);
        }
    }

    /// How long an rfork child's notes wait at most for its first syscall
    /// or fault (`Proc.fork_hold`).
    const fork_hold_ms = 100;

    /// 9front's exit status for a broken noted.
    const suicide = "Suicide";

    // The Linux ABI (design/epoch-0/linux-personality.md): exec of an
    // ELF binary, the exit loop's calls and signals, and clone.

    /// The environment a Linux program starts with, from /env: rc lists
    /// joined with spaces, `user` also as USER and LOGNAME, and rc's
    /// per-process variables left out. PATH and HOME get Linux defaults
    /// when they aren't set.
    ///
    /// 9front's own `path` and `home` are left out too (`nine_only`): a
    /// program that reads its environment without regard to case, as
    /// pnpm reads PATH and Windows ports do, would otherwise find two
    /// PATHs, and take whichever its hash map gives first. pnpm then ran
    /// lifecycle scripts with rc's `. /bin` for PATH and failed to spawn
    /// them, in a varying share of runs. A 9front program the Linux one
    /// runs gets them back from /env (`nineEnv`).
    ///
    /// `LINES` is left out under a terminal that follows vt's protocol
    /// (design/linux-window-tty.md), which keeps it in /env with `WINCH`:
    /// it's the size the window had when the program started, and ncurses
    /// and busybox take `LINES` over `TIOCGWINSZ`, so a program that kept
    /// it would draw at that height after a resize. The pty's size is the
    /// one that follows the window.
    fn linuxEnv(arena: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        var have_path = false;
        var have_home = false;
        const skip = [_][]const u8{ "prompt", "status", "pid", "apid", "timezone", "ifs", "rcname", "cflag", "0", "*" } ++ nine_only;
        const vt_size = if (kern.open("/env/WINCH", kern.OREAD)) |wfd| blk: {
            kern.close(wfd) catch {};
            break :blk true;
        } else |_| false;
        const fd = kern.open("/env", kern.OREAD) catch return out.items;
        defer kern.close(fd) catch {};
        var buf: [8192]u8 = undefined;
        var off: i64 = 0;
        while (true) {
            const n = kern.pread(fd, &buf, off) catch break;
            if (n == 0) break;
            off += @intCast(n);
            var i: usize = 0;
            while (i + 2 <= n) {
                const size = @as(usize, std.mem.readInt(u16, buf[i..][0..2], .little)) + 2;
                if (i + size > n or size < 43) break;
                const nlen = std.mem.readInt(u16, buf[i + 41 ..][0..2], .little);
                const name = buf[i + 43 ..][0..nlen];
                i += size;
                if (std.mem.indexOfScalar(u8, name, '#') != null or std.mem.indexOfScalar(u8, name, '=') != null) continue;
                var skipped = false;
                for (skip) |sk| if (std.mem.eql(u8, sk, name)) {
                    skipped = true;
                };
                if (skipped) continue;
                if (vt_size and std.mem.eql(u8, name, "LINES")) continue;
                var pbuf: [kern.ERRMAX + 8]u8 = undefined;
                const path = std.fmt.bufPrintSentinel(&pbuf, "/env/{s}", .{name}, 0) catch continue;
                const vfd = kern.open(path, kern.OREAD) catch continue;
                defer kern.close(vfd) catch {};
                var vbuf: [16384]u8 = undefined;
                const vn = kern.pread(vfd, &vbuf, 0) catch continue;
                var v = vbuf[0..vn];
                if (v.len > 0 and v[v.len - 1] == 0) v = v[0 .. v.len - 1];
                for (v) |*ch| if (ch.* == 0) {
                    ch.* = ' ';
                };
                if (std.mem.eql(u8, name, "user")) {
                    try out.append(arena, try std.fmt.allocPrint(arena, "USER={s}", .{v}));
                    try out.append(arena, try std.fmt.allocPrint(arena, "LOGNAME={s}", .{v}));
                }
                if (std.mem.eql(u8, name, "PATH")) have_path = true;
                if (std.mem.eql(u8, name, "HOME")) have_home = true;
                try out.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ name, v }));
            }
        }
        if (!have_path) try out.append(arena, "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin");
        if (!have_home) try out.append(arena, "HOME=/root");
        return out.items;
    }

    /// Loads Linux program `bytes`, found at `path`, into a new address
    /// space and makes it the process's, as exec does for an a.out: the
    /// process is unchanged until the image is built. With `vcpu` null
    /// (the first process) the exit loop sets the address space.
    fn execLinux(m: *Machine, p: *Proc, vcpu: ?*executor.Lease, arena: std.mem.Allocator, path: []const u8, bytes: []const u8, argv: []const []const u8, envp: []const []const u8) error{Failed}!void {
        const exe = elf.check(bytes, m.arch) catch return failWith(ebadexec);
        var interp: ?elf.Image = null;
        if (exe.interp) |ip| {
            // The loader's path is in the Linux view.
            const ib = readLinux(arena, ip) catch |err| return execError(err);
            interp = elf.check(ib, m.arch) catch return failWith(ebadexec);
        }
        // The files they came from, to fill their pages from as they're
        // touched (elf.load); without them, the pages are copied in.
        const exe_src = imageSrc(m.gpa, path, bytes, false);
        defer if (exe_src) |s| s.put();
        const interp_src = if (interp) |ii| imageSrc(m.gpa, exe.interp.?, ii.bytes, true) else null;
        defer if (interp_src) |s| s.put();
        var random: [16]u8 = undefined;
        m.entropy(&random);
        const caps = lexec.hwcap(m.arch, m.engine);
        const prog = lexec.build(m.gpa, m.engine, .{
            .arch = m.arch,
            .exe = &exe,
            .interp = if (interp) |*ii| ii else null,
            .exe_src = exe_src,
            .interp_src = interp_src,
            .path = path,
            .argv = argv,
            .envp = envp,
            .hwcaps = caps,
            .random = random,
        }) catch |err| return failWith(switch (err) {
            error.BadElf, error.NotElf => ebadexec,
            else => "virtual memory allocation failed",
        });
        if (vcpu) |v| v.setAddressSpace(prog.mm.as) catch {
            prog.mm.put();
            return failWith("virtual memory allocation failed");
        };

        // Committed.
        const j = p.job;
        if (p.lx) |l| {
            const old = l.mm;
            l.mm = prog.mm;
            // /proc/n/mem may be reading through the old space.
            p.dbgLock();
            p.as = prog.mm.as;
            old.put();
            p.dbg_lock.unlock();
            l.sig.execReset();
            l.keepcaps = false;
            l.execFds();
            l.vdso = prog.vdso;
        } else {
            const l = m.gpa.create(lsys.Process) catch {
                prog.mm.put();
                return failWith("no memory");
            };
            l.* = .{
                .gpa = m.gpa,
                .io = m.io,
                .arch = m.arch,
                .pid = p.pid,
                .mm = prog.mm,
                .host = .{ .ctx = j, .kill = linuxKill, .pgidOf = linuxPgid, .prlimitOf = linuxPrlimit, .bridge = linuxBridge },
                .pgid = if (p.pgid != 0) p.pgid else p.pid,
                .sid = p.pid,
                .hwcap = caps.hwcap,
                .hwcap2 = caps.hwcap2,
                .vdso = prog.vdso,
                .ncpu = j.ncpu,
                .mem_limit = m.plan.memory orelse engine.default_memory,
                .console_tty = m.opts.console_tty,
                .trace = m.opts.trace,
                .trace_lock = &j.trace_lock,
            };
            l.newGroup() catch {
                m.gpa.destroy(l);
                prog.mm.put();
                return failWith("no memory");
            };
            p.dbgLock();
            if (p.as) |old| {
                if (p.space) |*s| s.release(old);
                p.space = null;
                old.destroy();
            }
            l.cpu0 = lsys.cputime.thread();
            j.lockSpin();
            p.lx = l;
            p.as = prog.mm.as;
            j.lock.unlock();
            p.dbg_lock.unlock();
            p.noteureg = 0;
            p.note_extra = null;
        }
        const l = p.lx.?;
        l.setExe(realLinux(arena, path));
        if (!kc.inView()) kc.setSlash(true) catch {};
        kern.execNotes();
        kern.setNotify(true);
        p.ureg = lexec.initRegs(m.arch, prog.entry, prog.sp);
        p.extra = .initExec(m.arch);
        if (p.image) |b| m.gpa.free(b);
        p.image = null;
        p.noteMem();
        kern.setArgs(argv);
        kern.closeExec();
        var name_buf: [kern.ERRMAX]u8 = undefined;
        kern.setText(std.fmt.bufPrintSentinel(&name_buf, "{s}", .{basename(path)}, 0) catch "a.out");
        p.vforkRelease();
    }

    /// The file at `path` as an mm.Src, if it holds `bytes`, the image
    /// exec read from it: looked up where exec read it, in the current
    /// view and then the Linux view for a program (exec's callers read it
    /// from one or the other), and with `linux_only` in the Linux view
    /// alone, for the interpreter, which readLinux reads only there. Null
    /// when none holds it (a program loaded from the host, or a file
    /// replaced since), and the image is copied in instead. While a
    /// process maps a program's file, the file is busy: a Linux open of it
    /// for writing fails with ETXTBSY (LazyFile.openExec).
    fn imageSrc(gpa: std.mem.Allocator, path: []const u8, bytes: []const u8, linux_only: bool) ?*lmm.Src {
        var zbuf: [4096]u8 = undefined;
        const zpath = std.fmt.bufPrintSentinel(&zbuf, "{s}", .{path}, 0) catch return null;
        const in_view = kc.inView();
        for ([_]bool{ false, true }) |linux| {
            if (linux_only and !linux) continue;
            if (linux and in_view and !linux_only) break;
            const swap = linux and !in_view;
            if (swap) kc.setSlash(true) catch continue;
            defer if (swap) kc.setSlash(false) catch {};
            const fd = kern.open(zpath, kern.OREAD) catch continue;
            defer kern.close(fd) catch {};
            const lf = lsys.LazyFile.openExec(gpa, fd, bytes, !linux_only) orelse continue;
            return &lf.src;
        }
        return null;
    }

    /// Reads a file by its path in the Linux view, from either view. A
    /// `#L` path doesn't cross the mounts on #L, as no `#` path does, so
    /// from the 9front view the process's root is the Linux view's for
    /// the read.
    fn readLinux(arena: std.mem.Allocator, path: []const u8) RunError![]u8 {
        const swap = !kc.inView();
        if (swap) kc.setSlash(true) catch return error.NotFound;
        defer if (swap) kc.setSlash(false) catch {};
        return readFile(arena, try arena.dupeSentinel(u8, path, 0));
    }

    /// `path` in the Linux view made absolute with its symbolic links
    /// followed, as Linux's /proc/self/exe names the file it runs:
    /// programs such as zig find their installation from it, and run
    /// through a link (/usr/bin/zig -> /opt/zig/zig) they'd look beside
    /// the link. `path` itself if it can't be resolved.
    fn realLinux(arena: std.mem.Allocator, path: []const u8) []const u8 {
        const swap = !kc.inView();
        if (swap) kc.setSlash(true) catch return path;
        defer if (swap) kc.setSlash(false) catch {};
        var cwd_buf: [4096]u8 = undefined;
        var todo: []const u8 = if (path.len > 0 and path[0] == '/') path else blk: {
            const cwd = kc.getcwd(&cwd_buf) catch return path;
            break :blk std.fmt.allocPrint(arena, "{s}/{s}", .{ cwd, path }) catch return path;
        };
        var out: std.ArrayList(u8) = .empty;
        var link_buf: [4096]u8 = undefined;
        var links: usize = 0;
        var i: usize = 0;
        while (i < todo.len) {
            while (i < todo.len and todo[i] == '/') i += 1;
            const j = std.mem.indexOfScalarPos(u8, todo, i, '/') orelse todo.len;
            const elem = todo[i..j];
            i = j;
            if (elem.len == 0 or std.mem.eql(u8, elem, ".")) continue;
            if (std.mem.eql(u8, elem, "..")) {
                out.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0);
                continue;
            }
            const save = out.items.len;
            out.append(arena, '/') catch return path;
            out.appendSlice(arena, elem) catch return path;
            const z = arena.dupeSentinel(u8, out.items, 0) catch return path;
            const target = kern.readlink(z, &link_buf) catch continue;
            links += 1;
            if (links > 40 or target.len == 0) return path;
            out.shrinkRetainingCapacity(if (target[0] == '/') 0 else save);
            todo = std.fmt.allocPrint(arena, "{s}/{s}", .{ target, todo[i..] }) catch return path;
            i = 0;
        }
        return if (out.items.len == 0) "/" else out.items;
    }

    /// Finds a program in the Linux view as a Linux shell would: a name
    /// with a slash as it is, and a bare name along PATH.
    fn findLinux(arena: std.mem.Allocator, name: []const u8, path_var: []const u8) ?[]const u8 {
        if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
        const swap = !kc.inView();
        if (swap) kc.setSlash(true) catch return null;
        defer if (swap) kc.setSlash(false) catch {};
        var it = std.mem.tokenizeScalar(u8, path_var, ':');
        while (it.next()) |dir| {
            const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch return null;
            const z = arena.dupeSentinel(u8, full, 0) catch return null;
            var st: [512]u8 = undefined;
            const n = kern.stat(z, &st) catch continue;
            if (n >= 25 and std.mem.readInt(u32, st[21..25], .little) & 0x80000000 == 0) return full;
        }
        return null;
    }

    /// execve from a Linux process: follows #! lines as Linux does (the
    /// interpreter, its one optional argument, the script's path, then
    /// the caller's arguments after argv[0]) and loads the ELF binary.
    fn linuxExec(m: *Machine, p: *Proc, vcpu: ?*executor.Lease, e: lsys.Exec) error{Failed}!void {
        return m.linuxExecPath(p, vcpu, e.path, @ptrCast(e.argv), @ptrCast(e.envp));
    }

    fn linuxExecPath(m: *Machine, p: *Proc, vcpu: ?*executor.Lease, path0: []const u8, argv0: []const []const u8, envp: []const []const u8) error{Failed}!void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var path: []const u8 = path0;
        var bytes = readLinux(arena, path) catch |err| return execError(err);
        var argv: []const []const u8 = argv0;
        var depth: usize = 0;
        // Set when `#!/bin/rc` became 9front's rc (below).
        var nine_rc = false;
        while (std.mem.startsWith(u8, bytes, "#!")) : (depth += 1) {
            if (depth >= 4) return failWith("too many levels of interpreters");
            const head = bytes[0..@min(bytes.len, 256)];
            const nl = std.mem.indexOfScalar(u8, head, '\n') orelse head.len;
            const line = std.mem.trim(u8, head[2..nl], " \t\r");
            if (line.len == 0) return failWith(ebadexec);
            const sp = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
            var interp = line[0..sp];
            const arg = std.mem.trim(u8, line[sp..], " \t");
            // `#!/bin/rc` is a 9front script, such as h9's own wsmount: a
            // Linux root has no /bin/rc, so it's 9front's, in the Linux
            // view at /9/bin/rc. A root that has its own /bin/rc keeps it.
            const rc_bytes: ?[]u8 = if (std.mem.eql(u8, interp, "/bin/rc")) readLinux(arena, interp) catch |err| switch (err) {
                error.NotFound => blk: {
                    interp = "/9/bin/rc";
                    nine_rc = true;
                    break :blk null;
                },
                else => return execError(err),
            } else null;
            var next: std.ArrayList([]const u8) = .empty;
            next.append(arena, interp) catch return failWith("no memory");
            if (arg.len > 0) next.append(arena, arg) catch return failWith("no memory");
            next.append(arena, path) catch return failWith("no memory");
            if (argv.len > 1) next.appendSlice(arena, argv[1..]) catch return failWith("no memory");
            argv = next.items;
            path = interp;
            bytes = rc_bytes orelse readLinux(arena, path) catch |err| return execError(err);
        }
        if (!elf.isElf(bytes)) {
            // A 9front program: exec it as a 9front process does, back in
            // the 9front view, with the environment written to a new
            // Egrp (design/0018, "Environment").
            _ = aout.parse(bytes) catch return failWith(ebadexec);
            const v = vcpu orelse return failWith(ebadexec);
            if (nine_rc) {
                // exec would read the script's `#!/bin/rc` again in the
                // Linux view, so it runs rc itself, and rc opens the script
                // in the 9front view, where /9/x is /x.
                const zargv = arena.alloc([:0]u8, argv.len) catch return failWith("no memory");
                for (argv, zargv) |a, *z| z.* = arena.dupeSentinel(u8, if (std.mem.startsWith(u8, a, "/9/")) a[2..] else a, 0) catch return failWith("no memory");
                try m.exec(p, v, .{ .path = arena.dupeSentinel(u8, path, 0) catch return failWith("no memory"), .argv = zargv });
                nineEnv(envp);
                return;
            }
            const zargv = arena.alloc([:0]u8, argv0.len) catch return failWith("no memory");
            for (argv0, zargv) |a, *z| z.* = arena.dupeSentinel(u8, a, 0) catch return failWith("no memory");
            try m.exec(p, v, .{ .path = arena.dupeSentinel(u8, path0, 0) catch return failWith("no memory"), .argv = zargv });
            nineEnv(envp);
            return;
        }
        return m.execLinux(p, vcpu, arena, path, bytes, argv, envp);
    }

    /// 9front's variables that a Linux program doesn't see (`linuxEnv`),
    /// since they differ from Linux's only in case.
    const nine_only = [_][]const u8{ "path", "home" };

    /// Writes a Linux process's environment into a new, clean Egrp for
    /// the 9front program it execs. `path` is an rc list again. The
    /// variables `linuxEnv` kept from the Linux program come back from
    /// /env as it was, unless `envp` sets them.
    fn nineEnv(envp: []const []const u8) void {
        var kept: [nine_only.len]?[]const u8 = @splat(null);
        var kept_buf: [nine_only.len][4096]u8 = undefined;
        for (nine_only, &kept, &kept_buf) |name, *k, *b| k.* = readEnv(name, b);
        kern.rfork(kern.RF.CENVG) catch return;
        for (nine_only, kept) |name, k| {
            const v = k orelse continue;
            const set = for (envp) |e| {
                if (e.len > name.len and e[name.len] == '=' and std.mem.startsWith(u8, e, name)) break true;
            } else false;
            if (!set) putEnv(name, v) catch {};
        }
        comptime std.debug.assert(std.mem.eql(u8, nine_only[0], "path"));
        var have_path = kept[0] != null;
        for (envp) |e| {
            const eq = std.mem.indexOfScalar(u8, e, '=') orelse continue;
            const name = e[0..eq];
            if (name.len == 0 or name.len > 64 or std.mem.indexOfScalar(u8, name, '/') != null) continue;
            if (std.mem.eql(u8, name, "path")) {
                have_path = true;
                var buf: [4096]u8 = undefined;
                var n: usize = 0;
                var it = std.mem.tokenizeScalar(u8, e[eq + 1 ..], ' ');
                while (it.next()) |el| {
                    if (n + el.len + 1 > buf.len) break;
                    @memcpy(buf[n..][0..el.len], el);
                    buf[n + el.len] = 0;
                    n += el.len + 1;
                }
                putEnv(name, buf[0..n]) catch {};
                continue;
            }
            putEnv(name, e[eq + 1 ..]) catch {};
        }
        if (!have_path) putEnv("path", ".\x00/bin\x00") catch {};
    }

    /// Serves a Linux process's syscall exit. Returns the status when the
    /// process exits.
    fn linuxSyscall(m: *Machine, p: *Proc, l: *lsys.Process, vcpu: *executor.Lease, u: *engine.Ureg) RunError!?Status {
        // See the 9front branch of `loop`.
        if (p.note_flag.load(.acquire)) kern.interrupt(kern.self());
        if (u.* == .i386) {
            const r = &u.i386;
            // On 386 only int 0x80 is a Linux call: INT $64, 9front's, is
            // a general protection fault, SIGSEGV (design/epoch-0/linux-i386.md).
            if (r.trap != engine.ia32.vector_linux) {
                const a = l.sig.actions[lsig.SIGSEGV];
                if (a.handler == lsig.SIG_DFL or a.handler == lsig.SIG_IGN or l.sig.mask & lsig.bit(lsig.SIGSEGV) != 0) {
                    return .{ .killed = lsig.deathNote(lsig.SIGSEGV, &p.msg_buf) };
                }
                _ = l.sig.post(lsig.SIGSEGV, .{ .code = lsig.SI_KERNEL });
                return null;
            }
            // set_thread_area and get_thread_area: the TLS segment's base,
            // which is the vCPU's, as amd64's FS base is.
            if (r.ax == 243 or r.ax == 244) {
                try vcpu.getExtra(&p.extra);
                const v = threadArea(l, &p.extra.i386, r.ax == 243, r.bx);
                l.traceLine("{s}(0x{x}) = {d}", .{ if (r.ax == 243) "set_thread_area" else "get_thread_area", r.bx, v });
                if (r.ax == 243 and v == 0) vcpu.setExtra(&p.extra);
                r.ax = @truncate(@as(u64, @bitCast(v)));
                vcpu.setUreg(u);
                return null;
            }
        }
        // amd64's arch_prctl sets the FS and GS bases, which are the vCPU's.
        if (u.* == .amd64 and u.amd64.ax == 158) {
            const ARCH_SET_GS = 0x1001;
            const ARCH_SET_FS = 0x1002;
            const ARCH_GET_FS = 0x1003;
            const ARCH_GET_GS = 0x1004;
            const r = &u.amd64;
            try vcpu.getExtra(&p.extra);
            const v: i64 = switch (r.di) {
                ARCH_SET_FS => blk: {
                    if (r.si >= lmm.Layout.of(.amd64).user_top) break :blk -attr.E.PERM;
                    p.extra.amd64.tls = r.si;
                    vcpu.setExtra(&p.extra);
                    break :blk 0;
                },
                ARCH_GET_FS => if (l.writeU64(r.si, p.extra.amd64.tls)) 0 else |_| -attr.E.FAULT,
                // GS base: 64-bit Wine keeps the Windows TEB there.
                ARCH_SET_GS => blk: {
                    if (r.si >= lmm.Layout.of(.amd64).user_top) break :blk -attr.E.PERM;
                    p.extra.amd64.gs = r.si;
                    vcpu.setExtra(&p.extra);
                    break :blk 0;
                },
                ARCH_GET_GS => if (l.writeU64(r.si, p.extra.amd64.gs)) 0 else |_| -attr.E.FAULT,
                else => -attr.E.INVAL,
            };
            r.ax = @bitCast(v);
            vcpu.setUreg(u);
            return null;
        }
        const out = lsys.dispatch(l, u);
        p.noteMem();
        switch (out) {
            .ret => |r| {
                lsys.setReturn(u, r);
                vcpu.setUreg(u);
            },
            .exits => |s| {
                // linuxEnd releases the thread's futexes.
                setExits(s);
                return .{ .exited = s };
            },
            .clone => |cl| {
                try vcpu.getExtra(&p.extra);
                const r = m.linuxClone(p, l, u, cl);
                lsys.setReturn(u, @bitCast(r));
                vcpu.setUreg(u);
            },
            .exec => |e| {
                defer e.deinit(m.gpa);
                if (l.g.count() > 1) switch (m.groupExec(p, l, vcpu, e)) {
                    // The leader runs the new image; this thread is gone.
                    .handed_off => {
                        l.thread_exit = true;
                        return .{ .exited = "" };
                    },
                    .failed => {
                        const r = lsys.kerr();
                        l.traceLine("execve = {d} '{s}'", .{ r, kern.errstr() });
                        lsys.setReturn(u, @bitCast(r));
                        vcpu.setUreg(u);
                        return null;
                    },
                    .alone => {},
                };
                if (m.linuxExec(p, vcpu, e)) |_| {
                    // A 9front program has replaced the Linux state.
                    if (p.lx) |nl| nl.traceLine("execve = 0", .{}) else p.sys.traceRet("exec", 0);
                    u.* = p.ureg;
                    vcpu.setExtra(&p.extra);
                } else |_| {
                    const r = lsys.kerr();
                    l.traceLine("execve = {d} '{s}'", .{ r, kern.errstr() });
                    lsys.setReturn(u, @bitCast(r));
                }
                vcpu.setUreg(u);
            },
            .sigreturn => {
                var x: engine.Extra = undefined;
                try vcpu.getExtra(&x);
                lsig.restore(l, &l.sig, u, &x) catch return .{ .killed = lsig.deathNote(lsig.SIGSEGV, &p.msg_buf) };
                vcpu.setExtra(&x);
                vcpu.setUreg(u);
                // A signal the handler held back can go now.
                if (l.sig.deliverable()) p.note_flag.store(true, .release);
            },
        }
        return null;
    }

    /// set_thread_area (`set`) or get_thread_area of a struct user_desc:
    /// i386 Linux's three TLS segments, GDT entries 6 to 8, whose bases are
    /// thread pointers that `Extra.tls` and `Extra.tls_more` carry
    /// (design/epoch-0/linux-i386.md, "TLS"). libc takes one for %gs, and
    /// 32-bit Wine another for %fs. Entry -1 asks for a free one, as on
    /// Linux; an empty descriptor frees the entry it names. Segments stay
    /// flat whatever limit is asked for, so only the base is kept.
    fn threadArea(l: *lsys.Process, x: *engine.X86Extra, set: bool, desc_va: u64) i64 {
        var d: [4]u32 = undefined;
        l.readMem(desc_va, std.mem.sliceAsBytes(&d)) catch return -attr.E.FAULT;
        const first = lsig.i386_tls_entry;
        const n = lsig.i386_tls_entries;
        var entry = d[0];
        if (set and entry == 0xffff_ffff) {
            const free = for (0..n) |i| {
                if (x.tls_used & (@as(u8, 1) << @intCast(i)) == 0) break i;
            } else return -attr.E.SRCH;
            entry = first + @as(u32, @intCast(free));
            l.writeU32(desc_va, entry) catch return -attr.E.FAULT;
        }
        if (entry < first or entry >= first + n) return -attr.E.INVAL;
        const i = entry - first;
        const bit = @as(u8, 1) << @intCast(i);
        const base: *u64 = if (i == 0) &x.tls else &x.tls_more[i - 1];
        if (set) {
            // Linux's LDT_empty and LDT_zero: a descriptor that clears the
            // entry (read_exec_only and seg_not_present, and nothing else).
            const empty = d[1] == 0 and d[2] == 0 and (d[3] & 0x7f == 0x28 or d[3] & 0x7f == 0);
            base.* = d[1];
            if (empty) x.tls_used &= ~bit else x.tls_used |= bit;
            return 0;
        }
        // A flat, 32-bit, writable data segment in pages, as set.
        d = .{ entry, @truncate(base.*), 0xfffff, 0x51 };
        l.writeMem(desc_va, std.mem.sliceAsBytes(&d)) catch return -attr.E.FAULT;
        return 0;
    }

    /// Sets the stack pointer of a Linux call's registers.
    fn setSp(u: *engine.Ureg, sp: u64) void {
        switch (u.*) {
            inline else => |*r| r.sp = @truncate(sp),
        }
    }

    fn setTls(x: *engine.Extra, v: u64) void {
        switch (x.*) {
            inline else => |*e| e.tls = v,
        }
    }

    /// An execve handed from a thread to its leader (design/0049-linux-
    /// threads.md): the new image runs with the leader's pid, as Linux
    /// gives it.
    const ExecReq = struct {
        e: lsys.Exec,
        done: executor.Event = .{},
        ok: bool = false,
        err: [kern.ERRMAX]u8 = undefined,
    };

    const exec_note = "h9: execve";

    /// execve in a process with other threads: they're killed first. The
    /// leader execs itself once it's alone (`.alone`); another thread
    /// hands the exec to the leader and ends (`.handed_off`). A path that
    /// doesn't name a file fails before any thread is killed, so execvp's
    /// search along PATH leaves them be.
    fn groupExec(m: *Machine, p: *Proc, l: *lsys.Process, vcpu: *executor.Lease, e: lsys.Exec) enum { alone, handed_off, failed } {
        _ = vcpu;
        {
            const swap = !kc.inView();
            if (swap) kc.setSlash(true) catch {};
            defer if (swap) kc.setSlash(false) catch {};
            var st: [512]u8 = undefined;
            _ = kern.stat(e.path, &st) catch return .failed;
        }
        const g = l.g;
        if (!g.beginExec(l.pid)) return .failed;
        var buf: [256]u32 = undefined;
        for (g.others(l.pid, &buf)) |tid| {
            if (tid != g.tgid) _ = kern.postNote(tid, "kill", .user) catch {};
        }
        if (l.isLeader()) {
            m.waitAlone(p, g, 1);
            g.endExec();
            return .alone;
        }
        var req: ExecReq = .{ .e = e };
        g.exec_req = &req;
        _ = kern.postNote(g.tgid, exec_note, .user) catch {};
        req.done.wait(m.io);
        if (req.ok) return .handed_off;
        kern.setErrstr(std.mem.sliceTo(&req.err, 0));
        return .failed;
    }

    /// Waits until the group has `n` members, or the job stops.
    fn waitAlone(m: *Machine, p: *Proc, g: *lsys.Group, n: usize) void {
        _ = m;
        while (g.count() > n and !p.job.stopping.load(.acquire)) kern.sleep(2) catch {};
    }

    /// The leader's side of a thread's execve: once only it and the
    /// thread are left, runs the exec, and tells the thread how it went.
    /// Returns whether there was one.
    fn leaderExec(m: *Machine, p: *Proc, vcpu: *executor.Lease, u: *engine.Ureg) bool {
        const l = p.lx.?;
        const g = l.g;
        const req: *ExecReq = @ptrCast(@alignCast(g.exec_req orelse return false));
        g.exec_req = null;
        m.waitAlone(p, g, 2);
        if (m.linuxExec(p, vcpu, req.e)) |_| {
            req.ok = true;
            if (p.lx) |nl| {
                nl.restart = null;
                nl.traceLine("execve = 0 (from a thread)", .{});
            }
            u.* = p.ureg;
            vcpu.setExtra(&p.extra);
            vcpu.setUreg(u);
        } else |_| {
            const t = kern.errstr();
            const n = @min(t.len, req.err.len - 1);
            @memcpy(req.err[0..n], t[0..n]);
            req.err[n] = 0;
        }
        g.endExec();
        req.done.set(m.io);
        return true;
    }

    /// fork, vfork and clone: a child with a copy of the address space
    /// or, for vfork, the same one, while the parent waits for the child
    /// to exec or exit; or, with CLONE_THREAD, a thread: a process in the
    /// caller's thread group, sharing its memory (design/0049-linux-
    /// threads.md). Returns 0 in the child, and the child's pid (tid) or
    /// -errno in the caller.
    fn linuxClone(m: *Machine, p: *Proc, l: *lsys.Process, u: *const engine.Ureg, cl: lsys.Clone) i64 {
        const vfork = cl.flags & lsys.CLONE_VFORK != 0;
        const thread = cl.flags & lsys.CLONE_THREAD != 0;
        const share = cl.flags & lsys.CLONE_VM != 0;
        const j = p.job;
        const c = j.newProc(if (p.serving) .serving else .program) catch return -attr.E.AGAIN;
        const cx = m.gpa.create(lsys.Process) catch {
            j.dropProc(c);
            return -attr.E.NOMEM;
        };
        if (thread) {
            cx.* = l.threadChild(c.pid);
        } else {
            const cm = if (share) l.mm.get() else l.mm.fork() catch {
                m.gpa.destroy(cx);
                j.dropProc(c);
                return -attr.E.NOMEM;
            };
            cx.* = l.forkChild(c.pid, cm) catch {
                m.gpa.destroy(cx);
                cm.put();
                j.dropProc(c);
                return -attr.E.NOMEM;
            };
        }
        cx.joinGroup() catch {
            cx.mm.put();
            m.gpa.destroy(cx);
            j.dropProc(c);
            return -attr.E.NOMEM;
        };
        c.lx = cx;
        c.as = cx.mm.as;
        c.ureg = u.*;
        lsys.setReturn(&c.ureg, 0);
        if (cl.stack != 0) setSp(&c.ureg, cl.stack);
        c.extra = p.extra;
        if (cl.flags & lsys.CLONE_SETTLS != 0) setTls(&c.extra, cl.tls);
        if (cl.flags & lsys.CLONE_CHILD_CLEARTID != 0) cx.clear_tid = cl.ctid;
        if (cl.flags & lsys.CLONE_CHILD_SETTID != 0) cx.writeU32(cl.ctid, c.pid) catch {};
        if (cl.flags & lsys.CLONE_PARENT_SETTID != 0) l.writeU32(cl.ptid, c.pid) catch {};
        var done: executor.Event = .{};
        if (vfork) c.vfork_done = &done;
        c.noteMem();
        var flag: c_int = kern.RF.PROC;
        if (cl.flags & lsys.CLONE_FILES == 0) flag |= kern.RF.FDG;
        // A thread's exit leaves no wait record: the group's is the leader's.
        // Its children are the leader's too, for any thread to wait for.
        if (thread) flag |= kern.RF.NOWAIT | kern.RF.LXTHREAD;
        const pid = c.pid;
        kern.fork(flag, pid, Proc, childMain, c) catch {
            c.dropLinux();
            j.dropProc(c);
            return -attr.E.AGAIN;
        };
        if (vfork) done.wait(m.io);
        return pid;
    }

    /// Delivers a Linux process's signals (design/0018, "Signals"): turns
    /// its queued notes into pending signals, then runs the default action
    /// of the next deliverable one or enters its handler with a frame on
    /// the stack. A call that returned EINTR is restarted when no handler
    /// ran, or when the handler has SA_RESTART. Returns the note the
    /// process dies with, if it does.
    fn deliverLinux(m: *Machine, p: *Proc, vcpu: *executor.Lease, u: *engine.Ureg, flagged: bool) engine.Error!?[]const u8 {
        const l = p.lx.?;
        if (flagged) {
            var msg: [kern.ERRMAX]u8 = undefined;
            while (true) {
                switch (kern.popNote(&msg, u.pc())) {
                    .none => break,
                    .kill, .kill_debug => return lsig.deathNote(lsig.SIGKILL, &p.msg_buf),
                    .handle => {},
                }
                var tmp: [kern.ERRMAX]u8 = undefined;
                _ = kern.noted(.cont, &tmp) catch {};
                const text = std.mem.sliceTo(&msg, 0);
                if (std.mem.eql(u8, text, exec_note)) {
                    if (m.leaderExec(p, vcpu, u)) {
                        // A 9front program may have replaced the Linux state.
                        if (p.lx == null) return null;
                        l.sig.pending = 0;
                    }
                    continue;
                }
                // A window's resize, not a keyboard's interrupt
                // (design/linux-window-tty.md): its bridge sends SIGWINCH.
                if (std.mem.eql(u8, text, "interrupt") and lsys.resizeNote(l)) continue;
                // A note no signal stands for kills, as it does a 9front
                // process without a handler.
                const ns = lsig.noteSignal(text) orelse return p.keepNote(&msg);
                // A process's signal that this thread blocks goes to one
                // that doesn't, if there is one (design/epoch-0/linux-threads.md).
                if (ns.signo != lsig.SIGKILL and l.sig.mask & lsig.bit(ns.signo) != 0 and !lsig.isThreadNote(text)) {
                    if (l.g.unblocked(l.pid, ns.signo)) |tid| {
                        var nb: [32]u8 = undefined;
                        if (kern.postNote(tid, lsig.threadNote(ns.signo, &nb), .user) catch false) continue;
                    }
                }
                _ = l.sig.post(ns.signo, ns.info);
            }
        }
        lsys.signalPosted(l);
        while (l.sig.next()) |signo| {
            const a = l.sig.actions[signo];
            if (a.handler == lsig.SIG_IGN) continue;
            if (a.handler == lsig.SIG_DFL) switch (lsig.defaultAction(signo)) {
                // Stops are job control's: until then they're ignored.
                .ignore, .cont, .stop => continue,
                .term, .core => return lsig.deathNote(signo, &p.msg_buf),
            };
            if (l.restart) |r| {
                l.restart = null;
                if (a.flags & lsig.SA_RESTART != 0 and !r.always_eintr) rewind(u, r);
            }
            const saved = l.sig.suspend_mask orelse l.sig.mask;
            l.sig.suspend_mask = null;
            var x: engine.Extra = undefined;
            try vcpu.getExtra(&x);
            lsig.setup(l, &l.sig, u, &x, .{
                .signo = signo,
                .info = l.sig.info[signo],
                .act = a,
                .saved_mask = saved,
                .vdso = l.vdso,
                .vdso_sigreturn = elf.vdso_sigreturn_off,
            }) catch return lsig.deathNote(lsig.SIGSEGV, &p.msg_buf);
            l.sig.mask |= a.mask | (if (a.flags & lsig.SA_NODEFER != 0) 0 else lsig.bit(signo));
            l.sig.mask &= ~lsig.unblockable;
            if (a.flags & lsig.SA_RESETHAND != 0) l.sig.actions[signo] = .{};
            vcpu.setUreg(u);
            return null;
        }
        if (l.restart) |r| {
            l.restart = null;
            if (l.sig.suspend_mask) |sm| {
                l.sig.mask = sm;
                l.sig.suspend_mask = null;
            }
            rewind(u, r);
            vcpu.setUreg(u);
        }
        return null;
    }

    /// Backs the registers up to the syscall instruction, with its number
    /// and first argument as they were, so it runs again.
    fn rewind(u: *engine.Ureg, r: lsys.Process.Restart) void {
        switch (u.*) {
            .arm64 => |*a| {
                a.pc = r.pc - 4;
                a.r[0] = r.arg0;
            },
            .amd64 => |*a| {
                a.pc = r.pc - 2;
                a.ax = r.nr;
            },
            // int 0x80, two bytes.
            .i386 => |*a| {
                a.pc = @truncate(r.pc - 2);
                a.ax = @truncate(r.nr);
            },
        }
    }

    /// devlinux's text files (src/kern/dev/linux.zig): /proc and /sys files
    /// made from the machine's state. `aux` is the process, for /proc/n
    /// files; the machine is the reader's. Runs on the reading thread,
    /// with the process's note lock held, so it doesn't block.
    fn linuxGen(aux: ?*anyopaque, name_z: [*:0]const u8, pid: c_ulong, buf: [*]u8, n: c_int) callconv(.c) c_int {
        _ = pid;
        var w: std.Io.Writer = .fixed(buf[0..@intCast(n)]);
        const name = std.mem.span(name_z);
        const eq = std.mem.eql;
        if (aux) |a| {
            const p: *Proc = @ptrCast(@alignCast(a));
            if (eq(u8, name, "maps")) {
                if (p.lx) |l| l.mm.mapsText(&w);
            } else if (eq(u8, name, "mounts")) {
                w.writeAll("rootfs / rootfs rw 0 0\n") catch {};
            } else return -1;
            return @intCast(w.end);
        }
        const reader: *Proc = @ptrCast(@alignCast(kern.aux() orelse return -1));
        const j = reader.job;
        const ncpu = j.ncpu;
        const arm = j.m.arch == .arm64;
        if (eq(u8, name, "cpuinfo")) {
            for (0..ncpu) |i| {
                if (arm) {
                    // Features names what AT_HWCAP does (lexec.hwcap).
                    w.print("processor\t: {d}\nBogoMIPS\t: 48.00\nFeatures\t: ", .{i}) catch {};
                    engine.arm64_hwcap.writeNames(&w, lexec.hwcap(.arm64, j.m.engine)) catch {};
                    w.writeAll("\nCPU implementer\t: 0x00\nCPU architecture: 8\nCPU variant\t: 0x0\nCPU part\t: 0x000\nCPU revision\t: 0\n\n") catch {};
                } else if (j.m.arch == .amd64) {
                    // x86-64-v2, which hx64 has, and every host the other
                    // engines run amd64 on.
                    w.print("processor\t: {d}\nvendor_id\t: h9\ncpu family\t: 6\nmodel\t\t: 0\nmodel name\t: h9 virtual CPU\ncpu cores\t: {d}\nflags\t\t: fpu tsc cx8 cmov mmx fxsr sse sse2 pni ssse3 cx16 sse4_1 sse4_2 popcnt\n\n", .{ i, ncpu }) catch {};
                } else {
                    w.print("processor\t: {d}\nvendor_id\t: h9\ncpu family\t: 6\nmodel\t\t: 0\nmodel name\t: h9 virtual CPU\ncpu cores\t: {d}\nflags\t\t: fpu tsc cx8 cmov mmx fxsr sse sse2\n\n", .{ i, ncpu }) catch {};
                }
            }
        } else if (eq(u8, name, "meminfo")) {
            const total_kb = (j.m.plan.memory orelse engine.default_memory) / 1024;
            var used_kb: u64 = 0;
            {
                j.lockSpin();
                defer j.lock.unlock();
                // Threads of a Linux process share its Mm, and each one's
                // mem_kb is the whole of it: count each Mm once.
                for (j.procs.items, 0..) |q, i| {
                    if (q.lx) |l| {
                        const shared = for (j.procs.items[0..i]) |o| {
                            if (o.lx) |ol| if (ol.mm == l.mm) break true;
                        } else false;
                        if (shared) continue;
                    }
                    used_kb += q.mem_kb.load(.acquire);
                }
            }
            const free_kb = total_kb -| used_kb;
            w.print("MemTotal:       {d: >8} kB\nMemFree:        {d: >8} kB\nMemAvailable:   {d: >8} kB\nBuffers:               0 kB\nCached:                0 kB\nSwapTotal:             0 kB\nSwapFree:              0 kB\n", .{ total_kb, free_kb, free_kb }) catch {};
        } else if (eq(u8, name, "stat")) {
            w.writeAll("cpu  0 0 0 0 0 0 0 0 0 0\n") catch {};
            for (0..ncpu) |i| w.print("cpu{d} 0 0 0 0 0 0 0 0 0 0\n", .{i}) catch {};
            const boot = @divTrunc(kern.wallNs() - (kern.monoNs() - j.start_ns), std.time.ns_per_s);
            w.print("intr 0\nctxt 0\nbtime {d}\nprocesses {d}\nprocs_running 1\nprocs_blocked 0\n", .{ boot, j.next_pid -| 1 }) catch {};
        } else if (eq(u8, name, "uptime")) {
            const up_ns = kern.monoNs() - j.start_ns;
            const cs = @divTrunc(up_ns, 10 * std.time.ns_per_ms);
            const ucs: u64 = @intCast(@max(cs, 0));
            w.print("{d}.{d:0>2} 0.00\n", .{ ucs / 100, ucs % 100 }) catch {};
        } else if (eq(u8, name, "mounts")) {
            w.writeAll("rootfs / rootfs rw 0 0\n") catch {};
        } else if (eq(u8, name, "loadavg")) {
            w.print("0.00 0.00 0.00 1/{d} {d}\n", .{ j.procs.items.len, j.next_pid -| 1 }) catch {};
        } else if (eq(u8, name, "version")) {
            w.writeAll("Linux version 6.1.0-h9 (h9) #1 SMP h9\n") catch {};
        } else if (eq(u8, name, "filesystems")) {
            w.writeAll("nodev\tproc\nnodev\ttmpfs\n") catch {};
        } else if (eq(u8, name, "uuid") or eq(u8, name, "boot_id")) {
            var r: [16]u8 = undefined;
            j.m.entropy(&r);
            r[6] = (r[6] & 0x0f) | 0x40;
            r[8] = (r[8] & 0x3f) | 0x80;
            const x = std.fmt.bytesToHex(r, .lower);
            w.print("{s}-{s}-{s}-{s}-{s}\n", .{ x[0..8], x[8..12], x[12..16], x[16..20], x[20..32] }) catch {};
        } else if (eq(u8, name, "osrelease")) {
            w.writeAll("6.1.0-h9\n") catch {};
        } else if (eq(u8, name, "hostname")) {
            w.writeAll("h9\n") catch {};
        } else if (eq(u8, name, "resolv.conf")) {
            for (j.m.opts.nameservers) |ns| w.print("nameserver {s}\n", .{resolver.serverHost(ns)}) catch {};
        } else if (eq(u8, name, "online") or eq(u8, name, "possible")) {
            if (ncpu <= 1) w.writeAll("0\n") catch {} else w.print("0-{d}\n", .{ncpu - 1}) catch {};
        } else return -1;
        return @intCast(w.end);
    }

    /// Host.kill: posts signal `signo` as a note (design/0018, "Signals")
    /// to the processes `pid` names. Stops and continues aren't posted to
    /// 9front processes, which never stop. A process's signal goes to its
    /// thread group's leader, which passes it on to a thread that doesn't
    /// block it (`deliverLinux`); a thread's (tgkill) goes to that thread
    /// alone (design/epoch-0/linux-threads.md).
    fn linuxKill(ctx: *anyopaque, from: *lsys.Process, pid: i64, signo: u8, thread: ?lsys.ThreadKill) i64 {
        return postSignal(@ptrCast(@alignCast(ctx)), from, pid, signo, thread);
    }

    /// linuxKill's work; `from` may be null when pid names a process or
    /// a group (pid > 0 or pid < -1).
    fn postSignal(j: *Job, from_in: ?*lsys.Process, pid: i64, signo: u8, thread: ?lsys.ThreadKill) i64 {
        if (from_in == null and (pid == 0 or pid == -1)) return -attr.E.INVAL;
        const Target = struct { pid: u32, linux: bool };
        var targets: [256]Target = undefined;
        var n: usize = 0;
        {
            j.lockSpin();
            defer j.lock.unlock();
            for (j.procs.items) |q| {
                const ql = q.lx;
                const qg: u32 = if (ql) |x| x.pgid else if (q.pgid != 0) q.pgid else q.pid;
                // Only a group's leader stands for the process.
                const leader = if (ql) |x| x.isLeader() else true;
                const want = if (thread) |t|
                    q.pid == pid and (t.tgid == 0 or (ql != null and ql.?.tgid() == t.tgid))
                else if (pid > 0)
                    q.pid == pid
                else if (pid == -1)
                    leader and q.pid != from_in.?.tgid()
                else if (pid == 0)
                    leader and qg == from_in.?.pgid
                else
                    leader and qg == @as(u64, @intCast(-pid));
                // A child that hasn't run yet counts: on the executors a
                // fork's child may wait a while for its first turn, and
                // its parent can signal it meanwhile (a SIGKILL then
                // waitpid). The kernel queues the note, and setKproc
                // flags it when the child starts. One still being made
                // (its clone hasn't returned) has no kernel process yet,
                // and postNote fails for it, as it would have before.
                if (!want) continue;
                if (n == targets.len) break;
                targets[n] = .{ .pid = q.pid, .linux = ql != null };
                n += 1;
            }
        }
        if (n == 0) return -attr.E.SRCH;
        if (signo == 0) return 0;
        var buf: [32]u8 = undefined;
        const note = if (signo == lsig.SIGKILL) "kill" else if (thread != null) lsig.threadNote(signo, &buf) else lsig.signalNote(signo, &buf);
        for (targets[0..n]) |t| {
            if (!t.linux) switch (lsig.defaultAction(signo)) {
                .stop, .cont => continue,
                else => {},
            };
            // A 9front process is asked to stop as 9front's kill(1) asks
            // it: SIGTERM is a `kill` note too, which rc and other 9front
            // programs know, where `linux: signal 15` means nothing to them.
            const n9 = if (!t.linux and signo == lsig.SIGTERM) "kill" else note;
            _ = kern.postNote(t.pid, n9, .user) catch {};
        }
        return 0;
    }

    /// devpty's signals (design/epoch-0/linux-pty.md): SIGHUP to a terminal's
    /// foreground group at its master's last close, and SIGINT, SIGQUIT,
    /// and SIGTSTP for the ISIG characters written to the master, from
    /// the process that closed or wrote it. A process without a Zig
    /// record (a kernel process) sends nothing.
    fn ptySig(pgrp: c_ulong, signo: c_int) callconv(.c) void {
        const from: *Proc = @ptrCast(@alignCast(kern.aux() orelse return));
        _ = postSignal(from.job, null, -@as(i64, @intCast(pgrp)), @intCast(signo), null);
    }

    fn linuxPgid(ctx: *anyopaque, pid: u32) ?u32 {
        const j: *Job = @ptrCast(@alignCast(ctx));
        j.lockSpin();
        defer j.lock.unlock();
        for (j.procs.items) |q| if (q.pid == pid) return if (q.lx) |ql| ql.pgid else if (q.pgid != 0) q.pgid else q.pid;
        return null;
    }

    fn linuxPrlimit(ctx: *anyopaque, pid: u32, res: u32, new: ?[2]u64, old: *[2]u64) i64 {
        const j: *Job = @ptrCast(@alignCast(ctx));
        j.lockSpin();
        defer j.lock.unlock();
        for (j.procs.items) |q| if (q.pid == pid) {
            const ql = q.lx orelse return -attr.E.PERM;
            return ql.limit(res, new, old);
        };
        return -attr.E.SRCH;
    }

    /// rfork. With RF.PROC, starts a child that resumes from `u` with 0
    /// returned, and returns its pid; without, changes the caller's groups.
    /// On error the error string is set.
    fn fork(m: *Machine, p: *Proc, flags: u32, u: *const engine.Ureg) error{Failed}!u32 {
        const flag: c_int = @bitCast(flags);
        if (flags & kern.RF.PROC == 0) {
            kern.rfork(flag) catch return error.Failed;
            return 0;
        }
        const j = p.job;
        // 9front's error when it runs out of procs.
        const c = j.newProc(if (p.serving) .serving else .program) catch return failWith("no procs");
        const cas = m.engine.newAddressSpace() catch {
            j.dropProc(c);
            return failWith("no procs");
        };
        c.as = cas;
        c.space = p.space.?.fork(cas, flags & kern.RF.MEM != 0) catch {
            cas.destroy();
            j.dropProc(c);
            return failWith("virtual memory allocation failed");
        };
        loader.setTosPid(&c.space.?, m.arch, p.tos, c.pid);
        c.tos = p.tos;
        c.ureg = u.*;
        // The child returns through forkret too.
        c.ureg.sysReturn(0);
        c.extra = p.extra;
        if (p.image) |b| c.image = m.gpa.dupe(u8, b) catch null;
        c.initSys();
        c.noteMem();
        // The handler is inherited; queued notes and handler state aren't.
        c.sys.notify = p.sys.notify;
        c.pgid = p.pgid;
        c.fork_hold = true;
        // The child may run, exit and free itself before kern.fork returns.
        const pid = c.pid;
        kern.fork(flag, pid, Proc, childMain, c) catch {
            if (c.image) |b| m.gpa.free(b);
            c.space.?.release(cas);
            cas.destroy();
            j.dropProc(c);
            return error.Failed;
        };
        return pid;
    }

    fn failWith(msg: []const u8) error{Failed} {
        kern.setErrstr(msg);
        return error.Failed;
    }

    const max_indir = 8;
    const ebadexec = "exec header invalid";

    /// exec, as 9front's sysexec: loads the program (following up to 8
    /// levels of #! interpreters) into a new address space, and only then
    /// replaces the process's memory, closes its close-on-exec fds and
    /// resets its registers. On error the process is unchanged and the
    /// error string is set.
    fn exec(m: *Machine, p: *Proc, vcpu: *executor.Lease, e: syscall.Exec) error{Failed}!void {
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        // The last path element names the process.
        const elem = basename(e.path);

        const first = readFile(arena, e.path) catch |err| return execError(err);
        const prog = interpret(arena, e.path, first, @ptrCast(e.argv)) catch |err| return execError(err);
        const bytes = prog.bytes;
        if (elf.isElf(bytes)) {
            const envp = linuxEnv(arena) catch return failWith("no memory");
            return m.execLinux(p, vcpu, arena, e.path, bytes, prog.argv, envp);
        }
        const hdr = aout.parse(bytes) catch return failWith(ebadexec);
        if (hdr.arch != m.arch) return failWith(ebadexec);

        const spans = loader.imageSpans(bytes) catch return failWith(ebadexec);
        const nas = m.engine.newAddressSpace() catch return failWith("virtual memory allocation failed");
        // segattach's segments carry over, except SG_CEXEC ones and any
        // in the new image's way.
        const kept = if (p.space) |*s| loader.inherited(s, nas, spans) catch {
            nas.destroy();
            return failWith("virtual memory allocation failed");
        } else null;
        var img = loader.load(m.gpa, m.engine, nas, bytes, prog.argv, p.pid, kept) catch |err| {
            if (kept) |k| {
                k.detach(nas);
                k.put();
            }
            nas.destroy();
            return failWith(switch (err) {
                error.BadExec, error.Truncated, error.BadMagic => ebadexec,
                else => "virtual memory allocation failed",
            });
        };
        vcpu.setAddressSpace(nas) catch {
            img.space.release(nas);
            nas.destroy();
            return failWith("virtual memory allocation failed");
        };

        // Committed.
        const was_linux = p.lx != null;
        if (p.lx) |l| p.pgid = l.pgid;
        // /proc/n/mem and segment may be reading through the old space.
        p.dbgLock();
        if (was_linux) {
            p.dropLinux();
        } else {
            const old = p.as.?;
            if (p.space) |*s| s.release(old);
            old.destroy();
        }
        p.space = img.space;
        p.as = nas;
        p.dbg_lock.unlock();
        if (was_linux) {
            // From the Linux ABI back to 9front's, whose state
            // was never made.
            kern.setNotify(false);
            if (kc.inView()) kc.setSlash(false) catch {};
            p.initSys();
        }
        p.tos = img.tos;
        p.sys.as = nas;
        p.sys.notify = 0;
        p.noteureg = 0;
        p.note_extra = null;
        kern.execNotes();
        p.ureg = .initExec(img.arch, img.entry, img.sp, img.tos);
        p.extra = .initExec(img.arch);
        p.keepImage(bytes);
        p.noteMem();
        kern.setArgs(prog.argv);
        kern.closeExec();
        var name_buf: [kern.ERRMAX]u8 = undefined;
        kern.setText(std.fmt.bufPrintSentinel(&name_buf, "{s}", .{elem}, 0) catch "a.out");
        kern.setTextPath(arena.dupeSentinel(u8, prog.path, 0) catch null);
        // With ctl hang, it stops before its first instruction.
        if (kern.execHang()) p.stop_flag.store(true, .release);
        // A Linux vfork child that execs a 9front program no longer uses
        // its parent's memory (exec copied argv and envp out of it), so
        // the parent goes on, as it does when the child execs a Linux
        // program (execLinux), not only when the 9front program exits.
        p.vforkRelease();
    }

    /// A loaded program: the binary's bytes, the path it was read from
    /// (the last interpreter's for a #! script), and its argv.
    const Image = struct { bytes: []const u8, path: []const u8, argv: []const []const u8 };

    /// Follows up to 8 levels of #! interpreters from the file at `path`,
    /// whose contents are `bytes`, and returns the binary to load and its
    /// argv. Shared by exec and the first process. A failed stat or open
    /// sets the error string and gives NotFound or NotExecutable; a bad
    /// #! line gives BadExec.
    fn interpret(arena: std.mem.Allocator, path: []const u8, bytes: []const u8, argv: []const []const u8) RunError!Image {
        var pre: std.ArrayList([]const u8) = .empty;
        var cur = bytes;
        var bin = path;
        var indir: usize = 0;
        while (std.mem.startsWith(u8, cur, "#!")) : (indir += 1) {
            if (indir >= max_indir) return error.BadExec;
            const head = cur[0..@min(cur.len, 256)];
            const nl = std.mem.indexOfScalar(u8, head, '\n') orelse return error.BadExec;
            var toks: std.ArrayList([]const u8) = .empty;
            var it = std.mem.tokenizeAny(u8, head[2..nl], " \t\r");
            while (it.next()) |t| try toks.append(arena, t);
            if (toks.items.len < 1 or toks.items.len >= 32) return error.BadExec;
            if (indir == 0) try pre.append(arena, path);
            try pre.insertSlice(arena, 0, toks.items);
            const interp = try std.fmt.allocPrintSentinel(arena, "{s}", .{toks.items[0]}, 0);
            cur = try readFile(arena, interp);
            bin = interp;
        }
        if (indir == 0) return .{ .bytes = cur, .path = path, .argv = argv };

        // As 9front builds it: the interpreters' arguments (the outermost's
        // first) and the script's full name, with the first interpreter's
        // name swapped for the script's last path element, then the
        // caller's arguments after argv[0]. So `#!/bin/rc` running /bin/x
        // with argv `x a` gets `x /bin/x a`.
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(arena, basename(path));
        try out.appendSlice(arena, pre.items[1..]);
        if (argv.len > 1) try out.appendSlice(arena, argv[1..]);
        return .{ .bytes = cur, .path = bin, .argv = out.items };
    }

    fn execError(err: RunError) error{Failed} {
        // A failed stat or open has set the error string already.
        return switch (err) {
            error.NotFound => error.Failed,
            error.OutOfMemory => failWith("no memory"),
            else => failWith(ebadexec),
        };
    }

    fn basename(path: []const u8) []const u8 {
        const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
        return path[i + 1 ..];
    }

    fn keep(m: *Machine, s: []const u8) []const u8 {
        const n = @min(s.len, m.msg_buf.len);
        @memmove(m.msg_buf[0..n], s[0..n]);
        return m.msg_buf[0..n];
    }

    /// Like `keep`, into a separate buffer, for `err_msg`.
    fn keep2(m: *Machine, s: []const u8) []const u8 {
        const n = @min(s.len, m.err_buf.len);
        @memmove(m.err_buf[0..n], s[0..n]);
        return m.err_buf[0..n];
    }

    fn fail(m: *Machine, comptime fmt: []const u8, args: anytype) error{NamespaceFailed} {
        m.err_msg = std.fmt.bufPrint(&m.msg_buf, fmt, args) catch fmt;
        return error.NamespaceFailed;
    }

    const Built = struct {
        /// The root overlay's instance, if the plan has one.
        root_overlay: ?u32 = null,
        /// Where the cwd was set, if anywhere.
        cwd: ?[:0]const u8 = null,
    };

    /// Builds the first Proc's namespace from the plan (SPEC.md, "Boot
    /// sequence"), then sets the device mask.
    fn buildNamespace(m: *Machine, con_id: u32) RunError!Built {
        var root_ov: ?u32 = null;
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        var buf2: [std.fs.max_path_bytes + 8]u8 = undefined;
        var cwd_at: ?[:0]const u8 = null;
        // Named unions the plan made but never bound go when it's built.
        defer for ([_]policy.mount.Stack{ .root, .linux }) |st| kern.unionUnpin(st.name());
        var cow_buf: [24]u8 = undefined;
        // A host file on a stack, as `--dir FILE:#L/PATH`: a stack's
        // members are trees, so it's bound over its path once the stacks
        // are built (bindFiles).
        var files: [32]policy.Bind = undefined;
        var nfiles: usize = 0;
        for (m.plan.binds) |b0| {
            var b = b0;
            if (b.recursive and !b.empty and !b.upper and !b.mount and stackName(b.to) != null and hostFile(b.from)) {
                if (nfiles == files.len) return m.fail("{s} {s}: more than {d} files on the stacks", .{ b.what orelse b.from, b.to, files.len });
                files[nfiles] = b;
                nfiles += 1;
                continue;
            }
            // A caller's channel the child only reads, under an overlay
            // of the child's own (design/child-machines.md).
            if (b0.parent_cow) {
                const src = try std.fmt.bufPrintSentinel(&buf, "{s}", .{b0.from}, 0);
                const id = kern.overlayNew(src) catch {
                    if (b0.optional) continue;
                    return m.fail("{s}: {s}", .{ b0.parent orelse b0.from, kern.errstr() });
                };
                b.from = std.fmt.bufPrint(&cow_buf, "#O{d}", .{id}) catch unreachable;
            }
            if (b.make) if (!try m.makeTarget(b)) continue;
            if (b.make_from and m.plan.root_overlay) {
                // Made through the stack's overlay: /root takes no creates.
                var st: [512]u8 = undefined;
                const rel = if (std.mem.startsWith(u8, b.from, "/root/")) b.from["/root".len..] else b.from;
                const from = try std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ if (rel.len < b.from.len) policy.mount.Stack.root.dev() else "", rel }, 0);
                if (kern.stat(from, &st)) |_| {} else |_| mkdirAll(from) catch {};
            }
            if (b.mount) {
                try m.mountUrl(b, true);
                continue;
            }
            const from = if (b.console)
                try std.fmt.bufPrintSentinel(&buf, "{s}{d}{s}", .{ b.from, con_id, if (b.cons_file) "/cons" else "" }, 0)
            else
                try std.fmt.bufPrintSentinel(&buf, "{s}", .{b.from}, 0);
            var flag: c_int = switch (b.flag) {
                .repl => kern.MREPL,
                .before => kern.MBEFORE,
                .after => kern.MAFTER,
            };
            if (b.create) flag |= kern.MCREATE;
            const to = try std.fmt.bufPrintSentinel(&buf2, "{s}", .{b.to}, 0);
            if (b.recursive or b.empty or b.upper) {
                m.bindMember(b, from, to, flag) catch {
                    if (b.optional) continue;
                    if (m.err_msg.len > 0) return error.NamespaceFailed;
                    return m.fail("{s} {s}: {s}", .{ b.what orelse b.from, b.to, kern.errstr() });
                };
                continue;
            }
            // `bind -c '#O' '#Oroot'`: the stack's overlay.
            if (std.mem.eql(u8, b.from, "#O")) if (stackName(b.to)) |sn| {
                const id = kern.unionCow(sn.name) catch return m.fail("overlay {s}: {s}", .{ b.to, kern.errstr() });
                if (std.mem.eql(u8, sn.name, "root")) root_ov = id;
                continue;
            };
            if (bindOrOverlay(from, b.lower, b.contained, to, flag, &buf)) |_| {
                if (std.mem.eql(u8, b.to, "/mnt/term/cwd")) cwd_at = "/mnt/term/cwd";
                if (std.mem.eql(u8, b.to, policy.linux_view ++ "/mnt/term/cwd")) cwd_at = policy.linux_view ++ "/mnt/term/cwd";
                continue;
            } else |_| {}
            if (b.fallback) |fb| {
                if (bindOrOverlay(from, b.lower, b.contained, try std.fmt.bufPrintSentinel(&buf2, "{s}", .{fb}, 0), flag, &buf)) |_| {
                    if (std.mem.eql(u8, b.to, "/mnt/term/cwd")) cwd_at = "/mnt/term";
                    if (std.mem.eql(u8, b.to, policy.linux_view ++ "/mnt/term/cwd")) cwd_at = policy.linux_view ++ "/mnt/term";
                    continue;
                } else |_| {}
            }
            if (!b.optional) return m.fail("bind {s} {s}: {s}", .{ b.from, b.to, kern.errstr() });
        }
        for (files[0..nfiles]) |b| try m.bindFile(b);
        if (cwd_at) |at| kern.chdir(at) catch return m.fail("cwd: {s}", .{kern.errstr()});
        if (m.plan.root_overlay) makeHome();
        if (hasLinux(m.opts)) linuxEtc();

        // fds 0-2 on the console.
        const in = kern.open("/dev/cons", kern.OREAD) catch return m.fail("open /dev/cons: {s}", .{kern.errstr()});
        const out = kern.open("/dev/cons", kern.OWRITE) catch return m.fail("open /dev/cons: {s}", .{kern.errstr()});
        const err = kern.open("/dev/stderr", kern.OWRITE) catch return m.fail("open /dev/stderr: {s}", .{kern.errstr()});
        if (in != 0 or out != 1 or err != 2) return m.fail("console fds are {d} {d} {d}", .{ in, out, err });

        try m.setEnv();

        // Existing binds keep working, but masked devices can't be attached
        // again to reach more of the host. #ι goes after the namespace
        // file, whose 9P mounts are through it (startFirst).
        var mask: [64]u8 = undefined;
        var nm: usize = 0;
        var dv = (std.unicode.Utf8View.init(m.plan.devmask) catch unreachable).iterator();
        while (dv.nextCodepointSlice()) |d| if (!std.mem.eql(u8, d, policy.hidx_dev) and nm + d.len < mask.len) {
            @memcpy(mask[nm..][0..d.len], d);
            nm += d.len;
        };
        mask[nm] = 0;
        if (nm > 0) kern.devmask(mask[0..nm :0]);
        return .{ .root_overlay = root_ov, .cwd = cwd_at };
    }

    /// A stack's name and the path below its top, from `#Oroot` or
    /// `#Olinux/etc`; null for anything else.
    fn stackName(to: []const u8) ?struct { name: [:0]const u8, at: []const u8 } {
        for ([_]policy.mount.Stack{ .root, .linux }) |st| {
            const dev = st.dev();
            if (!std.mem.startsWith(u8, to, dev)) continue;
            const rest = to[dev.len..];
            if (rest.len == 0) return .{ .name = st.name(), .at = "" };
            if (rest[0] == '/') return .{ .name = st.name(), .at = rest[1..] };
        }
        return null;
    }

    /// Makes a plan line's target in the root's overlay if it's missing
    /// (design/epoch-0/mounts.md, "Destinations"). Returns false to skip an
    /// optional line whose target can't be made.
    fn makeTarget(m: *Machine, b: policy.Bind) RunError!bool {
        if (b.to.len == 0 or b.to[0] != '/') return true;
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        var st: [512]u8 = undefined;
        const to = try std.fmt.bufPrintSentinel(&buf, "{s}", .{b.to}, 0);
        if (kern.stat(to, &st)) |_| return true else |_| {}
        // A host file goes over a file: an empty one, in made directories.
        if (hostFile(b.from)) {
            if (!m.plan.root_overlay) {
                if (b.optional or b.fallback != null) return true;
                return m.fail("{s}: {s} does not exist (the root is read-only)", .{ b.what orelse b.from, b.to });
            }
            if (std.fs.path.dirnamePosix(b.to)) |dir| {
                var db: [std.fs.max_path_bytes + 8]u8 = undefined;
                const d = std.fmt.bufPrintSentinel(&db, "{s}", .{dir}, 0) catch return m.fail("{s}: name too long", .{b.to});
                mkdirAll(d) catch {};
            }
            const fd = kern.create(to, kern.OREAD, 0o644) catch {
                if (b.optional or b.fallback != null) return true;
                return m.fail("{s}: can't make {s}: {s}", .{ b.what orelse b.from, b.to, kern.errstr() });
            };
            kern.close(fd) catch {};
            return true;
        }
        if (!m.plan.root_overlay) {
            if (b.optional or b.fallback != null) return true;
            return m.fail("{s}: {s} does not exist (the root is read-only)", .{ b.what orelse b.from, b.to });
        }
        mkdirAll(to) catch {
            if (b.optional or b.fallback != null) return true;
            return m.fail("{s}: can't make {s}: {s}", .{ b.what orelse b.from, b.to, kern.errstr() });
        };
        return true;
    }

    /// Whether `from` is a `#U` path (`#U!c` too) that names a host file
    /// rather than a directory.
    fn hostFile(from: []const u8) bool {
        if (!std.mem.startsWith(u8, from, "#U")) return false;
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "#U{s}", .{plainHost(from)}, 0) catch return false;
        var st: [512]u8 = undefined;
        const n = kern.stat(path, &st) catch return false;
        return n >= 25 and std.mem.readInt(u32, st[21..25], .little) & dmdir == 0;
    }

    /// The host path of a `#U` or `#U!c` path: a single file has no tree
    /// for `!c` to keep its links inside.
    fn plainHost(from: []const u8) []const u8 {
        return if (std.mem.startsWith(u8, from, "#U!c")) from[4..] else from[2..];
    }

    /// Binds a host file over its path on a stack (`#Olinux/etc/app.conf`),
    /// made there as an empty file, and its directories, if the stack
    /// doesn't have it: Plan 9 binds a file only over a file.
    fn bindFile(m: *Machine, b: policy.Bind) RunError!void {
        var fb: [std.fs.max_path_bytes + 8]u8 = undefined;
        var tb: [std.fs.max_path_bytes + 8]u8 = undefined;
        const from = std.fmt.bufPrintSentinel(&fb, "#U{s}", .{plainHost(b.from)}, 0) catch return m.fail("{s}: name too long", .{b.from});
        const to = std.fmt.bufPrintSentinel(&tb, "{s}", .{b.to}, 0) catch return m.fail("{s}: name too long", .{b.to});
        var st: [512]u8 = undefined;
        if (kern.stat(to, &st)) |n| {
            if (n >= 25 and std.mem.readInt(u32, st[21..25], .little) & dmdir != 0)
                return m.fail("{s} {s}: a file can't go over a directory", .{ b.what orelse b.from, b.to });
        } else |_| {
            var db: [std.fs.max_path_bytes + 8]u8 = undefined;
            if (std.fs.path.dirnamePosix(b.to)) |dir| {
                const d = std.fmt.bufPrintSentinel(&db, "{s}", .{dir}, 0) catch return m.fail("{s}: name too long", .{b.to});
                mkdirAll(d) catch {};
            }
            const fd = kern.create(to, kern.OREAD, 0o644) catch
                return m.fail("{s}: can't make {s} (the stack is read-only without an overlay): {s}", .{ b.what orelse b.from, b.to, kern.errstr() });
            kern.close(fd) catch {};
        }
        kern.bind(from, to, kern.MREPL) catch return m.fail("bind {s} {s}: {s}", .{ from, b.to, kern.errstr() });
    }

    /// Makes `path` and its missing parents as directories.
    fn mkdirAll(path: [:0]const u8) kern.Error!void {
        var st: [512]u8 = undefined;
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        var i: usize = 1;
        while (i <= path.len) : (i += 1) {
            if (i < path.len and path[i] != '/') continue;
            const p = std.fmt.bufPrintSentinel(&buf, "{s}", .{path[0..i]}, 0) catch return error.Kern;
            if (kern.stat(p, &st)) |_| continue else |_| {}
            const fd = try kern.create(p, kern.OREAD, dmdir | 0o775);
            kern.close(fd) catch {};
        }
    }

    /// A `bind -r` line, or a `--tmp` or `--archive` tree: a member of a
    /// stack when `to` names one, and otherwise a union at `to`, or the
    /// empty tree bound there.
    fn bindMember(m: *Machine, b: policy.Bind, from_in: [:0]const u8, to: [:0]const u8, flag: c_int) kern.Error!void {
        var from = from_in;
        var num: [24]u8 = undefined;
        var fresh: ?u32 = null;
        errdefer if (fresh) |id| kern.overlayDrop(id);
        var hold: ?u31 = null;
        defer if (hold) |fd| kern.close(fd) catch {};
        if (b.empty) {
            const id = try kern.overlayNew(null);
            fresh = id;
            from = std.fmt.bufPrintSentinel(&num, "#O{d}", .{id}, 0) catch unreachable;
            if (b.archive) |path| {
                // Attaching takes the instance's first ref, so it's no
                // longer ours to drop. The fd holds it until the tree is
                // bound.
                const fd = try kern.open(from, kern.OREAD);
                hold = fd;
                fresh = null;
                const root = try std.fmt.allocPrintSentinel(m.gpa, "{s}", .{from}, 0);
                defer m.gpa.free(root);
                m.unpackArchive(path, root) catch |e| {
                    if (m.err_msg.len == 0) m.fail("--archive {s}: {t}", .{ path, e }) catch {};
                    return error.Kern;
                };
            }
        }
        if (b.upper) {
            try bindUpper(from, to);
            fresh = null;
            return;
        }
        const flags: kern.UnionFlags = .{ .after = b.flag == .after, .create = b.create };
        if (b.recursive) {
            if (stackName(b.to)) |sn| {
                var at: [std.fs.max_path_bytes + 1]u8 = undefined;
                _ = try kern.unionAdd(sn.name, from, std.fmt.bufPrintSentinel(&at, "{s}", .{sn.at}, 0) catch return error.Kern, flags);
            } else try bindRecursive(from, to, b.flag == .after, b.create);
            fresh = null;
            return;
        }
        try kern.bind(from, to, flag | kern.MCREATE);
        fresh = null;
    }

    /// Unpacks a host archive into the tree at `root` (a guest path), as
    /// `--archive` does: a tar, a gzipped one, or an `.h9a`. Its files go into the
    /// in-memory tree, so they count against `--memory`. Symbolic links
    /// are kept for the Linux ABI; hard links are copies.
    fn unpackArchive(m: *Machine, path: []const u8, root: [:0]const u8) !void {
        const bytes = std.Io.Dir.cwd().readFileAlloc(m.io, path, m.gpa, .limited(std.math.maxInt(u31))) catch |e| {
            return m.fail("--archive {s}: {t}", .{ path, e });
        };
        defer m.gpa.free(bytes);
        if (std.mem.startsWith(u8, bytes, h9a_magic)) return m.unpackH9a(path, bytes, root);
        var fixed: std.Io.Reader = .fixed(bytes);
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        var gz: std.compress.flate.Decompress = undefined;
        const in: *std.Io.Reader = if (bytes.len >= 2 and bytes[0] == 0x1f and bytes[1] == 0x8b) blk: {
            gz = .init(&fixed, .gzip, &window);
            break :blk &gz.reader;
        } else &fixed;
        var name_buf: [std.fs.max_path_bytes]u8 = undefined;
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        // Entries std.tar has no kind for land in diag: a FIFO in a layer
        // (design/epoch-0/upper-layers.md) is made as one, and a device skipped.
        var diag: std.tar.Diagnostics = .{ .allocator = m.gpa };
        defer {
            for (diag.errors.items) |e| switch (e) {
                .unsupported_file_type => |u| m.gpa.free(u.file_name),
                else => {},
            };
            diag.errors.deinit(m.gpa);
        }
        var it: std.tar.Iterator = .init(in, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf, .diagnostics = &diag });
        var pbuf: [std.fs.max_path_bytes + 8]u8 = undefined;
        var tbuf: [std.fs.max_path_bytes + 1]u8 = undefined;
        var seen: usize = 0;
        while (true) {
            const next = it.next() catch |e| return m.fail("--archive {s}: {t}", .{ path, e });
            for (diag.errors.items[seen..]) |e| switch (e) {
                .unsupported_file_type => |u| if (u.file_type == .fifo) {
                    const rel = archiveName(u.file_name) orelse continue;
                    const dst = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ root, rel }, 0) catch continue;
                    mkdirUnder(root, std.fs.path.dirname(rel) orelse "") catch return m.fail("--archive {s}: {s}: {s}", .{ path, u.file_name, kern.errstr() });
                    kern.mkfifo(dst, 0o644) catch return m.fail("--archive {s}: {s}: {s}", .{ path, u.file_name, kern.errstr() });
                },
                else => {},
            };
            seen = diag.errors.items.len;
            const f = next orelse break;
            const rel = archiveName(f.name) orelse return m.fail("--archive {s}: {s}: a name outside the tree", .{ path, f.name });
            if (rel.len == 0) continue;
            const dst = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ root, rel }, 0) catch return m.fail("--archive {s}: {s}: name too long", .{ path, f.name });
            const parent = if (f.kind == .directory) rel else std.fs.path.dirname(rel) orelse "";
            mkdirUnder(root, parent) catch return m.fail("--archive {s}: {s}: {s}", .{ path, f.name, kern.errstr() });
            switch (f.kind) {
                .directory => {},
                .sym_link => {
                    const target = std.fmt.bufPrintSentinel(&tbuf, "{s}", .{f.link_name}, 0) catch return m.fail("--archive {s}: {s}: link too long", .{ path, f.name });
                    kern.symlink(dst, target) catch return m.fail("--archive {s}: {s}: {s}", .{ path, f.name, kern.errstr() });
                },
                .file => {
                    const fd = kern.create(dst, kern.OWRITE, @as(u32, @intCast(f.mode & 0o777)) | 0o200) catch return m.fail("--archive {s}: {s}: {s}", .{ path, f.name, kern.errstr() });
                    defer kern.close(fd) catch {};
                    var chunk: [64 * 1024]u8 = undefined;
                    var w: FdWriter = .{ .fd = fd, .w = .{ .buffer = &chunk, .vtable = &FdWriter.vtable } };
                    it.streamRemaining(f, &w.w) catch return m.fail("--archive {s}: {s}: {s}", .{ path, f.name, if (w.failed) kern.errstr() else "truncated" });
                    w.w.flush() catch return m.fail("--archive {s}: {s}: {s}", .{ path, f.name, kern.errstr() });
                },
            }
        }
    }

    const h9a_magic = "h9root1\n";

    /// Unpacks an `.h9a`, the web host's root archive
    /// (tools/webroot.zig): entries of a u32 path length, the path, a u32
    /// POSIX mode, and a u32 size and the data, or 0xffffffff and the
    /// index of an earlier entry with the same data.
    fn unpackH9a(m: *Machine, path: []const u8, bytes: []const u8, root: [:0]const u8) !void {
        var datas: std.ArrayList([]const u8) = .empty;
        defer datas.deinit(m.gpa);
        var at: usize = h9a_magic.len;
        var pbuf: [std.fs.max_path_bytes + 8]u8 = undefined;
        const bad = "--archive {s}: a truncated .h9a";
        while (at < bytes.len) {
            if (bytes.len - at < 4) return m.fail(bad, .{path});
            const plen = std.mem.readInt(u32, bytes[at..][0..4], .little);
            at += 4;
            if (bytes.len - at < @as(usize, plen) + 8) return m.fail(bad, .{path});
            const name = bytes[at .. at + plen];
            at += plen;
            const mode = std.mem.readInt(u32, bytes[at..][0..4], .little);
            const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little);
            at += 8;
            var data: []const u8 = "";
            if (size == 0xffffffff) {
                if (bytes.len - at < 4) return m.fail(bad, .{path});
                const idx = std.mem.readInt(u32, bytes[at..][0..4], .little);
                at += 4;
                if (idx >= datas.items.len) return m.fail(bad, .{path});
                data = datas.items[idx];
            } else if (mode & 0o170000 != 0o040000) {
                if (bytes.len - at < size) return m.fail(bad, .{path});
                data = bytes[at .. at + size];
                at += size;
            }
            try datas.append(m.gpa, data);
            const rel = archiveName(name) orelse return m.fail("--archive {s}: {s}: a name outside the tree", .{ path, name });
            if (rel.len == 0) continue;
            const is_dir = mode & 0o170000 == 0o040000;
            mkdirUnder(root, if (is_dir) rel else std.fs.path.dirname(rel) orelse "") catch return m.fail("--archive {s}: {s}: {s}", .{ path, name, kern.errstr() });
            if (is_dir) continue;
            const dst = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ root, rel }, 0) catch return m.fail("--archive {s}: {s}: name too long", .{ path, name });
            const fd = kern.create(dst, kern.OWRITE, (mode & 0o777) | 0o200) catch return m.fail("--archive {s}: {s}: {s}", .{ path, name, kern.errstr() });
            defer kern.close(fd) catch {};
            var w: FdWriter = .{ .fd = fd, .w = .{ .buffer = &.{}, .vtable = &FdWriter.vtable } };
            w.all(data) catch return m.fail("--archive {s}: {s}: {s}", .{ path, name, kern.errstr() });
        }
    }

    /// Makes the directories of `rel` under `root`, a device path such as
    /// `#O5` that stat may not take.
    fn mkdirUnder(root: []const u8, rel: []const u8) kern.Error!void {
        var st: [512]u8 = undefined;
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        var i: usize = 0;
        while (i < rel.len) : (i += 1) {
            if (i + 1 < rel.len and rel[i + 1] != '/') continue;
            const p = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ root, rel[0 .. i + 1] }, 0) catch return error.Kern;
            if (kern.stat(p, &st)) |_| continue else |_| {}
            const fd = try kern.create(p, kern.OREAD, dmdir | 0o775);
            kern.close(fd) catch {};
        }
    }

    /// A tar member's name relative to the tree it unpacks into: without
    /// a leading `/` or `./`, and "" for the tree itself. Null if it climbs
    /// out with `..`.
    fn archiveName(name: []const u8) ?[]const u8 {
        var n = name;
        while (true) {
            if (std.mem.startsWith(u8, n, "/")) n = n[1..] else if (std.mem.startsWith(u8, n, "./")) n = n[2..] else break;
        }
        n = std.mem.trimEnd(u8, n, "/");
        if (std.mem.eql(u8, n, ".")) return "";
        var parts = std.mem.splitScalar(u8, n, '/');
        while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return null;
        return n;
    }

    /// A std.Io.Writer that writes to a kernel fd.
    const FdWriter = struct {
        fd: u31,
        failed: bool = false,
        w: std.Io.Writer,

        const vtable: std.Io.Writer.VTable = .{ .drain = drain };

        fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
            const self: *FdWriter = @fieldParentPtr("w", w);
            try self.all(w.buffered());
            w.end = 0;
            var n: usize = 0;
            for (data[0 .. data.len - 1]) |d| {
                try self.all(d);
                n += d.len;
            }
            const last = data[data.len - 1];
            for (0..splat) |_| try self.all(last);
            return n + last.len * splat;
        }

        fn all(self: *FdWriter, b: []const u8) std.Io.Writer.Error!void {
            var off: usize = 0;
            while (off < b.len) off += kern.pwrite(self.fd, b[off..], -1) catch {
                self.failed = true;
                return error.WriteFailed;
            };
        }
    };

    /// A 9P line: connects to `b.url` and mounts it at `b.to`, adds it
    /// to the stack `b.to` names, or posts it at `/srv/NAME`. `host`
    /// says h9 makes the connection itself, outside the network policy,
    /// as for a mount flag; a namespace file's is dialled under it.
    fn mountUrl(m: *Machine, b: policy.Bind, host: bool) RunError!void {
        const r = b.url.?;
        const shown = ws.Url.elide(r.addr);
        const is_root = std.mem.eql(u8, b.to, policy.mount.Stack.root.dev());
        const what = if (is_root) "root" else "mount";
        var ib: [ws.max_user]u8 = undefined;
        var ident: ?hstream.Identity = null;
        m.conn_static = false;
        const conn = if (b.fd) |rd|
            try m.connectFd(rd, b.fd_write, b.to)
        else if (is_root) try m.connectUrl(r, host, "root", &ib, &ident) else try m.connectUrl(r, host, "mount", &ib, &ident);
        // A static tree answers walks from its index already.
        const static = m.conn_static;
        // Through #ι (design/epoch-0/mount-index.md): the root's first 9P member
        // with its given index or its server's, and any other with its
        // server's `.fs/index`.
        var num: ?u32 = null;
        const first_root = is_root and !m.root_indexed;
        // A pinned tree (design/plan-format.md, "Pinned roots") needs an
        // index h9 checks: a static tree's, which serveStatic checked, or
        // an `index=` one, which giveRootIndex checks. A server's own
        // `.fs/index` is read in #ι, after the connection is made, so
        // it's refused rather than taken unchecked.
        if (r.b3 != null and !static) {
            const given = if (first_root) m.opts.root_index != null else r.index == .given;
            if (std.mem.startsWith(u8, b.to, "/srv/") or m.opts.index == .none or !given) {
                kern.close(conn) catch {};
                return m.fail("{s} {f}: b3=: pinned, but h9 checks only an index= index or a static tree's, and {s}", .{ what, shown, if (m.opts.index == .none) "this run is --index none" else "this has neither" });
            }
        }
        const fd = if (std.mem.startsWith(u8, b.to, "/srv/") or static) conn else if (first_root) blk: {
            m.root_indexed = true;
            break :blk try m.indexRoot(r, conn);
        } else switch (r.index) {
            // `index=` on a mount: the index it names, as the root's.
            .given => |g| blk: {
                const got = m.giveRootIndex(what, r.addr, rootIndexOf(g.from), r.b3) catch |e| {
                    kern.close(conn) catch {};
                    return e;
                };
                const id = got orelse break :blk m.indexMount(conn, r.addr, b.spec, &num);
                var arg: [32]u8 = undefined;
                var n: u32 = 0;
                defer kern.close(conn) catch {};
                const f = hidxConv(std.fmt.bufPrint(&arg, "index {d}", .{id}) catch unreachable, conn, &n) catch return m.fail("{s} {f}: index: {s}", .{ what, shown, kern.errstr() });
                num = n;
                break :blk f;
            },
            else => m.indexMount(conn, r.addr, b.spec, &num),
        };
        if (first_root) m.root_indexed = true;
        defer kern.close(fd) catch {};
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        var buf2: [std.fs.max_path_bytes + 8]u8 = undefined;
        // The root's connection is also posted as `/srv/root`, for mkindex
        // and a guest that mounts it with another spec.
        if (first_root) {
            const srv = kern.create(policy.root_srv, kern.OWRITE, 0o666) catch return m.fail("root {f}: post {s}: {s}", .{ shown, policy.root_srv, kern.errstr() });
            defer kern.close(srv) catch {};
            var nb: [16]u8 = undefined;
            _ = kern.pwrite(srv, std.fmt.bufPrint(&nb, "{d}", .{fd}) catch unreachable, 0) catch return m.fail("root {f}: post {s}: {s}", .{ shown, policy.root_srv, kern.errstr() });
        }
        if (std.mem.startsWith(u8, b.to, "/srv/")) {
            const name = b.to["/srv/".len..];
            const srv = kern.create(try std.fmt.bufPrintSentinel(&buf, "#s/{s}", .{name}, 0), kern.OWRITE, 0o666) catch return m.fail("{s} {f}: post {s}: {s}", .{ what, shown, b.to, kern.errstr() });
            defer kern.close(srv) catch {};
            var nb: [16]u8 = undefined;
            _ = kern.pwrite(srv, std.fmt.bufPrint(&nb, "{d}", .{fd}) catch unreachable, 0) catch return m.fail("{s} {f}: post {s}: {s}", .{ what, shown, b.to, kern.errstr() });
            return;
        }
        // devmnt sends the calling process's user as the attach uname, so
        // the first Proc takes on `user=` for the attach.
        var saved: [kern.ERRMAX]u8 = undefined;
        const own = kern.procUser();
        @memcpy(saved[0..own.len], own);
        saved[own.len] = 0;
        // `user=`, or else the server's 9P-User for us.
        const as: ?[]const u8 = r.user orelse if (ident) |id| id.user else null;
        if (as) |u| kern.setProcUser(try std.fmt.bufPrintSentinel(&buf2, "{s}", .{u}, 0));
        defer if (as != null) kern.setProcUser(saved[0..own.len :0]);
        defer if (m.opts.index != .none) {
            if (first_root) {
                if (m.hidx_root) |n| m.indexNotes(n, "the root");
            } else if (num) |n| m.indexNotes(n, b.to);
        };
        var specb: [256]u8 = undefined;
        const spec = std.fmt.bufPrintSentinel(&specb, "{s}", .{b.spec}, 0) catch return m.fail("{s} {f}: spec too long", .{ what, shown });
        if (b.upper) {
            // The server is the layer (design/epoch-0/upper-layers.md).
            const up: kern.UnionFlags = .{ .up = true, .create = true };
            if (stackName(b.to)) |sn| {
                var at: [std.fs.max_path_bytes + 1]u8 = undefined;
                _ = kern.unionMount(sn.name, fd, spec, std.fmt.bufPrintSentinel(&at, "{s}", .{sn.at}, 0) catch unreachable, up) catch
                    return m.fail("{s} {f}: {s}", .{ what, shown, kern.errstr() });
                return;
            }
            const to = try std.fmt.bufPrintSentinel(&buf, "{s}", .{b.to}, 0);
            const id = kern.unionMount("", fd, spec, "", up) catch return m.fail("{s} {f}: {s}", .{ what, shown, kern.errstr() });
            var unum: [16]u8 = undefined;
            upperOver(id, to, kern.unionAdd, .{ std.fmt.bufPrintSentinel(&unum, "{d}", .{id}, 0) catch unreachable, to, "", kern.UnionFlags{ .after = true } }) catch
                return m.fail("{s} {f}: {s}", .{ what, shown, kern.errstr() });
            return;
        }
        if (b.recursive) {
            if (stackName(b.to)) |sn| {
                var at: [std.fs.max_path_bytes + 1]u8 = undefined;
                _ = kern.unionMount(sn.name, fd, spec, std.fmt.bufPrintSentinel(&at, "{s}", .{sn.at}, 0) catch unreachable, .{ .after = b.flag == .after, .create = b.create }) catch
                    return m.fail("{s} {f}: {s}", .{ what, shown, kern.errstr() });
                return;
            }
        }
        var flag: c_int = switch (b.flag) {
            .repl => kern.MREPL,
            .before => kern.MBEFORE,
            .after => kern.MAFTER,
        };
        if (b.create) flag |= kern.MCREATE;
        _ = kern.mount(fd, -1, try std.fmt.bufPrintSentinel(&buf, "{s}", .{b.to}, 0), flag, spec) catch return m.fail("{s} {f}: {s}", .{ what, shown, kern.errstr() });
    }

    /// Connects to a 9P server and returns an fd on a `#ℓ` conversation's
    /// data file (design/epoch-0/dotl.md), so a 9P2000.L server works and a
    /// 9P2000 one passes through. With `host`, h9 makes the connection,
    /// not the guest, so the network policy doesn't apply to it, and a
    /// TCP server is dialed through devip by device path whether or not
    /// `#I` is bound or masked later.
    fn connectUrl(m: *Machine, r: policy.NinePRoot, host: bool, comptime what: []const u8, ib: *[ws.max_user]u8, ident: *?hstream.Identity) RunError!u31 {
        const shown = ws.Url.elide(r.addr);
        if (host) kern.setPlan(null);
        defer if (host) kern.setPlan(&m.plan);
        var buf: [std.fs.max_path_bytes + 8]u8 = undefined;
        switch (r.kind) {
            .ws => {
                const conn = m.connectStream(r.addr, .{
                    .headers = r.headers,
                    .ca_file = r.ca,
                    .proxy = m.opts.proxy orelse .{},
                    .cred = m.opts.cred_helpers,
                    .static_tree = r.http != null,
                }, what, ib, ident) catch |e| {
                    // The probe (design/epoch-0/mounts.md): an `http` URL whose
                    // server doesn't upgrade may be a static tree.
                    const url = r.http orelse return e;
                    if (e != error.NamespaceFailed or std.mem.indexOf(u8, m.err_msg, ": server answered ") == null) return e;
                    return m.connectStatic(r, url, what);
                };
                defer kern.close(conn) catch {};
                // --user-map and user= win over the server's names.
                if (m.opts.user_map != null or r.user != null) ident.* = null;
                // h9's own connection, even for a namespace file's
                // mount: #ℓ redials it with no plan.
                if (!host) kern.setPlan(null);
                defer if (!host) kern.setPlan(&m.plan);
                return wsConv(conn, r.addr, ident.*) catch return m.fail(what ++ " {f}: {s}", .{ shown, kern.errstr() });
            },
            // The page's port (design/epoch-0/port-streams.md), handed to `#ℓ`
            // with `fd` as a WebSocket is, without a redial: a port is
            // opened once.
            .port => {
                const conn = try m.connectPort(r.addr, what);
                defer kern.close(conn) catch {};
                if (!host) kern.setPlan(null);
                defer if (!host) kern.setPlan(&m.plan);
                return dotlConv("fd {d}", conn) catch return m.fail(what ++ " {s}: {s}", .{ r.addr, kern.errstr() });
            },
            // `#ℓ` dials a TCP or unix socket server itself, so it can
            // dial again if the server goes (9P2000.L.Z). A comma would
            // split the dial's list.
            .tcp => return dotlConv("dial {s}", r.addr) catch return m.fail(what ++ " {s}: {s}", .{ r.addr, kern.errstr() }),
            .unix => {
                const path = r.addr["unix!".len..];
                if (std.mem.indexOfScalar(u8, path, ',') == null)
                    return dotlConv("dial {s}", r.addr) catch return m.fail(what ++ " {s}: {s}", .{ r.addr, kern.errstr() });
                const conn = kern.unixDial(std.fmt.bufPrintSentinel(&buf, "{s}", .{path}, 0) catch return m.fail(what ++ " {s}: name too long", .{r.addr})) catch
                    return m.fail(what ++ " {s}: {s}", .{ r.addr, kern.errstr() });
                defer kern.close(conn) catch {};
                return dotlConv("fd {d}", conn) catch return m.fail(what ++ " {s}: {s}", .{ r.addr, kern.errstr() });
            },
        }
    }

    /// An `.fd` mount's connection (design/epoch-0/fd-mounts.md): duplicates the
    /// embedder's descriptors, `rd` and `wr` if it's given, so the run's
    /// channels own the copies and the embedder keeps its own, wraps the
    /// copies as kernel channels, and returns an fd on a `#ℓ` conversation
    /// over them. `to` is the mount's destination, for errors.
    fn connectFd(m: *Machine, rd: std.posix.fd_t, wr: ?std.posix.fd_t, to: []const u8) RunError!u31 {
        const on = shownDst(to);
        if (comptime no_threads) return m.fail("mount on {s}: host descriptors need a native host", .{on});
        const r2 = dupFd(rd) catch |e| return m.fail("mount on {s}: duplicating fd: {t}", .{ on, e });
        const w2 = if (wr) |w| dupFd(w) catch |e| {
            closeFd(r2);
            return m.fail("mount on {s}: duplicating fd_write: {t}", .{ on, e });
        } else r2;
        // The kernel takes the copies, and closes them on failure.
        const fds = kern.hostFdDial(r2, w2) catch return m.fail("mount on {s}: {s}", .{ on, kern.errstr() });
        defer kern.close(fds[0]) catch {};
        defer if (fds[1]) |f| kern.close(f) catch {};
        var cmd: [32]u8 = undefined;
        const ctl = if (fds[1]) |wf|
            std.fmt.bufPrint(&cmd, "fd {d} {d}", .{ fds[0], wf }) catch unreachable
        else
            std.fmt.bufPrint(&cmd, "fd {d}", .{fds[0]}) catch unreachable;
        return dotlConv("{s}", ctl) catch return m.fail("mount on {s}: {s}", .{ on, kern.errstr() });
    }

    /// Waits up to `ms` for machine `mc`'s #ℓ conversations on host
    /// descriptors to end, and returns whether they did.
    fn waitDotlReaders(io: std.Io, mc: *kern.Mach, ms: u32) bool {
        var waited: u32 = 0;
        while (kern.dotlHostReaders(mc) > 0) : (waited += 1) {
            if (waited >= ms) return false;
            io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
        return true;
    }

    /// A destination as the mount was given it: `/` and `#L` for the
    /// stacks.
    fn shownDst(to: []const u8) []const u8 {
        if (std.mem.eql(u8, to, policy.mount.Stack.root.dev())) return "/";
        if (std.mem.startsWith(u8, to, policy.mount.Stack.linux.dev())) return "#L";
        return to;
    }

    /// A close-on-exec duplicate of host descriptor `fd`, which the caller
    /// owns: `fcntl(F_DUPFD_CLOEXEC)` on POSIX, `DuplicateHandle`, not
    /// inheritable, on Windows.
    fn dupFd(fd: std.posix.fd_t) error{ DupFailed, Unsupported }!std.posix.fd_t {
        switch (builtin.os.tag) {
            .windows => {
                const proc = win.GetCurrentProcess();
                var out: std.os.windows.HANDLE = undefined;
                if (!win.DuplicateHandle(proc, fd, proc, &out, 0, .FALSE, win.DUPLICATE_SAME_ACCESS).toBool()) return error.DupFailed;
                return out;
            },
            .wasi, .freestanding => return error.Unsupported,
            else => {
                const r = std.c.fcntl(fd, std.c.F.DUPFD_CLOEXEC, @as(c_int, 0));
                if (r < 0) return error.DupFailed;
                return @intCast(r);
            },
        }
    }

    fn closeFd(fd: std.posix.fd_t) void {
        switch (builtin.os.tag) {
            .windows => _ = win.CloseHandle(fd),
            .wasi, .freestanding => {},
            else => _ = std.c.close(fd),
        }
    }

    /// Serves the static dotfs tree at `url` (design/epoch-0/mounts.md, "Static
    /// trees") on a host socket and returns an fd on a `#ℓ` conversation
    /// dialed to it, as for a unix-socket server. `m.err_msg` holds why
    /// the WebSocket handshake failed, for the message if there's no
    /// tree either.
    fn connectStatic(m: *Machine, r: policy.NinePRoot, url: []const u8, comptime what: []const u8) RunError!u31 {
        const shown = ws.Url.elide(url);
        // The web host serves static trees with the page's fetch.
        if (comptime no_threads) return m.fail(what ++ " {f}: static trees are served by the page here", .{shown}) else return m.serveStatic(r, url, what);
    }

    /// No host threads to serve static trees on: the web host.
    const no_threads = builtin.os.tag == .wasi or builtin.os.tag == .freestanding;

    fn serveStatic(m: *Machine, r: policy.NinePRoot, url: []const u8, comptime what: []const u8) RunError!u31 {
        const shown = ws.Url.elide(url);
        var ws_why: [256]u8 = undefined;
        const at = std.mem.indexOf(u8, m.err_msg, ": server answered ").?;
        const ws_said = std.fmt.bufPrint(&ws_why, "{s}", .{m.err_msg[at + 2 ..]}) catch m.err_msg[at + 2 ..];
        const gpa = m.gpa;
        var bb: [std.fs.max_path_bytes]u8 = undefined;
        const opts: statictree.Options = .{
            .headers = r.headers,
            .ca_file = r.ca,
            .proxy = m.opts.proxy orelse .{},
            .cred = m.opts.cred_helpers,
            .blob_dir = if (m.opts.index_cache) |d| std.fmt.bufPrint(&bb, "{s}/blobs", .{d}) catch null else null,
        };
        var why_buf: [256]u8 = undefined;
        var why_len: usize = 0;
        const text = (statictree.fetchIndex(gpa, m.io, url, opts, &why_buf, &why_len) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        }) orelse return m.fail(what ++ " {f}: no 9P server (the WebSocket handshake: {s}) and no static tree (/.fs/index: {s})", .{ shown, ws_said, why_buf[0..why_len] });
        defer gpa.free(text);
        if (r.b3) |want| {
            var got: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(text, &got, .{});
            if (!std.mem.eql(u8, &got, &want))
                return m.fail(what ++ " {f}: b3=: its index has hash {x}…, not the pinned {x}…", .{ shown, got[0..8], want[0..8] });
        }
        const tree = statictree.Tree.create(gpa, m.io, url, text, opts) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return m.fail(what ++ " {f}: static tree: /.fs/index: bad index", .{shown}),
        };
        const sv = statictree.Server.start(gpa, m.io, tree, m.opts.tmp_dir) catch |e| {
            tree.destroy();
            return m.fail(what ++ " {f}: static tree: can't serve it: {s}", .{ shown, @errorName(e) });
        };
        m.static_servers.append(gpa, sv) catch {
            sv.stop();
            return error.OutOfMemory;
        };
        m.conn_static = true;
        // h9's own server, even for a namespace file's mount.
        kern.setPlan(null);
        defer kern.setPlan(&m.plan);
        return dotlConv("dial {s}", sv.dial) catch return m.fail(what ++ " {f}: static tree: {s}", .{ shown, kern.errstr() });
    }

    /// Makes `$home`, `/usr/$user`, in the root's overlay if the root
    /// doesn't have it (design/epoch-0/overlay.md). Best effort: a run
    /// without it works as it did with a read-only root.
    fn makeHome() void {
        var buf: [128]u8 = undefined;
        var st: [512]u8 = undefined;
        const home = std.fmt.bufPrintSentinel(&buf, "/usr/{s}", .{kern.user()}, 0) catch return;
        if (kern.stat(home, &st)) |_| return else |_| {}
        for ([_][:0]const u8{ "/usr", home }) |dir| {
            if (kern.stat(dir, &st)) |_| continue else |_| {}
            const fd = kern.create(dir, kern.OREAD, dmdir | 0o775) catch return;
            kern.close(fd) catch {};
        }
    }

    const dmdir: u32 = 0x80000000;

    /// Binds devlinux's /etc files after the Linux root's /etc when the
    /// root has no resolv.conf, as Alpine's minirootfs hasn't
    /// (design/epoch-0/linux-net.md). Best effort: a root without /etc is
    /// left as it is.
    fn linuxEtc() void {
        var st: [512]u8 = undefined;
        const lv = policy.linux_view;
        if (kern.stat(lv ++ "/etc/resolv.conf", &st)) |_| return else |_| {}
        // /etc over itself first, creatable, so a file made in /etc (apk's
        // own, say) goes to the root's directory, not to #Letc.
        kern.bind(lv ++ "/etc", lv ++ "/etc", kern.MREPL | kern.MCREATE) catch return;
        kern.bind(lv ++ "etc", lv ++ "/etc", kern.MAFTER) catch {};
    }

    /// Puts the root's connection `conn` under a `#ι` conversation
    /// (design/epoch-0/mount-index.md) and returns an fd on its data file, or
    /// returns `conn` itself under `--index none`. Takes `conn`.
    fn indexRoot(m: *Machine, r: policy.NinePRoot, conn: u31) RunError!u31 {
        const shown = ws.Url.elide(r.addr);
        // Under -v, the conversation counts requests even without an index.
        if (m.opts.index == .none and !m.opts.verbose) return conn;
        var arg: [std.fs.max_path_bytes + 64]u8 = undefined;
        const ctl = if (m.opts.index == .none) "" else if (m.opts.root_index) |given| blk: {
            const got = m.giveRootIndex("root", r.addr, given, r.b3) catch |e| {
                kern.close(conn) catch {};
                return e;
            };
            const id = got orelse break :blk "";
            break :blk std.fmt.bufPrint(&arg, "index {d}", .{id}) catch unreachable;
        } else std.fmt.bufPrint(&arg, "server {s} {s}", .{ r.addr, r.spec }) catch return m.fail("root {f}: name too long", .{shown});
        var n: u32 = 0;
        defer kern.close(conn) catch {};
        const fd = hidxConv(ctl, conn, &n) catch return m.fail("root {f}: index: {s}", .{ shown, kern.errstr() });
        m.hidx_root = n;
        return fd;
    }

    /// Reads, compiles, and hands `#ι` a 9P member's `index=` index (the
    /// root's, or a mount's), and returns its number; null when it's to be ignored. One that can't
    /// be read fails the run, as an unreachable root does. With `pin`,
    /// `b3=`'s hash (design/plan-format.md, "Pinned roots"), the index's
    /// text must have that BLAKE3 hash, and one that's ignored without a
    /// pin fails the run, as one with another hash does.
    fn giveRootIndex(m: *Machine, what: []const u8, addr: []const u8, given: RootIndex, pin: ?[32]u8) RunError!?u32 {
        const a = hidx.allocator;
        const from = switch (given) {
            inline else => |x| x,
        };
        const pinned = "{s} {f}: b3=: its index ";
        // The text is hashed, so it's fetched, not taken compiled from
        // the cache.
        const cache: ?rootindex.cache.Cache = if (pin != null) null else if (m.opts.index_cache) |d| .{ .gpa = a, .io = m.io, .dir = d } else null;
        var etag: ?[]u8 = null;
        defer if (etag) |e| a.free(e);
        const text: []u8 = switch (given) {
            .path => |path| std.Io.Dir.cwd().readFileAlloc(m.io, path, a, .limited(rootindex.max_text + 1)) catch |e| switch (e) {
                error.StreamTooLong => {
                    if (pin != null) return m.fail(pinned ++ "is larger than 256 MB", .{ what, ws.Url.elide(addr) });
                    m.indexNote("index: {s} is larger than 256 MB; ignored", .{path});
                    return null;
                },
                else => return m.fail("{s} {f}: index={s}: {s}", .{ what, ws.Url.elide(addr), path, rootIndexError(e) }),
            },
            .url => |url| switch (hstream.fetchIndex(a, m.io, url, .{
                .ca_file = if (m.rootUrl()) |ru| ru.ca else null,
                .proxy = m.opts.proxy orelse .{},
                .cache = if (cache) |*c| c else null,
            }, &m.msg_buf) catch |e| switch (e) {
                error.TooBig => {
                    if (pin != null) return m.fail(pinned ++ "is larger than 256 MB", .{ what, ws.Url.elide(addr) });
                    m.indexNote("index: {f} is larger than 256 MB; ignored", .{ws.Url.elide(url)});
                    return null;
                },
                error.OutOfMemory => return error.OutOfMemory,
                else => return m.fail("{s} {f}: index={f}: {s}", .{ what, ws.Url.elide(addr), ws.Url.elide(url), hstream.fetchError(e, &m.msg_buf) }),
            }) {
                .compiled => |b| {
                    if (pin != null) {
                        a.free(b);
                        return m.fail(pinned ++ "came compiled, so its hash can't be checked", .{ what, ws.Url.elide(addr) });
                    }
                    return m.giveCompiled(b, from, true);
                },
                .text => |t| blk: {
                    etag = t.etag;
                    break :blk t.bytes;
                },
            },
        };
        defer a.free(text);
        if (pin) |want| {
            var got: [32]u8 = undefined;
            std.crypto.hash.Blake3.hash(text, &got, .{});
            if (!std.mem.eql(u8, &got, &want))
                return m.fail(pinned ++ "has hash {x}…, not the pinned {x}…", .{ what, ws.Url.elide(addr), got[0..8], want[0..8] });
        }
        var vbuf: [64]u8 = undefined;
        const version = rootindex.cache.textVersion(text, &vbuf);
        const hit = if (cache) |*c| c.lookup(rootindex.cache.text_key, version) else null;
        const compiled = hit orelse blk: {
            var diag: rootindex.Diag = .{};
            const b = rootindex.compile(a, text, &diag) catch |e| {
                switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.UnknownVersion => m.indexNote("index: {f}: unknown format version; ignored", .{ws.Url.elide(from)}),
                    error.TooBig => m.indexNote("index: {f} is larger than 256 MB; ignored", .{ws.Url.elide(from)}),
                    error.BadIndex => m.indexNote("index: {f}: line {d}: {s}; ignored", .{ ws.Url.elide(from), diag.line, diag.msg }),
                }
                if (pin != null) return m.fail(pinned ++ "doesn't compile", .{ what, ws.Url.elide(addr) });
                return null;
            };
            if (cache) |*c| c.store(rootindex.cache.text_key, version, b);
            break :blk b;
        };
        if (cache) |*c| if (etag) |e| if (given == .url) c.storeEtag(given.url, e, version);
        return m.giveCompiled(compiled, from, hit != null);
    }

    /// Hands `#ι` a compiled index, which it then owns.
    fn giveCompiled(m: *Machine, compiled: []u8, from: []const u8, cached: bool) RunError!?u32 {
        const a = hidx.allocator;
        const mc = kern.mach() orelse {
            a.free(compiled);
            return m.fail("root: not a machine process", .{});
        };
        const owner = @intFromPtr(mc);
        mc.put();
        var lb: [256]u8 = undefined;
        return try hidx.give(owner, compiled, std.fmt.bufPrint(&lb, "{f}", .{ws.Url.elide(from)}) catch from, cached);
    }

    /// An `index=` value: a URL by its scheme, and otherwise a host file.
    fn rootIndexOf(from: []const u8) RootIndex {
        if (std.mem.startsWith(u8, from, "https://") or std.mem.startsWith(u8, from, "http://")) return .{ .url = from };
        return .{ .path = from };
    }

    fn rootIndexError(e: anyerror) []const u8 {
        return switch (e) {
            error.FileNotFound => "not found",
            error.AccessDenied, error.PermissionDenied => "permission denied",
            error.IsDir => "is a directory",
            else => @errorName(e),
        };
    }

    /// A note on stderr under `-v`.
    fn indexNote(m: *Machine, comptime fmt: []const u8, args: anytype) void {
        if (!m.opts.verbose) return;
        m.opts.stdio.err.print("h9: " ++ fmt ++ "\n", args) catch {};
        m.opts.stdio.err.flush() catch {};
    }

    /// Prints the notes of `#ι` conversation `n` under `-v`: how the index
    /// was found and validated, or that there was none.
    fn indexNotes(m: *Machine, n: u32, what: []const u8) void {
        if (!m.opts.verbose) return;
        var buf: [4096]u8 = undefined;
        const st = hidxStatus(n, &buf) orelse return;
        var any = false;
        var lines = std.mem.splitScalar(u8, st, '\n');
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, "index: ")) {
            m.indexNote("{s}", .{l});
            any = true;
        };
        if (!any and std.mem.startsWith(u8, st, "index none")) m.indexNote("index: none for {s}", .{what});
    }

    /// Prints what the root's index saved, under `-v`.
    fn indexCounts(m: *Machine, n: u32) void {
        var buf: [4096]u8 = undefined;
        const st = hidxStatus(n, &buf) orelse return;
        var lines = std.mem.splitScalar(u8, st, '\n');
        // What validating directories as they were used came to.
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, "end: ")) m.indexNote("{s}", .{l["end: ".len..]});
        lines.reset();
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, "requests ")) {
            var f = std.mem.tokenizeScalar(u8, l, ' ');
            _ = f.next();
            const from = f.next() orelse return;
            _ = f.next();
            const sent = std.fmt.parseInt(u64, f.next() orelse return, 10) catch return;
            _ = f.next();
            const boot = std.fmt.parseInt(u64, f.next() orelse "0", 10) catch 0;
            if (boot == 0)
                m.indexNote("index: devmnt sent the root {s} 9P requests; {d} went to the server", .{ from, sent })
            else
                m.indexNote("index: devmnt sent the root {s} 9P requests; {d} went to the server, besides {d} to find the index and check directories", .{ from, sent -| boot, boot });
        };
    }

    /// `#ι` conversation `n`'s status.
    fn hidxStatus(n: u32, buf: []u8) ?[]const u8 {
        return kern.hidxStatus(n, buf);
    }

    /// Starts a `#ι` conversation over the connection `conn`, which the
    /// caller can close after, with the ctl message `ctl` ("server KEY", "index N", or
    /// none for one that only counts), and returns an fd on its data file,
    /// which devmnt mounts, and the conversation's number in `num`.
    fn hidxConv(ctl: []const u8, conn: u31, num: *u32) kern.Error!u31 {
        const dev = "#" ++ policy.hidx_dev ++ "/hidx/";
        const clone = try kern.open(dev ++ "clone", kern.ORDWR);
        defer kern.close(clone) catch {};
        var nbuf: [16]u8 = undefined;
        const n = std.mem.trim(u8, nbuf[0..try kern.pread(clone, &nbuf, 0)], " \n");
        num.* = std.fmt.parseInt(u32, n, 10) catch return error.Kern;
        if (ctl.len > 0) _ = try kern.pwrite(clone, ctl, 0);
        var cmd: [32]u8 = undefined;
        _ = try kern.pwrite(clone, std.fmt.bufPrint(&cmd, "fd {d}", .{conn}) catch unreachable, 0);
        var path: [64]u8 = undefined;
        return kern.open(std.fmt.bufPrintSentinel(&path, dev ++ "{s}/data", .{n}, 0) catch unreachable, kern.ORDWR);
    }

    /// A namespace-file mount's connection `conn` under `#ι`, using its
    /// server's `.fs/index` (design/epoch-0/mount-index.md); `conn` itself under
    /// `--index none`. Takes `conn`.
    fn indexMount(m: *Machine, conn: u31, file: []const u8, spec: []const u8, num: *?u32) u31 {
        if (m.opts.index == .none) return conn;
        var arg: [std.fs.max_path_bytes + 64]u8 = undefined;
        const ctl = std.fmt.bufPrint(&arg, "server {s} {s}", .{ file, spec }) catch return conn;
        var n: u32 = 0;
        const fd = hidxConv(ctl, conn, &n) catch {
            m.indexNote("index: none for {s}: {s}", .{ file, kern.errstr() });
            return conn;
        };
        kern.close(conn) catch {};
        num.* = n;
        return fd;
    }

    /// Starts a `#ℓ` conversation with the ctl message `fmt` ("fd N" for
    /// a connection, which can be closed after, or "dial ADDR") and
    /// returns an fd on its data file, which devmnt mounts.
    fn dotlConv(comptime fmt: []const u8, arg: anytype) kern.Error!u31 {
        const dev = "#" ++ policy.dotl_dev ++ "/dotl/";
        const clone = try kern.open(dev ++ "clone", kern.ORDWR);
        defer kern.close(clone) catch {};
        var nbuf: [16]u8 = undefined;
        const n = std.mem.trim(u8, nbuf[0..try kern.pread(clone, &nbuf, 0)], " \n");
        var cmd: [std.fs.max_path_bytes + 16]u8 = undefined;
        _ = try kern.pwrite(clone, std.fmt.bufPrint(&cmd, fmt, .{arg}) catch return error.Kern, 0);
        var path: [64]u8 = undefined;
        return kern.open(std.fmt.bufPrintSentinel(&path, dev ++ "{s}/data", .{n}, 0) catch unreachable, kern.ORDWR);
    }

    /// The first 9P member of the root stack, if it has one: the root's
    /// connection for redials, `-v`, and the index.
    fn rootUrl(m: *const Machine) ?policy.NinePRoot {
        for (m.plan.binds) |b| if (b.url) |r| if (std.mem.eql(u8, b.to, policy.mount.Stack.root.dev())) return r;
        return null;
    }

    /// The handshake options for a WebSocket root, and for a namespace
    /// file's WebSocket mounts.
    fn rootStreamOptions(m: *const Machine) hstream.HostOptions {
        const r = m.rootUrl();
        return .{
            .headers = if (r) |x| x.headers else &.{},
            .ca_file = if (r) |x| x.ca else null,
            .proxy = m.opts.proxy orelse .{},
            .cred = m.opts.cred_helpers,
        };
    }

    fn mountStreamOptions(m: *const Machine) hstream.HostOptions {
        return .{ .proxy = m.opts.proxy orelse .{}, .cred = m.opts.cred_helpers };
    }

    /// A `#ℓ` conversation over WebSocket connection `conn` to `url`,
    /// which `#ℓ` dials again through hstream if the connection drops and
    /// the server speaks 9P2000.L.Z, so a credential helper runs again
    /// (design/epoch-0/credential-helpers.md). `ident` is the server's 9P-Uid and
    /// 9P-User, for the user map. Returns an fd on its data file.
    fn wsConv(conn: u31, url: []const u8, ident: ?hstream.Identity) kern.Error!u31 {
        const dev = "#" ++ policy.dotl_dev ++ "/dotl/";
        const clone = try kern.open(dev ++ "clone", kern.ORDWR);
        defer kern.close(clone) catch {};
        var nbuf: [16]u8 = undefined;
        const n = std.mem.trim(u8, nbuf[0..try kern.pread(clone, &nbuf, 0)], " \n");
        var cmd: [std.fs.max_path_bytes + 16]u8 = undefined;
        if (ident) |id|
            _ = try kern.pwrite(clone, std.fmt.bufPrint(&cmd, "user {d} {s}", .{ id.uid, id.user }) catch return error.Kern, 0);
        // A comma would split the dial's list, and a space the ctl message.
        if (std.mem.indexOfAny(u8, url, ", \t") == null)
            _ = try kern.pwrite(clone, std.fmt.bufPrint(&cmd, "redial {s}", .{url}) catch return error.Kern, 0);
        _ = try kern.pwrite(clone, std.fmt.bufPrint(&cmd, "fd {d}", .{conn}) catch return error.Kern, 0);
        var path: [64]u8 = undefined;
        return kern.open(std.fmt.bufPrintSentinel(&path, dev ++ "{s}/data", .{n}, 0) catch unreachable, kern.ORDWR);
    }

    /// Connects a host-made WebSocket stream to `url` (`what` names it in
    /// errors: "root", or a namespace file's mount) and returns an fd on
    /// its channel, and in `ident` the server's 9P-Uid and 9P-User, if it
    /// sent them, in `ib`. The connect waits in the kernel, so a note or
    /// the timeout interrupts it.
    fn connectStream(m: *Machine, url: []const u8, o: hstream.HostOptions, comptime what: []const u8, ib: *[ws.max_user]u8, ident: *?hstream.Identity) RunError!u31 {
        const shown = ws.Url.elide(url);
        hstream.setIo(m.io);
        const mc = kern.mach() orelse return m.fail(what ++ " {f}: not a machine process", .{shown});
        const owner = @intFromPtr(mc);
        mc.put();
        const id = hstream.openHost(owner, url, o) catch |e| return m.fail(what ++ " {f}: {s}", .{ shown, switch (e) {
            error.BadUrl => "bad URL",
            error.TooManyStreams => "too many streams",
            error.OutOfMemory => "out of memory",
            error.SystemResources => "can't start a thread",
        } });
        defer hstream.release(id);
        kern.hstreamWait(id) catch return m.fail(what ++ " {f}: {s}", .{ shown, kern.errstr() });
        ident.* = hstream.identity(id, ib);
        return kern.hstreamFd(id) catch return m.fail(what ++ " {f}: {s}", .{ shown, kern.errstr() });
    }

    /// Opens the page's port `addr`, `port!NAME` (design/epoch-0/port-streams.md),
    /// and returns an fd on its channel. Only the web host has ports.
    fn connectPort(m: *Machine, addr: []const u8, comptime what: []const u8) RunError!u31 {
        const name = addr["port!".len..];
        const mc = kern.mach() orelse return m.fail(what ++ " {s}: not a machine process", .{addr});
        const owner = @intFromPtr(mc);
        mc.put();
        const id = hstream.openPort(owner, name) catch |e| return m.fail(what ++ " {s}: {s}", .{ addr, switch (e) {
            error.Unsupported => "unknown network port",
            error.BadUrl => "bad port name",
            error.TooManyStreams => "too many streams",
            error.OutOfMemory => "out of memory",
            error.SystemResources => "can't start a thread",
        } });
        defer hstream.release(id);
        kern.hstreamWait(id) catch return m.fail(what ++ " {s}: {s}", .{ addr, kern.errstr() });
        return kern.hstreamFd(id) catch return m.fail(what ++ " {s}: {s}", .{ addr, kern.errstr() });
    }

    /// Binds `from` over `to`, or with `lower` (a host path), a fresh `#O`
    /// overlay over `#U<lower>` (`#U!c<lower>` when `contained`). A bare
    /// `#O` with no `lower` is a fresh overlay over what `to` is now, as in
    /// a namespace file. `buf` is scratch, and may hold `from`.
    /// Returns the overlay's instance, or null for a plain bind.
    fn bindOrOverlay(from: [:0]const u8, lower: ?[]const u8, contained: bool, to: [:0]const u8, flag: c_int, buf: []u8) kern.Error!?u32 {
        const l = lower orelse {
            if (std.mem.eql(u8, from, "#O")) return try overlay(to, to, flag);
            try kern.bind(from, to, flag);
            return null;
        };
        // A device path: a child machine's caller's channel, `#μsN`
        // (design/child-machines.md).
        if (l.len > 0 and l[0] == '#') return try overlay(std.fmt.bufPrintSentinel(buf, "{s}", .{l}, 0) catch return error.Kern, to, flag);
        return try overlay(std.fmt.bufPrintSentinel(buf, "#U{s}{s}", .{ if (contained) "!c" else "", l }, 0) catch return error.Kern, to, flag);
    }

    /// Binds a fresh `#O` overlay over the directory `lower` at `to`, and
    /// returns its instance.
    fn overlay(lower: [:0]const u8, to: [:0]const u8, flag: c_int) kern.Error!u32 {
        const id = try kern.overlayNew(lower);
        var spec: [16]u8 = undefined;
        kern.bind(std.fmt.bufPrintSentinel(&spec, "#O{d}", .{id}, 0) catch unreachable, to, flag) catch |e| {
            kern.overlayDrop(id);
            return e;
        };
        return id;
    }

    /// `bind -r` (design/epoch-0/mounts.md, "Union instances"): `from` joins a
    /// union merged at every depth at `to`, on top unless `after`, taking
    /// creates with `create`. On a named union, `#O<name>`, it's added
    /// there and nothing is bound. On a union already at `to`, it's
    /// added to that one. Otherwise a new union of `from` and what `to`
    /// is now is bound over `to`.
    fn bindRecursive(from: [:0]const u8, to: [:0]const u8, after: bool, create: bool) kern.Error!void {
        const flags: kern.UnionFlags = .{ .after = after, .create = create };
        if (std.mem.startsWith(u8, to, "#O") and to.len > 2 and std.mem.indexOfScalar(u8, to, '/') == null) {
            _ = try kern.unionAdd(to[2..], from, "", flags);
            return;
        }
        var num: [16]u8 = undefined;
        if (kern.unionOf(to)) |id| {
            _ = try kern.unionAdd(std.fmt.bufPrintSentinel(&num, "{d}", .{id}, 0) catch unreachable, from, "", flags);
            return;
        }
        const id = try kern.unionAdd("", to, "", .{ .after = true });
        _ = kern.unionAdd(std.fmt.bufPrintSentinel(&num, "{d}", .{id}, 0) catch unreachable, from, "", flags) catch |e| {
            kern.overlayDrop(id);
            return e;
        };
        // Creatable: the union itself refuses a create without a member
        // that takes them.
        var spec: [16]u8 = undefined;
        kern.bind(std.fmt.bufPrintSentinel(&spec, "#O{d}", .{id}, 0) catch unreachable, to, kern.MREPL | kern.MCREATE) catch |e| {
            kern.overlayDrop(id);
            return e;
        };
    }

    /// `bind -u from to` (design/epoch-0/upper-layers.md): `from` becomes the up
    /// member of the stack `to` names, or anywhere else, a union of
    /// `from` as the layer over what `to` is now, bound there.
    fn bindUpper(from: [:0]const u8, to: [:0]const u8) kern.Error!void {
        const up: kern.UnionFlags = .{ .up = true, .create = true };
        if (stackName(to)) |sn| {
            var at: [std.fs.max_path_bytes + 1]u8 = undefined;
            _ = try kern.unionAdd(sn.name, from, std.fmt.bufPrintSentinel(&at, "{s}", .{sn.at}, 0) catch return error.Kern, up);
            return;
        }
        if (std.mem.startsWith(u8, to, "#O") and to.len > 2 and std.mem.indexOfScalar(u8, to, '/') == null) {
            _ = try kern.unionAdd(to[2..], from, "", up);
            return;
        }
        const id = try kern.unionAdd("", to, "", .{ .after = true });
        var num: [16]u8 = undefined;
        try upperOver(id, to, kern.unionAdd, .{ std.fmt.bufPrintSentinel(&num, "{d}", .{id}, 0) catch unreachable, from, "", up });
    }

    /// Adds the layer to the fresh union `id` over `to`, with `add` and its
    /// arguments, and binds the union over `to`; the union goes if either
    /// fails.
    fn upperOver(id: u32, to: [:0]const u8, comptime add: anytype, args: anytype) kern.Error!void {
        _ = @call(.auto, add, args) catch |e| {
            kern.overlayDrop(id);
            return e;
        };
        var spec: [16]u8 = undefined;
        kern.bind(std.fmt.bufPrintSentinel(&spec, "#O{d}", .{id}, 0) catch unreachable, to, kern.MREPL | kern.MCREATE) catch |e| {
            kern.overlayDrop(id);
            return e;
        };
    }

    /// Runs a namespace file's operations, as newns does: a failed bind or
    /// mount is skipped, and only a syntax error fails the run. The device
    /// mask is already set, so it can't reach masked devices. Returns
    /// whether the file has a `cd`.
    fn replayNamespace(m: *Machine, text: []const u8, con_id: u32) RunError!bool {
        var cd = false;
        var arena_state: std.heap.ArenaAllocator = .init(m.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var line: usize = 0;
        const ops = newns.parse(arena, text, &line) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Syntax => {
                const w = newns.firstWord(arena, text, line);
                if (w.len > 0) return m.fail("--ns: unknown command '{s}' (for a file, use --ns @{s})", .{ w, w });
                return m.fail("--ns: line {d}: syntax error", .{line});
            },
        };
        for (ops) |op| {
            // A missing target is made in the root's overlay, as a mount
            // flag's is, so a printed plan replays (design/epoch-0/mounts.md,
            // "Destinations").
            switch (op) {
                .bind => |b| m.replayTarget(try m.nsPath(arena, b.to, con_id)),
                .mount => |mt| m.replayTarget(try m.nsPath(arena, mt.to, con_id)),
                else => {},
            }
            try m.replayOp(arena, op, con_id, &cd);
        }
        return cd;
    }

    /// Makes a namespace line's missing target in the root's overlay, if
    /// the root has one.
    fn replayTarget(m: *Machine, to: [:0]const u8) void {
        if (!m.plan.root_overlay or to.len < 2 or to[0] != '/') return;
        var st: [512]u8 = undefined;
        if (kern.stat(to, &st)) |_| return else |_| {}
        mkdirAll(to) catch {};
    }

    fn replayOp(m: *Machine, arena: std.mem.Allocator, op: newns.Op, con_id: u32, cd: *bool) RunError!void {
        switch (op) {
            // A bare #O is a fresh overlay over what the target is now.
            .bind => |b| if (b.flag.upper) {
                // A bare #O is a fresh layer in memory, as --tmp DST:up makes.
                var num: [16]u8 = undefined;
                var fresh: ?u32 = null;
                const from = if (std.mem.eql(u8, b.from, "#O")) blk: {
                    const id = kern.overlayNew(null) catch return;
                    fresh = id;
                    break :blk std.fmt.bufPrintSentinel(&num, "#O{d}", .{id}, 0) catch unreachable;
                } else try m.nsPath(arena, b.from, con_id);
                bindUpper(from, try m.nsPath(arena, b.to, con_id)) catch {
                    if (fresh) |id| kern.overlayDrop(id);
                };
            } else if (b.flag.recursive) {
                bindRecursive(try m.nsPath(arena, b.from, con_id), try m.nsPath(arena, b.to, con_id), b.flag.order == .after, b.flag.create) catch {};
            } else if (std.mem.eql(u8, b.from, "#O")) {
                const to = try m.nsPath(arena, b.to, con_id);
                // Onto a stack, it's the stack's overlay.
                if (stackName(b.to)) |sn| {
                    _ = kern.unionCow(sn.name) catch {};
                } else _ = overlay(to, to, mountFlag(b.flag)) catch {};
            } else kern.bind(try m.nsPath(arena, b.from, con_id), try m.nsPath(arena, b.to, con_id), mountFlag(b.flag)) catch {},
            // A WebSocket URL is connected by h9, as a root is; unlike
            // other failures, one that fails stops the run.
            // Its connection goes through a `#ℓ` conversation
            // (design/epoch-0/dotl.md), so a 9P2000.L server works too.
            .mount => |mt| if (std.mem.indexOf(u8, mt.file, "://") != null or std.mem.startsWith(u8, mt.file, "port!")) {
                // A URL (design/epoch-0/mounts.md, "Namespace files"), connected
                // as a mount flag's is, with the line's settings words;
                // unlike other failures, one that fails stops the run.
                if (m.plan.write == .none) return m.fail("mount {f}: --write=none can't be enforced on a {s} mount", .{ ws.Url.elide(mt.file), if (ws.Url.is(mt.file)) "WebSocket" else "9P" });
                // A port's dial string (design/epoch-0/port-streams.md) as its URL.
                const src = if (std.mem.startsWith(u8, mt.file, "port!")) try std.fmt.allocPrint(arena, "port://{s}", .{mt.file["port!".len..]}) else mt.file;
                var mo: policy.mount.Mount = .{ .kind = .url, .src = src, .dst = mt.to, .spec = if (mt.spec.len > 0) mt.spec else null };
                var headers: std.ArrayList([]const u8) = .empty;
                for (mt.settings) |kv| {
                    const eq = std.mem.indexOfScalar(u8, kv, '=').?;
                    const key = kv[0..eq];
                    const val = kv[eq + 1 ..];
                    if (std.mem.eql(u8, key, "user")) mo.user = val else if (std.mem.eql(u8, key, "ca")) mo.ca = val else if (std.mem.eql(u8, key, "spec")) mo.spec = val else if (std.mem.eql(u8, key, "header")) {
                        if (val.len > 0 and val[0] == '@') {
                            const htext = readFile(arena, try m.nsPath(arena, val[1..], con_id)) catch return m.fail("mount {f}: header={s}: {s}", .{ ws.Url.elide(mt.file), val, kern.errstr() });
                            var lines = std.mem.splitScalar(u8, htext, '\n');
                            while (lines.next()) |l| if (std.mem.trim(u8, l, " \t\r").len > 0) try headers.append(arena, std.mem.trim(u8, l, " \t\r"));
                        } else try headers.append(arena, val);
                    }
                }
                mo.headers = headers.items;
                const r = try policy.ninePConn(arena, mo);
                try m.mountUrl(.{
                    .from = mt.file,
                    .to = try m.nsPath(arena, mt.to, con_id),
                    .flag = switch (mt.flag.order) {
                        .repl => .repl,
                        .before => .before,
                        .after => .after,
                    },
                    .create = mt.flag.create,
                    .recursive = mt.flag.recursive,
                    .upper = mt.flag.upper,
                    .mount = true,
                    .spec = r.spec,
                    .url = r,
                }, false);
            } else if (std.mem.startsWith(u8, mt.file, "tcp!")) {
                // A dial string, which `#ℓ` dials under the network
                // policy, as dotlfs does, and dials again if a 9P2000.L.Z
                // server goes. Like any other mount, one that fails is
                // skipped.
                if (m.plan.write == .none) return m.fail("mount {s}: --write=none can't be enforced on a 9P mount", .{mt.file});
                const dfd = dotlConv("dial {s}", mt.file) catch return;
                var num: ?u32 = null;
                const fd = m.indexMount(dfd, mt.file, mt.spec, &num);
                defer kern.close(fd) catch {};
                _ = kern.mount(fd, -1, try m.nsPath(arena, mt.to, con_id), mountFlag(mt.flag), try arena.dupeSentinel(u8, mt.spec, 0)) catch return;
                if (num) |n| m.indexNotes(n, mt.to);
            } else {
                const fd = kern.open(try m.nsPath(arena, mt.file, con_id), kern.ORDWR) catch return;
                defer kern.close(fd) catch {};
                _ = kern.mount(fd, -1, try m.nsPath(arena, mt.to, con_id), mountFlag(mt.flag), try arena.dupeSentinel(u8, mt.spec, 0)) catch {};
            },
            .unmount => |u| kern.unmount(if (u.from) |f| try m.nsPath(arena, f, con_id) else null, try m.nsPath(arena, u.to, con_id)) catch {},
            .cd => |d| {
                cd.* = true;
                kern.chdir(try m.nsPath(arena, d, con_id)) catch {};
            },
            // newns's rfork(RFCNAMEG): an empty namespace, keeping the mask.
            .clear => kern.rfork(kern.RF.CNAMEG) catch {},
        }
    }

    /// A namespace-file path, with --print's `<id>` console placeholder
    /// filled in.
    fn nsPath(_: *Machine, arena: std.mem.Allocator, p: []const u8, con_id: u32) RunError![:0]const u8 {
        if (std.mem.indexOf(u8, p, "<id>")) |i| return std.fmt.allocPrintSentinel(arena, "{s}{d}{s}", .{ p[0..i], con_id, p[i + 4 ..] }, 0);
        return arena.dupeSentinel(u8, p, 0);
    }

    fn mountFlag(f: newns.Flag) c_int {
        var flag: c_int = switch (f.order) {
            .repl => kern.MREPL,
            .before => kern.MBEFORE,
            .after => kern.MAFTER,
        };
        if (f.create) flag |= kern.MCREATE;
        if (f.cache) flag |= kern.MCACHE;
        return flag;
    }

    fn setEnv(m: *Machine) RunError!void {
        const user = kern.user();
        var home_buf: [96]u8 = undefined;
        const defaults = [_]EnvVar{
            .{ .name = "user", .value = user },
            .{ .name = "home", .value = std.fmt.bufPrint(&home_buf, "/usr/{s}", .{user}) catch "/" },
            .{ .name = "cputype", .value = m.arch.name() },
            .{ .name = "objtype", .value = m.arch.name() },
            .{ .name = "sysname", .value = "h9" },
            .{ .name = "service", .value = "terminal" },
        };
        for (defaults) |e| try putEnv(e.name, e.value);
        // As 9front's boot does: the local timezone, for date and ls -l.
        copyFile("/adm/timezone/local", "/env/timezone");
        // rc lists end each element with a NUL: path=(. /bin).
        try putEnv("path", ".\x00/bin\x00");
        // mk's job count, as 9front's termrc sets it from /dev/sysstat:
        // the CPUs the machine may use (design/epoch-0/self-host.md).
        var nproc_buf: [16]u8 = undefined;
        try putEnv("NPROC", std.fmt.bufPrint(&nproc_buf, "{d}", .{m.cpuCount()}) catch unreachable);
        // The listeners' bound addresses, an rc list (design/epoch-0/serve.md).
        if (m.serve_addrs.len > 0) {
            var list: std.ArrayList(u8) = .empty;
            defer list.deinit(m.gpa);
            for (m.serve_addrs) |a| {
                try list.appendSlice(m.gpa, a);
                try list.append(m.gpa, 0);
            }
            try putEnv("serve", list.items);
        }
        for (m.opts.env) |e| try putEnv(e.name, e.value);
    }

    /// /env/`name`'s value as it is, in `buf`: null if it isn't set or
    /// doesn't fit.
    fn readEnv(name: []const u8, buf: []u8) ?[]const u8 {
        var pbuf: [kern.ERRMAX + 8]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pbuf, "/env/{s}", .{name}, 0) catch return null;
        const fd = kern.open(path, kern.OREAD) catch return null;
        defer kern.close(fd) catch {};
        const n = kern.pread(fd, buf, 0) catch return null;
        if (n == buf.len) return null;
        return buf[0..n];
    }

    fn putEnv(name: []const u8, value: []const u8) RunError!void {
        var buf: [kern.ERRMAX + 8]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&buf, "/env/{s}", .{name}, 0) catch return error.NamespaceFailed;
        const fd = kern.create(path, kern.OWRITE, 0o664) catch return;
        defer kern.close(fd) catch {};
        _ = kern.pwrite(fd, value, 0) catch {};
    }

    fn copyFile(from: [:0]const u8, to: [:0]const u8) void {
        const in = kern.open(from, kern.OREAD) catch return;
        defer kern.close(in) catch {};
        var buf: [4096]u8 = undefined;
        const n = kern.pread(in, &buf, 0) catch return;
        const out = kern.create(to, kern.OWRITE, 0o664) catch return;
        defer kern.close(out) catch {};
        _ = kern.pwrite(out, buf[0..n], 0) catch {};
    }

    /// Reads a guest program, searching $path for bare names, and returns
    /// the path it was found at with its contents.
    fn readGuest(m: *Machine, arena: std.mem.Allocator, name: []const u8) RunError!struct { path: []const u8, bytes: []u8 } {
        const direct = name.len > 0 and (name[0] == '/' or std.mem.startsWith(u8, name, "./") or std.mem.startsWith(u8, name, "../"));
        if (direct) {
            const path = try std.fmt.allocPrintSentinel(arena, "{s}", .{name}, 0);
            const b = readFile(arena, path) catch |e| {
                m.err_msg = kern.errstr();
                return e;
            };
            return .{ .path = path, .bytes = b };
        }
        var last: RunError = error.NotFound;
        for ([_][]const u8{ ".", "/bin" }) |dir| {
            const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0);
            if (readFile(arena, path)) |b| return .{ .path = path, .bytes = b } else |e| last = e;
        }
        m.err_msg = "file does not exist";
        return last;
    }

    fn readFile(gpa: std.mem.Allocator, path: [:0]const u8) RunError![]u8 {
        var dbuf: [512]u8 = undefined;
        const n = kern.stat(path, &dbuf) catch return error.NotFound;
        // Dir: size[2] type[2] dev[4] qid[13] mode[4] ... length[8] at 2+2+4+13+4+4+4 = 33.
        if (n < 41) return error.NotExecutable;
        const mode = std.mem.readInt(u32, dbuf[21..25], .little);
        if (mode & 0x80000000 != 0) return error.NotExecutable;
        const len = std.mem.readInt(u64, dbuf[33..41], .little);
        if (len > 1 << 30) return error.NotExecutable;
        const fd = kern.open(path, kern.OREAD) catch return error.NotExecutable;
        defer kern.close(fd) catch {};
        const bytes = try gpa.alloc(u8, @intCast(len));
        var off: usize = 0;
        while (off < len) {
            const got = kern.pread(fd, bytes[off..], @intCast(off)) catch return error.NotExecutable;
            if (got == 0) break;
            off += got;
        }
        return bytes[0..off];
    }
};

/// The largest FPsave: arm64's, 32 128-bit registers then FPCR and FPSR
/// as 32-bit words (libmach's FPREGSIZE, 520 bytes).
const fpsave_max = 32 * 16 + 8;

/// The FP registers in 9front's FPsave layout, as /proc/n/fpregs serves
/// them: on arm64 `regs[32][2]`, `control`, `status`; on amd64 and 386
/// the FXSAVE area.
fn fpsave(x: *const engine.Extra, buf: *[fpsave_max]u8) []u8 {
    switch (x.*) {
        .arm64 => |a| {
            for (a.v, 0..) |q, i| std.mem.writeInt(u128, buf[i * 16 ..][0..16], q, .little);
            std.mem.writeInt(u32, buf[512..516], @truncate(a.fpcr), .little);
            std.mem.writeInt(u32, buf[516..520], @truncate(a.fpsr), .little);
            return buf[0..fpsave_max];
        },
        .amd64, .i386 => |t| {
            @memcpy(buf[0..@sizeOf(engine.Fxsave)], std.mem.asBytes(&t.fx));
            return buf[0..@sizeOf(engine.Fxsave)];
        },
    }
}

/// Takes back an FPsave image from `fpsave`, keeping the thread pointer.
fn setFpsave(x: *engine.Extra, img: []const u8) void {
    switch (x.*) {
        .arm64 => |*a| {
            for (&a.v, 0..) |*q, i| q.* = std.mem.readInt(u128, img[i * 16 ..][0..16], .little);
            a.fpcr = std.mem.readInt(u32, img[512..516], .little);
            a.fpsr = std.mem.readInt(u32, img[516..520], .little);
        },
        .amd64, .i386 => |*t| {
            @memcpy(std.mem.asBytes(&t.fx), img[0..@sizeOf(engine.Fxsave)]);
            // MXCSR's reserved bits would make FXRSTOR fault.
            t.fx.mxcsr &= 0xffff;
        },
    }
}

/// Writes one line to the trace, under `lock`, as dumpFault does.
fn traceLine(w: *std.Io.Writer, lock: *std.atomic.Mutex, line: []const u8) void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
    defer lock.unlock();
    w.writeAll(line) catch {};
    w.flush() catch {};
}

/// Prints a fault to the trace: the Ureg, the faulting address and the PC
/// symbolized from the a.out symbol table. `lock` keeps it in one piece
/// among the other processes' trace lines.
fn dumpFault(w: *std.Io.Writer, lock: *std.atomic.Mutex, u: *const engine.Ureg, f: engine.Fault, bytes: []const u8) void {
    while (!lock.tryLock()) std.atomic.spinLoopHint();
    defer lock.unlock();
    dumpFaultTo(w, u, f, bytes) catch {};
    w.flush() catch {};
}

fn dumpFaultTo(w: *std.Io.Writer, u: *const engine.Ureg, f: engine.Fault, bytes: []const u8) std.Io.Writer.Error!void {
    try w.print("h9: fault: {t} addr=0x{x} syndrome=0x{x}\n", .{ f.access, f.addr, f.syndrome });
    try w.writeAll("h9: pc ");
    try writeSym(w, bytes, u.pc());
    try w.writeAll("\n");
    switch (u.*) {
        .arm64 => |r| {
            for (r.r, 0..) |v, i| {
                try w.print("R{d}\t0x{x:0>16}", .{ i, v });
                try w.writeAll(if (i % 4 == 3) "\n" else "  ");
            }
            try w.print("\nSP\t0x{x:0>16}  PC\t0x{x:0>16}  PSR\t0x{x:0>16}  TYPE\t0x{x:0>16}\n", .{ r.sp, r.pc, r.psr, r.type });
            try w.writeAll("h9: lr ");
            try writeSym(w, bytes, r.r[30]);
            try w.writeAll("\n");
        },
        .amd64 => |r| {
            inline for (.{ "ax", "bx", "cx", "dx", "si", "di", "bp", "r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15", "pc", "sp", "flags" }, 0..) |name, i| {
                try w.print("{s}\t0x{x:0>16}", .{ name, @field(r, name) });
                try w.writeAll(if (i % 4 == 3) "\n" else "  ");
            }
            try w.writeAll("\n");
        },
        .i386 => |r| {
            inline for (.{ "ax", "bx", "cx", "dx", "si", "di", "bp", "sp", "pc", "flags", "trap", "ecode" }, 0..) |name, i| {
                try w.print("{s}\t0x{x:0>8}", .{ name, @field(r, name) });
                try w.writeAll(if (i % 4 == 3) "\n" else "  ");
            }
        },
    }
}

fn writeSym(w: *std.Io.Writer, bytes: []const u8, addr: u64) std.Io.Writer.Error!void {
    if (aout.symbolize(bytes, addr)) |s| {
        try w.print("0x{x} {s}+0x{x}", .{ addr, s.name, addr - s.value });
    } else try w.print("0x{x}", .{addr});
}
