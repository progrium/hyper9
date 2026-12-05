// zig build vulkan-driver: the guest's Vulkan driver (design/vulkan-driver.md)
// for amd64 and arm64 Linux against glibc and musl, into
// zig-out/vulkan-driver/<arch>-<libc>/. So far that's libh9_tint.so, Tint's
// SPIR-V to WGSL behind tint/h9_tint.h and tint/h9_xfb.h, which the driver
// links.
//
// Tint builds from Dawn's source at the pinned revision (-Ddawn-src, the
// same checkout gpu-client uses): tint/sources.txt lists the files Dawn's
// CMake build compiles for the library (Tint's SPIR-V reader, WGSL reader
// and writer, and IR, with SPIRV-Tools and some of Abseil), and
// tint/gen_spirv_tools.py makes SPIRV-Tools' generated tables. The Tint
// fixes h9 carries, tint/tint.patch, are applied to the checkout first, as
// scripts/vulkan-driver.sh does. libc++ is linked statically, so the
// library needs only libc.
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

// addSteps adds `vulkan-driver`.
pub fn addSteps(b: *std.Build, dawn: []const u8) void {
    const step = b.step("vulkan-driver", "Build the guest Vulkan driver's libh9_tint.so for amd64 and arm64 Linux, glibc and musl, into zig-out/vulkan-driver (design/vulkan-driver.md; -Ddawn-src)");
    const gen = generate(b, dawn);
    const patched = patch(b, dawn);
    for (client.targets) |t| {
        const lib = tint(b, dawn, gen, t, .ReleaseSmall);
        lib.step.dependOn(&patched.step);
        const dest: std.Build.InstallDir = .{ .custom = b.fmt("vulkan-driver/{s}", .{t.dir}) };
        step.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = dest }, .dylib_symlinks = false }).step);
    }
}
