// zig build vulkan-driver: the guest's Vulkan driver (design/vulkan-driver.md)
// for amd64 and arm64 Linux against glibc and musl, into
// zig-out/vulkan-driver/<arch>-<libc>/: libvulkan_h9.so, its manifest
// h9_icd.<cpu>.json, libh9_tint.so, Tint's SPIR-V to WGSL behind
// tint/h9_tint.h and tint/h9_xfb.h, and a copy of gpu-client's
// libwebgpu_h9.so, the two libraries the driver links and finds beside
// itself. The musl builds with Wayland also have wlvk (test/wlvk.c).
//
// Tint builds from Dawn's source at the pinned revision (-Ddawn-src, the
// same checkout gpu-client uses): tint/sources.txt lists the files Dawn's
// CMake build compiles for the library (Tint's SPIR-V reader, WGSL reader
// and writer, and IR, with SPIRV-Tools and some of Abseil), and
// tint/gen_spirv_tools.py makes SPIRV-Tools' generated tables. The Tint
// fixes h9 carries, tint/tint.patch, are applied to the checkout first, as
// scripts/vulkan-driver.sh does. libc++ is linked statically, so the
// library needs only libc.
//
// The driver builds from Mesa at the pin (-Dmesa-src, default .local/src/mesa
// from `scripts/fetch.sh mesa`), with mesa.patch applied and src/h9 linked
// here, by Meson with zig cc as its cross compiler (mesa-cross.sh). Meson
// keeps its build directories in .local/vulkan-driver/cross, so a rebuild
// is incremental; it needs meson, ninja, pkg-config, glslang, and Python 3
// with Mako.
const std = @import("std");
const client = @import("../client/build.zig");


const sources = @embedFile("tint/sources.txt");

// The SPIRV-Tools tables gen_spirv_tools.py writes, the same for every target.
fn generate(b: *std.Build, dawn: []const u8) std.Build.LazyPath {
    const python = b.option([]const u8, "tint-python", "Python 3 for SPIRV-Tools' generators, for vulkan-driver (default python3)") orelse "python3";
    const gen = b.addSystemCommand(&.{python});
    gen.addFileArg(b.path("src/gpu/vulkan/tint/gen_spirv_tools.py"));
    gen.addArg(dawn);
    return gen.addOutputDirectoryArg("spirv-tools-gen");
}

// patch applies tint/tint.patch to a clean copy of the files it touches.
fn patch(b: *std.Build, dawn: []const u8) *std.Build.Step.Run {
    const script =
        \\git -C "$1" checkout -q -- src/tint/lang/core/ir/validator src/tint/lang/spirv/reader &&
        \\git -C "$1" apply "$(realpath "$2")"
    ;
    const run = b.addSystemCommand(&.{ "sh", "-c", script, "sh", dawn });
    run.addFileArg(b.path("src/gpu/vulkan/tint/tint.patch"));
    run.has_side_effects = true;
    return run;
}

