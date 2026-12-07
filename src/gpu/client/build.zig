// zig build gpu-client: libwebgpu_h9, the guest's webgpu.h over Dawn Wire
// (design/gpu-device.md), for amd64 and arm64 Linux against glibc and musl,
// with its test programs, into zig-out/gpu-client/<arch>-<libc>/.
//
// It builds from Dawn's source at the pinned revision (-Ddawn-src, default
// .local/src/dawn), a git checkout with third_party/abseil-cpp, jinja2, and
// markupsafe. Dawn's generators (Python, with its jinja2) write the headers,
// the proc table, and the wire client's code; Zig compiles only what the
// wire client needs: the client, a little of dawn/common and Tint's WGSL
// feature tables, and Abseil's containers and synchronization. libc++ is
// linked statically, so the library needs only libc.
const std = @import("std");

const dawn_srcs = [_][]const u8{
    "src/dawn/wire/ChunkedCommandHandler.cpp",
    "src/dawn/wire/ChunkedCommandSerializer.cpp",
    "src/dawn/wire/InlineSharedMemoryManager.cpp",
    "src/dawn/wire/ObjectHandle.cpp",
    "src/dawn/wire/SupportedFeatures.cpp",
    "src/dawn/wire/Wire.cpp",
    "src/dawn/wire/WireClient.cpp",
    // src/gpu/client/wire_deserialize_allocator.cpp in its place.
    "src/dawn/wire/client/Adapter.cpp",
    "src/dawn/wire/client/Buffer.cpp",
    "src/dawn/wire/client/Client.cpp",
    "src/dawn/wire/client/ClientDoers.cpp",
    "src/dawn/wire/client/ClientInlineMemoryTransferService.cpp",
    "src/dawn/wire/client/Device.cpp",
    "src/dawn/wire/client/EventManager.cpp",
    "src/dawn/wire/client/Instance.cpp",
    "src/dawn/wire/client/LimitsAndFeatures.cpp",
    "src/dawn/wire/client/ObjectBase.cpp",
    "src/dawn/wire/client/ObjectStore.cpp",
    "src/dawn/wire/client/QuerySet.cpp",
    "src/dawn/wire/client/Queue.cpp",
    "src/dawn/wire/client/ResourceTable.cpp",
    "src/dawn/wire/client/ShaderModule.cpp",
    "src/dawn/wire/client/Surface.cpp",
    "src/dawn/wire/client/Texture.cpp",
    "src/dawn/common/FutureUtils.cpp",
    "src/dawn/common/RefCounted.cpp",
    "src/dawn/common/StringViewUtils.cpp",
    "src/dawn/common/SystemHandle.cpp",
    "src/dawn/common/WGPUDeviceCallbackInfos.cpp",
    "src/utils/log.cc",
    "src/tint/lang/wgsl/enums.cc",
    "src/tint/lang/wgsl/feature_status.cc",
};

const gen_srcs = [_][]const u8{
    "src/dawn/dawn_proc.cpp",
    "src/dawn/wire/WireCmd_autogen.cpp",
    "src/dawn/wire/wgpu_structs_autogen.cpp",
    "src/dawn/wire/client/ClientHandlers_autogen.cpp",
    "src/dawn/wire/client/wgpu_structs_autogen.cpp",
};

