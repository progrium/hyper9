// zig build h9wl: the Wayland compositor for Linux guests
// (design/wayland-compositor.md) and its test clients wlfill (wl_shm) and
// wlgpu (h9_gpu_buffer_v1), for amd64 and arm64 musl, into
// zig-out/h9wl/<arch>-musl/ beside a copy of libwebgpu_h9.so.
//
// They link against the Alpine libraries and headers in h9wl's Linux roots
// (scripts/fetch.sh gui makes .local/linux/gui-amd64 and gui-arm64), which
// are also the roots they run in, and against libwebgpu_h9.so from zig
// build gpu-client (or a prebuilt one, -Dgpu-client=DIR for amd64 and
// -Dgpu-client-arm64=DIR). Dawn's headers give webgpu.h. An architecture
// whose root or library is missing is skipped; the step fails only when
// both are.
const std = @import("std");

/// zig-out/h9wl/<dir>: h9wl for each guest architecture.
pub const Arch = struct { dir: []const u8, arch: std.Target.Cpu.Arch, root: []const u8 };
pub const arches = [_]Arch{
    .{ .dir = "amd64-musl", .arch = .x86_64, .root = "gui-amd64" },
    .{ .dir = "arm64-musl", .arch = .aarch64, .root = "gui-arm64" },
};

const sources = [_][]const u8{ "main.c", "render.c", "input.c", "xwayland.c", "gpubuf.c", "dmabuf.c" };
const protocols = [_][]const u8{
    "xdg-shell-protocol.c",
    "xdg-decoration-unstable-v1-protocol.c",
    "viewporter-protocol.c",
    "presentation-time-protocol.c",
    "h9-gpu-buffer-v1-protocol.c",
    "linux-dmabuf-v1-protocol.c",
};
const flags = [_][]const u8{ "-std=gnu11", "-Wall", "-Wno-unused-parameter" };

fn fromRoot(b: *std.Build, sub: []const u8) []const u8 {
    return b.pathJoin(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, sub });
}

fn exists(b: *std.Build, path: []const u8) bool {
    std.Io.Dir.cwd().access(b.graph.io, path, .{}) catch return false;
    return true;
}

pub fn addSteps(b: *std.Build) void {
    const step = b.step("h9wl", "Build h9wl, the Wayland compositor for Linux guests, and its test clients, into zig-out/h9wl/amd64-musl and arm64-musl (design/wayland-compositor.md; needs scripts/fetch.sh gui and zig build gpu-client, or -Dgpu-client=DIR)");
    const clients = [_][]const u8{
        b.option([]const u8, "gpu-client", "libwebgpu_h9 for amd64 musl, for h9wl (default zig-out/gpu-client/amd64-musl)") orelse
            fromRoot(b, "zig-out/gpu-client/amd64-musl"),
        b.option([]const u8, "gpu-client-arm64", "libwebgpu_h9 for arm64 musl, for h9wl (default zig-out/gpu-client/arm64-musl)") orelse
            fromRoot(b, "zig-out/gpu-client/arm64-musl"),
    };
    // webgpu.h is the same in every target's Dawn, so any built one does.
    const dawn_inc = for ([_][]const u8{ "x86_64-linux-gnu", "aarch64-linux-gnu", "x86_64-macos", "aarch64-macos" }) |t| {
        const d = fromRoot(b, b.fmt(".local/dawn/{s}/include", .{t}));
        if (exists(b, d)) break d;
    } else fromRoot(b, ".local/dawn/x86_64-linux-gnu/include");
    if (!exists(b, dawn_inc)) {
        step.dependOn(&b.addFail(b.fmt("h9wl: {s} is missing; run scripts/fetch.sh dawn for webgpu.h", .{dawn_inc})).step);
        return;
    }
    var missing: ?[]const u8 = null;
    var built = false;
    for (arches, clients) |a, client| {
        const root_path = fromRoot(b, b.fmt(".local/linux/{s}", .{a.root}));
        const lib_so = b.pathJoin(&.{ client, "libwebgpu_h9.so" });
        if (!exists(b, root_path)) {
            missing = missing orelse b.fmt("h9wl: {s} is missing; run scripts/fetch.sh gui for h9wl's Linux root", .{root_path});
            continue;
        }
        if (!exists(b, lib_so)) {
            missing = missing orelse b.fmt("h9wl: {s} is missing; run zig build gpu-client, or pass -Dgpu-client=DIR", .{lib_so});
            continue;
        }
        addArch(b, step, a, root_path, client, dawn_inc);
        built = true;
    }
    if (!built) step.dependOn(&b.addFail(missing.?).step);
}