// tint builds libh9_tint.so for one target.
pub fn tint(b: *std.Build, dawn: []const u8, gen: std.Build.LazyPath, t: client.Target, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const rt = b.resolveTargetQuery(.{
        .cpu_arch = t.arch,
        .os_tag = .linux,
        .abi = t.abi,
        .glibc_version = if (t.abi == .gnu) .{ .major = 2, .minor = 28, .patch = 0 } else null,
    });
    const m = b.createModule(.{ .target = rt, .optimize = optimize, .link_libc = true, .link_libcpp = true, .pic = true });
    for ([_][]const u8{
        "",                                    "include",
        "third_party/abseil-cpp",              "third_party/spirv-tools/src",
        "third_party/spirv-tools/src/include", "third_party/spirv-headers/src/include",
    }) |dir| m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dawn, dir }) });
    m.addIncludePath(gen);
    const flags = [_][]const u8{
        "-std=c++20",                     "-fno-exceptions",             "-fno-rtti",
        "-fvisibility=hidden",            "-fvisibility-inlines-hidden", "-DNDEBUG",
        "-DDAWN_HAVE_UTILS_BUILD_CONFIG", "-DTINT_BUILD_SPV_READER=1",   "-DTINT_BUILD_SPV_WRITER=1",
        "-DTINT_BUILD_WGSL_READER=1",     "-DTINT_BUILD_WGSL_WRITER=1",  "-DTINT_BUILD_NULL_WRITER=1",
        "-DTINT_BUILD_MSL_WRITER=0",      "-DTINT_BUILD_HLSL_WRITER=0",  "-DTINT_BUILD_GLSL_WRITER=0",
        "-DTINT_BUILD_GLSL_VALIDATOR=0",  "-DTINT_BUILD_IR_BINARY=0",    "-DTINT_BUILD_IS_LINUX=1",
        "-DTINT_BUILD_IS_MAC=0",          "-DTINT_BUILD_IS_WIN=0",       "-ftemplate-depth=1024",
        "-ffunction-sections",            "-fdata-sections",             "-Wno-everything",
    };
    var files: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, sources, '\n');
    while (it.next()) |line| files.append(b.allocator, line) catch @panic("OOM");
    m.addCSourceFiles(.{ .root = .{ .cwd_relative = dawn }, .files = files.items, .flags = &flags });
    m.addCSourceFiles(.{ .root = b.path("src/gpu/vulkan/tint"), .files = &.{ "h9_tint.cpp", "h9_xfb.cpp" }, .flags = &flags });
    const lib = b.addLibrary(.{ .name = "h9_tint", .root_module = m, .linkage = .dynamic });
    lib.link_gc_sections = true;
    return lib;
}

// patchMesa applies mesa.patch to a clean copy of the files it touches, and
// links src/h9 to this directory, as scripts/vulkan-driver.sh does.
fn patchMesa(b: *std.Build, mesa: []const u8) *std.Build.Step.Run {
    const script =
        \\git -C "$1" checkout -q -- meson.build meson.options src/meson.build src/vulkan/wsi &&
        \\git -C "$1" apply "$(realpath "$2")" &&
        \\ln -sfn "$(realpath "$3")" "$1/src/h9"
    ;
    const run = b.addSystemCommand(&.{ "sh", "-c", script, "sh", mesa });
    run.addFileArg(b.path("src/gpu/vulkan/mesa.patch"));
    run.addDirectoryArg(b.path("src/gpu/vulkan"));
    run.has_side_effects = true;
    return run;
}

// waylandRoot is h9wl's Alpine root for a musl target (scripts/fetch.sh
// gui), whose libwayland-client the driver's Wayland WSI is built against,
// or null where there's none.
fn waylandRoot(b: *std.Build, t: client.Target) ?[]const u8 {
    if (t.abi != .musl) return null;
    const arch = if (t.arch == .x86_64) "amd64" else "arm64";
    const root = b.pathJoin(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, ".local/linux", b.fmt("gui-{s}", .{arch}) });
    std.Io.Dir.cwd().access(b.graph.io, b.pathJoin(&.{ root, "usr/lib/pkgconfig/wayland-client.pc" }), .{}) catch return null;
    return root;
}

// wlvk is test/wlvk.c, a Vulkan Wayland client linked to the driver in out
// with no loader, for the driver's swapchains on h9wl.
fn wlvk(b: *std.Build, mesa_src: []const u8, t: client.Target, root: []const u8, out: std.Build.LazyPath) *std.Build.Step.Compile {
    const target = b.resolveTargetQuery(.{ .cpu_arch = t.arch, .os_tag = .linux, .abi = .musl });
    const m = b.createModule(.{ .target = target, .optimize = .ReleaseSafe, .link_libc = true });
    const flags = [_][]const u8{ "-std=gnu11", "-Wall", "-Wno-unused-parameter" };
    m.addCSourceFiles(.{ .root = b.path("src/gpu/vulkan/test"), .files = &.{"wlvk.c"}, .flags = &flags });
    m.addCSourceFiles(.{ .root = b.path("src/h9wl/proto"), .files = &.{"xdg-shell-protocol.c"}, .flags = &flags });
    m.addIncludePath(b.path("src/h9wl/proto"));
    m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ mesa_src, "include" }) });
    m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
    m.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/lib" }) });
    m.addLibraryPath(out);
    for ([_][]const u8{ "wayland-client", "vulkan_h9", "m" }) |l| m.linkSystemLibrary(l, .{ .use_pkg_config = .no });
    m.addRPathSpecial("$ORIGIN");
    return b.addExecutable(.{ .name = "wlvk", .root_module = m, .linkage = .dynamic });
}