const absl_srcs = [_][]const u8{
    "absl/base/internal/cycleclock.cc",
    "absl/base/internal/low_level_alloc.cc",
    "absl/base/internal/raw_logging.cc",
    "absl/base/internal/spinlock.cc",
    "absl/base/internal/spinlock_wait.cc",
    "absl/base/internal/sysinfo.cc",
    "absl/base/internal/thread_identity.cc",
    "absl/base/internal/unscaledcycleclock.cc",
    "absl/base/throw_delegate.cc",
    "absl/container/internal/hashtablez_sampler.cc",
    "absl/container/internal/hashtablez_sampler_force_weak_definition.cc",
    "absl/container/internal/raw_hash_set.cc",
    "absl/debugging/internal/address_is_readable.cc",
    "absl/debugging/stacktrace.cc",
    "absl/hash/internal/city.cc",
    "absl/hash/internal/hash.cc",
    "absl/numeric/int128.cc",
    "absl/strings/ascii.cc",
    "absl/strings/charconv.cc",
    "absl/strings/internal/charconv_bigint.cc",
    "absl/strings/internal/charconv_parse.cc",
    "absl/strings/internal/memutil.cc",
    "absl/strings/internal/str_format/arg.cc",
    "absl/strings/internal/str_format/bind.cc",
    "absl/strings/internal/str_format/extension.cc",
    "absl/strings/internal/str_format/float_conversion.cc",
    "absl/strings/internal/str_format/output.cc",
    "absl/strings/internal/str_format/parser.cc",
    "absl/strings/internal/utf8.cc",
    "absl/strings/match.cc",
    "absl/strings/numbers.cc",
    "absl/synchronization/internal/create_thread_identity.cc",
    "absl/synchronization/internal/futex_waiter.cc",
    "absl/synchronization/internal/kernel_timeout.cc",
    "absl/synchronization/internal/per_thread_sem.cc",
    "absl/synchronization/internal/waiter_base.cc",
    "absl/synchronization/mutex.cc",
    "absl/time/clock.cc",
    "absl/time/duration.cc",
    "absl/time/internal/cctz/src/time_zone_fixed.cc",
    "absl/time/internal/cctz/src/time_zone_if.cc",
    "absl/time/internal/cctz/src/time_zone_impl.cc",
    "absl/time/internal/cctz/src/time_zone_info.cc",
    "absl/time/internal/cctz/src/time_zone_libc.cc",
    "absl/time/internal/cctz/src/time_zone_lookup.cc",
    "absl/time/internal/cctz/src/time_zone_posix.cc",
    "absl/time/internal/cctz/src/zone_info_source.cc",
    "absl/time/time.cc",
};

pub const tests = [_][]const u8{ "clear", "compute", "bigwrite", "share" };

pub const Target = struct { dir: []const u8, arch: std.Target.Cpu.Arch, abi: std.Target.Abi };
pub const targets = [_]Target{
    .{ .dir = "amd64-glibc", .arch = .x86_64, .abi = .gnu },
    .{ .dir = "amd64-musl", .arch = .x86_64, .abi = .musl },
    .{ .dir = "arm64-glibc", .arch = .aarch64, .abi = .gnu },
    .{ .dir = "arm64-musl", .arch = .aarch64, .abi = .musl },
};

pub const Gen = struct { gen: std.Build.LazyPath, version: std.Build.LazyPath, wrap: std.Build.LazyPath };

// generate runs Dawn's generators and gen_wrap.py once; their output is the
// same for every target.
pub fn generate(b: *std.Build, dawn: []const u8) Gen {
    const python = b.option([]const u8, "python", "Python 3 for Dawn's generators (default python3)") orelse "python3";
    const common = [_][]const u8{
        "--template-dir", b.pathJoin(&.{ dawn, "generator/templates" }),
        "--root-dir",     dawn,
        "--jinja2-path",  b.pathJoin(&.{ dawn, "third_party/jinja2" }),
        "--markupsafe-path", b.pathJoin(&.{ dawn, "third_party/markupsafe" }),
    };
    const json = b.addSystemCommand(&.{ python, b.pathJoin(&.{ dawn, "generator/dawn_json_generator.py" }) });
    for ([_][2][]const u8{
        .{ "--dawn-json", "src/dawn/dawn.json" },
        .{ "--wire-json", "src/dawn/dawn_wire.json" },
        .{ "--native-json", "src/dawn/dawn_native.json" },
        .{ "--kotlin-json", "src/dawn/dawn_kotlin.json" },
        .{ "--webgpu-kt-docs", "src/dawn/webgpu_kt_docs.json" },
    }) |a| json.addArgs(&.{ a[0], b.pathJoin(&.{ dawn, a[1] }) });
    json.addArgs(&.{ "--targets", "headers,cpp_headers,proc,wire" });
    json.addArgs(&common);
    json.addArg("--output-dir");
    const gen = json.addOutputDirectoryArg("dawn-gen");

    const ver = b.addSystemCommand(&.{ python, b.pathJoin(&.{ dawn, "generator/dawn_version_generator.py" }), "gen", "--dawn-dir", dawn, "--version-json", b.pathJoin(&.{ dawn, "src/dawn/dawn_version.json" }) });
    ver.addArgs(&common);
    ver.addArg("--output-dir");
    const version = ver.addOutputDirectoryArg("dawn-version");
    // The version header comes from .git/HEAD, which the generator's
    // inputs don't show the build system.
    ver.has_side_effects = true;

    const wrap = b.addSystemCommand(&.{ python, "src/gpu/client/gen_wrap.py" });
    wrap.addFileArg(gen.path(b, "include/dawn/dawn_proc_table.h"));
    const wrap_inc = wrap.addOutputFileArg("wrap.inc");
    return .{ .gen = gen, .version = version, .wrap = wrap_inc.dirname() };
}