fn addArch(b: *std.Build, step: *std.Build.Step, a: Arch, root_path: []const u8, client: []const u8, dawn_inc: []const u8) void {
    const target = b.resolveTargetQuery(.{ .cpu_arch = a.arch, .os_tag = .linux, .abi = .musl });
    const dest: std.Build.InstallDir = .{ .custom = b.fmt("h9wl/{s}", .{a.dir}) };
    const lib = b.pathJoin(&.{ root_path, "usr/lib" });
    const inc = b.pathJoin(&.{ root_path, "usr/include" });

    const m = b.createModule(.{ .target = target, .optimize = .ReleaseSafe, .link_libc = true });
    m.addCSourceFiles(.{ .root = b.path("src/h9wl"), .files = &sources, .flags = &flags });
    m.addCSourceFiles(.{ .root = b.path("src/h9wl/proto"), .files = &protocols, .flags = &flags });
    m.addIncludePath(.{ .cwd_relative = dawn_inc });
    m.addIncludePath(.{ .cwd_relative = inc });
    m.addLibraryPath(.{ .cwd_relative = lib });
    m.addLibraryPath(.{ .cwd_relative = client });
    for ([_][]const u8{ "wayland-server", "xkbcommon", "webgpu_h9" }) |l| m.linkSystemLibrary(l, .{ .use_pkg_config = .no });
    m.addRPathSpecial("$ORIGIN");
    m.addRPathSpecial("$ORIGIN/../lib");
    const exe = b.addExecutable(.{ .name = "h9wl", .root_module = m, .linkage = .dynamic });
    step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = dest } }).step);

    const t = b.createModule(.{ .target = target, .optimize = .ReleaseSafe, .link_libc = true });
    t.addCSourceFiles(.{ .root = b.path("src/h9wl"), .files = &.{"test/wlfill.c"}, .flags = &flags });
    t.addCSourceFiles(.{ .root = b.path("src/h9wl/proto"), .files = &.{ "xdg-shell-protocol.c", "xdg-decoration-unstable-v1-protocol.c" }, .flags = &flags });
    t.addIncludePath(.{ .cwd_relative = inc });
    t.addLibraryPath(.{ .cwd_relative = lib });
    t.linkSystemLibrary("wayland-client", .{ .use_pkg_config = .no });
    const fill = b.addExecutable(.{ .name = "wlfill", .root_module = t, .linkage = .dynamic });
    step.dependOn(&b.addInstallArtifact(fill, .{ .dest_dir = .{ .override = dest } }).step);

    const g = b.createModule(.{ .target = target, .optimize = .ReleaseSafe, .link_libc = true });
    g.addCSourceFiles(.{ .root = b.path("src/h9wl"), .files = &.{"test/wlgpu.c"}, .flags = &flags });
    g.addCSourceFiles(.{ .root = b.path("src/h9wl/proto"), .files = &.{ "xdg-shell-protocol.c", "h9-gpu-buffer-v1-protocol.c" }, .flags = &flags });
    g.addIncludePath(.{ .cwd_relative = dawn_inc });
    g.addIncludePath(.{ .cwd_relative = inc });
    g.addIncludePath(b.path("src/gpu/client"));
    g.addLibraryPath(.{ .cwd_relative = lib });
    g.addLibraryPath(.{ .cwd_relative = client });
    for ([_][]const u8{ "wayland-client", "webgpu_h9" }) |l| g.linkSystemLibrary(l, .{ .use_pkg_config = .no });
    g.addRPathSpecial("$ORIGIN");
    const gpu = b.addExecutable(.{ .name = "wlgpu", .root_module = g, .linkage = .dynamic });
    step.dependOn(&b.addInstallArtifact(gpu, .{ .dest_dir = .{ .override = dest } }).step);

    step.dependOn(&b.addInstallFileWithDir(.{ .cwd_relative = b.pathJoin(&.{ client, "libwebgpu_h9.so" }) }, dest, "libwebgpu_h9.so").step);

    // The layer for Linux roots: h9wl and the library where a root keeps
    // them, and the protocol's XML for toolkits and programs, as a tar to
    // unpack over a root that has Wayland's and xkbcommon's libraries.
    const stage = b.addWriteFiles();
    _ = stage.addCopyFile(exe.getEmittedBin(), "usr/bin/h9wl");
    _ = stage.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ client, "libwebgpu_h9.so" }) }, "usr/lib/libwebgpu_h9.so");
    _ = stage.addCopyFile(b.path("src/h9wl/protocol/h9-gpu-buffer-v1.xml"), "usr/share/wayland-protocols/h9/h9-gpu-buffer-v1.xml");
    const tar = b.addSystemCommand(&.{ "tar", "-czf" });
    const archive = tar.addOutputFileArg(b.fmt("h9wl-{s}.tar.gz", .{a.dir}));
    tar.addArg("-C");
    tar.addDirectoryArg(stage.getDirectory());
    tar.addArgs(&.{ "usr" });
    step.dependOn(&b.addInstallFileWithDir(archive, .{ .custom = "h9wl" }, b.fmt("h9wl-{s}.tar.gz", .{a.dir})).step);
}