// driver builds libvulkan_h9.so and its manifest for one target into a
// directory.
fn driver(b: *std.Build, mesa: *std.Build.Step.Run, mesa_src: []const u8, gpu: client.Built, t: client.Target, webgpu: *std.Build.Step.Compile, h9_tint: *std.Build.Step.Compile) std.Build.LazyPath {
    const family = switch (t.arch) {
        .x86_64 => "x86_64",
        .aarch64 => "aarch64",
        else => unreachable,
    };
    const run = b.addSystemCommand(&.{"sh"});
    run.addFileArg(b.path("src/gpu/vulkan/mesa-cross.sh"));
    run.step.dependOn(&mesa.step);
    run.addArg(mesa_src);
    run.addArg(b.pathJoin(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, ".local/vulkan-driver/cross", t.dir }));
    run.addArg(b.fmt("{s}-linux-{s}{s}", .{ family, @tagName(t.abi), if (t.abi == .gnu) ".2.28" else "" }));
    run.addArg(family);
    run.addDirectoryArg(gpu.gen.gen.path(b, "include"));
    run.addDirectoryArg(gpu.gen.version.path(b, "include"));
    run.addArg(b.pathJoin(&.{ gpu.dawn, "include" }));
    run.addDirectoryArg(webgpu.getEmittedBin().dirname());
    run.addDirectoryArg(h9_tint.getEmittedBin().dirname());
    const out = run.addOutputDirectoryArg("driver");
    // Wayland WSI for musl, against h9wl's Alpine root (scripts/fetch.sh gui)
    // when it's there; headless otherwise.
    if (waylandRoot(b, t)) |root| run.addArg(root);
    // Meson tracks Mesa's and the driver's sources itself.
    run.has_side_effects = true;
    return out;
}

// addSteps adds `vulkan-driver`.
pub fn addSteps(b: *std.Build, gpu: client.Built) void {
    const step = b.step("vulkan-driver", "Build the guest Vulkan driver, libvulkan_h9.so with libh9_tint.so, for amd64 and arm64 Linux, glibc and musl, into zig-out/vulkan-driver (design/vulkan-driver.md; -Ddawn-src, -Dmesa-src)");
    const mesa = b.option([]const u8, "mesa-src", "Mesa's source at the pinned revision, for vulkan-driver (default .local/src/mesa)") orelse
        b.pathJoin(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, ".local/src/mesa" });
    const gen = generate(b, gpu.dawn);
    const patched = patch(b, gpu.dawn);
    const mesa_patched = patchMesa(b, mesa);
    for (client.targets, gpu.libs) |t, webgpu| {
        const lib = tint(b, gpu.dawn, gen, t, .ReleaseSmall);
        lib.step.dependOn(&patched.step);
        const dest: std.Build.InstallDir = .{ .custom = b.fmt("vulkan-driver/{s}", .{t.dir}) };
        step.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = dest }, .dylib_symlinks = false }).step);
        const out = driver(b, mesa_patched, mesa, gpu, t, webgpu, lib);
        // With gpu-client's library beside them, the directory is all a
        // root needs besides a loader.
        step.dependOn(&b.addInstallFileWithDir(webgpu.getEmittedBin(), dest, "libwebgpu_h9.so").step);
        if (waylandRoot(b, t)) |root| step.dependOn(&b.addInstallArtifact(wlvk(b, mesa, t, root, out), .{ .dest_dir = .{ .override = dest } }).step);
        step.dependOn(&b.addInstallDirectory(.{ .source_dir = out, .install_dir = dest, .install_subdir = "" }).step);
    }
}
