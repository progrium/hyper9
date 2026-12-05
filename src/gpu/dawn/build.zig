//! The Dawn backend's part of the build (design/gpu-device.md): the
//! server in src/gpu/dawn/server.cpp, linked with the prebuilt Dawn that
//! `scripts/fetch.sh dawn` (or scripts/dawn-build.sh) leaves in
//! .local/dawn/<target>, and its host tests. build.zig calls `link` for
//! -Dgpu=dawn and `addTest` for `zig build gpu-dawn-test`.
const std = @import("std");

/// .local/dawn's name for a target, or null where Dawn isn't built.
pub fn targetDir(t: std.Target) ?[]const u8 {
    return switch (t.os.tag) {
        .linux => if (t.abi.isGnu()) switch (t.cpu.arch) {
            .x86_64 => "x86_64-linux-gnu",
            .aarch64 => "aarch64-linux-gnu",
            else => null,
        } else null,
        .macos => switch (t.cpu.arch) {
            .aarch64 => "aarch64-macos",
            .x86_64 => "x86_64-macos",
            else => null,
        },
        else => null,
    };
}

pub const Dawn = struct {
    include: []const u8,
    lib: []const u8,
};

/// The prebuilt Dawn for the target, or a reason it's missing.
pub fn find(b: *std.Build, t: std.Target) union(enum) { ok: Dawn, missing: []const u8 } {
    const name = targetDir(t) orelse
        return .{ .missing = "Dawn is built for Linux (glibc) x86_64 and aarch64, and macOS arm64 and x86_64, only" };
    const dir = b.pathJoin(&.{ ".local/dawn", name });
    const lib = b.pathJoin(&.{ dir, "lib" });
    b.root.root_dir.handle.access(b.graph.io, b.pathJoin(&.{ lib, "libwebgpu_dawn.a" }), .{}) catch
        return .{ .missing = b.fmt("{s}/libwebgpu_dawn.a is missing; run scripts/fetch.sh dawn (or scripts/dawn-build.sh)", .{lib}) };
    return .{ .ok = .{ .include = b.pathJoin(&.{ dir, "include" }), .lib = lib } };
}

pub const cxx_flags: []const []const u8 = &.{ "-std=c++20", "-fno-rtti", "-fno-exceptions" };

/// Adds the Dawn server to the module and links Dawn: what -Dgpu=dawn
/// puts in place of src/gpu/echo.c.
pub fn link(b: *std.Build, m: *std.Build.Module, d: Dawn) void {
    m.link_libc = true;
    m.link_libcpp = true;
    m.addIncludePath(b.path(d.include));
    m.addCSourceFiles(.{ .root = b.path("src/gpu/dawn"), .files = &.{ "server.cpp", "scanout.cpp", "sharing.cpp" }, .flags = cxx_flags });
    // gpu-sharing allocates Vulkan memory itself on Linux, with the
    // Vulkan headers from Dawn's source (scripts/fetch.sh dawn).
    if (m.resolved_target.?.result.os.tag == .linux)
        m.addIncludePath(b.path(".local/src/dawn/third_party/vulkan-headers/src/include"));
    m.addObjectFile(b.path(b.pathJoin(&.{ d.lib, "libdawn_wire.a" })));
    m.addObjectFile(b.path(b.pathJoin(&.{ d.lib, "libwebgpu_dawn.a" })));
    const t = m.resolved_target.?.result;
    if (t.os.tag == .macos) {
        for ([_][]const u8{ "Metal", "QuartzCore", "IOSurface", "IOKit", "CoreFoundation", "Foundation" }) |f|
            m.linkFramework(f, .{});
    } else {
        m.linkSystemLibrary("dl", .{});
        m.linkSystemLibrary("pthread", .{});
    }
}

/// The Dawn server's host tests: Dawn's wire client in the same process
/// standing in for the guest (src/gpu/dawn/server_test.cpp).
pub fn addTest(b: *std.Build, target: std.Build.ResolvedTarget, d: Dawn) *std.Build.Step.Compile {
    const m = b.createModule(.{ .target = target, .optimize = .safe });
    link(b, m, d);
    m.addCSourceFiles(.{ .root = b.path("src/gpu/dawn"), .files = &.{"server_test.cpp"}, .flags = cxx_flags });
    return b.addExecutable(.{ .name = "gpu-dawn-test", .root_module = m });
}
