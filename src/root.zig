//! h9: run 9front executables on host hypervisors.

pub const aout = @import("abi/plan9/aout.zig");
/// Linux ELF binaries (design/epoch-0/linux-personality.md).
pub const linux_elf = @import("abi/linux/elf.zig");
pub const engine = @import("engine.zig");
pub const loader = @import("abi/plan9/loader.zig");
pub const segment = @import("segment.zig");
pub const kern = @import("kern.zig");
pub const Machine = @import("machine.zig").Machine;
pub const hostpty = @import("hostpty.zig");
pub const Mount = Machine.Mount;
pub const Status = @import("machine.zig").Status;
pub const RootChanges = @import("machine.zig").RootChanges;
pub const Program = @import("machine.zig").Program;
pub const EnvVar = @import("machine.zig").EnvVar;
pub const policy = @import("policy.zig");
/// The machine's resolver for guest DNS (design/linux-dns.md).
pub const resolver = @import("resolver.zig");
pub const Policy = policy.Policy;
/// What a machine reaches outside through (design/host-handles.md).
pub const host = @import("host/host.zig");
pub const Host = host.Host;
pub const guestmem = @import("guestmem.zig");
pub const syscall = @import("abi/plan9/syscall.zig");
pub const newns = @import("newns.zig");
pub const consin = @import("consin.zig");
pub const ws = @import("ws.zig");
pub const hstream = @import("hstream.zig");
/// Credential helpers for WebSocket handshakes (design/epoch-0/credential-helpers.md).
pub const cred = @import("cred.zig");
/// `--serve` listeners (design/epoch-0/serve.md).
pub const serve = @import("serve.zig");
pub const gfx = @import("gfx.zig");
pub const rootindex = @import("rootindex.zig");
pub const web = @import("web.zig");
/// The 9P2000.L server over a tree in memory that the dotl tests use,
/// for tests/engines.zig's [fd-mounts] cases; only in tests.
pub const dotl_test_server = if (@import("builtin").is_test) @import("dotl/testserver.zig").Server else void;

/// What this h9 was built from, for `--version`.
pub const build_info = struct {
    const o = @import("build_options");
    /// `git describe`, or -Dversion.
    pub const version: []const u8 = o.version;
    /// The pinned 9front release and source revision, and drawterm's.
    pub const ninefront_release: []const u8 = o.ninefront_release;
    pub const ninefront_rev: []const u8 = o.ninefront_rev;
    pub const drawterm_rev: []const u8 = o.drawterm_rev;
    /// The GUI backend for --gfx (design/epoch-0/gfx.md), or "none".
    pub const gfx: []const u8 = o.gfx;
    /// The GPU device's backend (design/gpu-device.md): dawn, echo, or none.
    pub const gpu: []const u8 = o.gpu;
    /// The built-in root (design/epoch-0/builtin-root.md).
    pub const builtin_root = @import("machine.zig").builtin_root;
};

test {
    _ = aout;
    _ = loader;
    _ = segment;
    _ = engine;
    _ = kern;
    _ = guestmem;
    _ = syscall;
    _ = policy;
    _ = host;
    _ = @import("mount.zig");
    _ = @import("resolver.zig");
    _ = newns;
    _ = consin;
    _ = ws;
    _ = hstream;
    _ = hostpty;
    _ = cred;
    _ = serve;
    _ = gfx;
    _ = @import("child.zig");
    _ = @import("abi/linux/nr.zig");
    _ = @import("abi/linux/mm.zig");
    _ = @import("kern/mm.zig");
    _ = @import("abi/linux/elf.zig");
    _ = @import("abi/linux/vclock.zig");
    _ = @import("abi/linux/signal.zig");
    _ = @import("abi/linux/sys.zig");
    _ = @import("abi/linux/locks.zig");
    _ = @import("abi/linux/cputime.zig");
    _ = @import("abi/linux/netlink.zig");
    _ = @import("dotl/attr.zig");
    _ = @import("dotl/wire.zig");
    _ = @import("dotl/client.zig");
    _ = @import("dotl/server.zig");
    _ = @import("dotl/kern.zig");
    _ = rootindex;
    _ = @import("rootindex/kern.zig");
    _ = @import("statictree.zig");
}