pub fn includes(b: *std.Build, m: *std.Build.Module, dawn: []const u8, g: Gen) void {
    m.addIncludePath(g.version.path(b, "include"));
    m.addIncludePath(g.gen.path(b, "include"));
    m.addIncludePath(g.gen.path(b, "src"));
    m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dawn, "include" }) });
    m.addIncludePath(.{ .cwd_relative = dawn });
    m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dawn, "src" }) });
}

// library builds libwebgpu_h9.so for one target.
pub fn library(b: *std.Build, dawn: []const u8, g: Gen, t: Target, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const rt = b.resolveTargetQuery(.{
        .cpu_arch = t.arch,
        .os_tag = .linux,
        .abi = t.abi,
        // glibc 2.28 (Debian 10, RHEL 8) and later.
        .glibc_version = if (t.abi == .gnu) .{ .major = 2, .minor = 28, .patch = 0 } else null,
    });
    const m = b.createModule(.{ .target = rt, .optimize = optimize, .link_libc = true, .link_libcpp = true, .pic = true });
    includes(b, m, dawn, g);
    const absl = b.pathJoin(&.{ dawn, "third_party/abseil-cpp" });
    m.addIncludePath(.{ .cwd_relative = absl });
    m.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ dawn, "src/dawn/partition_alloc" }) });
    m.addIncludePath(g.wrap);
    const flags = [_][]const u8{
        "-std=c++20",              "-fno-exceptions",           "-fno-rtti",
        "-fvisibility=hidden",     "-fvisibility-inlines-hidden", "-DNDEBUG",
        "-DDAWN_HAVE_UTILS_BUILD_CONFIG", "-DWGPU_SHARED_LIBRARY", "-DWGPU_IMPLEMENTATION",
        "-DTINT_BUILD_WGSL_READER=1", "-DTINT_BUILD_IS_LINUX=1", "-DTINT_BUILD_IS_MAC=0",
        "-DTINT_BUILD_IS_WIN=0",   "-ffunction-sections",       "-fdata-sections",
        "-Wno-everything",
    };
    m.addCSourceFiles(.{ .root = .{ .cwd_relative = dawn }, .files = &dawn_srcs, .flags = &flags });
    m.addCSourceFiles(.{ .root = g.gen, .files = &gen_srcs, .flags = &flags });
    m.addCSourceFiles(.{ .root = .{ .cwd_relative = absl }, .files = &absl_srcs, .flags = &flags });
    m.addCSourceFiles(.{ .root = b.path("src/gpu/client"), .files = &.{ "h9gpu_client.cpp", "wire_deserialize_allocator.cpp" }, .flags = &flags });
    const lib = b.addLibrary(.{ .name = "webgpu_h9", .root_module = m, .linkage = .dynamic });
    lib.setVersionScript(b.path("src/gpu/client/exports.map"));
    lib.link_gc_sections = true;
    return lib;
}

pub fn program(b: *std.Build, dawn: []const u8, g: Gen, lib: *std.Build.Step.Compile, name: []const u8, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const m = b.createModule(.{ .target = lib.root_module.resolved_target, .optimize = optimize, .link_libc = true });
    includes(b, m, dawn, g);
    m.addIncludePath(b.path("src/gpu/client"));
    m.addCSourceFile(.{ .file = b.path(b.fmt("src/gpu/client/test/{s}.c", .{name})), .flags = &.{ "-std=c11", "-Wall" } });
    m.linkLibrary(lib);
    const exe = b.addExecutable(.{ .name = name, .root_module = m });
    // Found beside the program, wherever the directory is mounted.
    exe.root_module.addRPathSpecial("$ORIGIN");
    exe.root_module.addRPathSpecial("$ORIGIN/../lib");
    return exe;
}

// Built is what addSteps returns for others that build on gpu-client: Dawn's
// source, its generated headers, and libwebgpu_h9.so for each target.
pub const Built = struct { dawn: []const u8, gen: Gen, libs: [targets.len]*std.Build.Step.Compile };

// addSteps adds `gpu-client`.
pub fn addSteps(b: *std.Build) Built {
    const step = b.step("gpu-client", "Build libwebgpu_h9, the guest's webgpu.h over Dawn Wire, and its test programs for amd64 and arm64 Linux, glibc and musl, into zig-out/gpu-client (design/gpu-device.md; -Ddawn-src)");
    const dawn = b.option([]const u8, "dawn-src", "Dawn's source at the pinned revision, for gpu-client (default .local/src/dawn)") orelse
        b.pathJoin(&.{ b.root.root_dir.path orelse ".", b.root.sub_path, ".local/src/dawn" });
    const optimize: std.builtin.OptimizeMode = .ReleaseSmall;
    const g = generate(b, dawn);
    step.dependOn(&b.addInstallFileWithDir(b.path("src/gpu/client/h9gpu_client.h"), .{ .custom = "gpu-client/include" }, "h9gpu_client.h").step);
    // webgpu.h and webgpu_cpp.h at the pin, for building guest programs
    // against the library (scripts/llama-gpu-demo.sh): Dawn's own headers
    // in include/webgpu, which include the generated ones in include/dawn.
    for ([_][]const u8{ "webgpu.h", "webgpu_cpp.h", "webgpu_cpp_print.h", "webgpu_enum_class_bitmasks.h" }) |h|
        step.dependOn(&b.addInstallFileWithDir(.{ .cwd_relative = b.pathJoin(&.{ dawn, "include/webgpu", h }) }, .{ .custom = "gpu-client/include/webgpu" }, h).step);
    for ([_][]const u8{ "dawn/webgpu.h", "dawn/webgpu_cpp.h", "dawn/webgpu_cpp_print.h", "webgpu/webgpu_cpp_chained_struct.h" }) |h|
        step.dependOn(&b.addInstallFileWithDir(g.gen.path(b, b.pathJoin(&.{ "include", h })), .{ .custom = "gpu-client/include" }, h).step);
    step.dependOn(&b.addInstallFileWithDir(g.version.path(b, "include/dawn/dawn_version.h"), .{ .custom = "gpu-client/include" }, "dawn/dawn_version.h").step);
    var libs: [targets.len]*std.Build.Step.Compile = undefined;
    for (targets, 0..) |t, i| {
        const lib = library(b, dawn, g, t, optimize);
        libs[i] = lib;
        const dest: std.Build.InstallDir = .{ .custom = b.fmt("gpu-client/{s}", .{t.dir}) };
        step.dependOn(&b.addInstallArtifact(lib, .{ .dest_dir = .{ .override = dest }, .dylib_symlinks = false }).step);
        // Programs built for Dawn's own library load this one by its name.
        const link = b.addInstallFileWithDir(lib.getEmittedBin(), dest, "libwebgpu_dawn.so");
        step.dependOn(&link.step);
        for (tests) |name| {
            const exe = program(b, dawn, g, lib, name, optimize);
            step.dependOn(&b.addInstallArtifact(exe, .{ .dest_dir = .{ .override = dest } }).step);
        }
    }
    return .{ .dawn = dawn, .gen = g, .libs = libs };
}
