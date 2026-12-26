//! Steps: `zig build` (library checks and the demo), `run`, `test`, `test-leaks`, `test-gpu`, `bench`, `docs`, `lint`.
//! Module for others: `zvkpu`. For their `build.zig`: `androidLibc`, `canLink`, `Emscripten`.

const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const ndk = b.option(
        []const u8,
        "android_ndk",
        "The Android NDK, needed for Android targets (default: $ANDROID_NDK_HOME)",
    ) orelse b.graph.environ_map.get("ANDROID_NDK_HOME");

    // vulkan-zig generates the bindings from the official registry, so no Vulkan SDK is needed. libvulkan is opened at
    // runtime: nothing links it here.
    const vulkan = b.dependency("vulkan_zig", .{
        .registry = b.dependency("vulkan_headers", .{}).path("registry/vk.xml"),
    }).module("vulkan-zig");
    const zvkpu = b.addModule("zvkpu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // std.DynLib needs libc to open libvulkan on Linux. See src/Loader.zig.
        .link_libc = true,
        .imports = &.{.{ .name = "vulkan", .module = vulkan }},
    });
    const options = b.addOptions();
    // Named after the package: Zig refuses two packages whose options are the same file.
    options.addOption([]const u8, "zvkpu_version", @import("build.zig.zon").version);
    zvkpu.addOptions("build_options", options);
    if (target.result.os.tag == .emscripten) {
        // The programs below are for Vulkan.
        return addWebgpu(b, zvkpu, try .find(b));
    }
    try addWgpu(b, zvkpu, try androidSysroot(b, target, ndk));

    const programs: Programs = .{ .b = b, .zvkpu = zvkpu, .libc = try androidLibc(b, target, ndk) };
    if (!canLink(b, target)) {
        for ([_]*std.Build.Module{ zvkpu, programs.module("tests/gpu.zig") }) |root|
            b.getInstallStep().dependOn(&b.addTest(.{ .root_module = root, .emit_object = true }).step);
        return;
    }
    const demo = programs.executable("zvkpu", "src/main.zig");
    b.installArtifact(demo);
    programs.step("run", "List the GPUs and check a compute shader", demo);
    const unit_tests = programs.tests(zvkpu, null);
    const gpu_tests = programs.tests(programs.module("tests/gpu.zig"), null);
    // So that cross-compiling checks all the code.
    for ([_]*std.Build.Step.Compile{ unit_tests, gpu_tests }) |tests| b.getInstallStep().dependOn(&tests.step);
    programs.step("test", "Run the tests that need no GPU", unit_tests);
    programs.step("test-gpu", "Run the tests that need a Vulkan driver: lavapipe is enough", gpu_tests);
    programs.step("bench", "Draw frames without a window and report their times (--report FILE for JSON)", programs.executable("zvkpu-bench", "bench/frames.zig"));

    const docs = b.addInstallDirectory(.{
        .source_dir = b.addLibrary(.{ .name = "zvkpu", .root_module = zvkpu }).getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    b.step("docs", "Write the API documentation to zig-out/docs").dependOn(&docs.step);
    // For developers of this package. Its users do not need zlinter.
    if (b.isRoot()) if (b.lazyDependency("zlinter", .{ .optimize = .ReleaseSafe })) |zlinter| {
        const lint = b.addRunArtifact(zlinter.artifact("zlinter"));
        lint.addPassthruArgs();
        b.step("lint", "Check the code against PROJECT_STANDARDS.md (-- --fix formats it)").dependOn(&lint.step);

        const leak_runner: std.Build.Step.Compile.TestRunner = .{ .path = zlinter.namedLazyPath("leak_runner"), .mode = .simple };
        programs.step("test-leaks", "Run the tests with each allocation failing in turn", programs.tests(zvkpu, leak_runner));
    };
}

/// Everything here that is run, set up alike.
const Programs = struct {
    b: *std.Build,
    zvkpu: *std.Build.Module,
    libc: ?std.Build.LazyPath,

    fn module(self: Programs, path: []const u8) *std.Build.Module {
        return self.b.createModule(.{
            .root_source_file = self.b.path(path),
            .target = self.zvkpu.resolved_target,
            .optimize = self.zvkpu.optimize,
            .imports = &.{.{ .name = "zvkpu", .module = self.zvkpu }},
        });
    }

    fn executable(self: Programs, name: []const u8, path: []const u8) *std.Build.Step.Compile {
        return self.finish(self.b.addExecutable(.{ .name = name, .root_module = self.module(path) }));
    }

    /// Null is Zig's own runner.
    fn tests(self: Programs, root: *std.Build.Module, runner: ?std.Build.Step.Compile.TestRunner) *std.Build.Step.Compile {
        return self.finish(self.b.addTest(.{ .root_module = root, .test_runner = runner }));
    }

    fn finish(self: Programs, compile: *std.Build.Step.Compile) *std.Build.Step.Compile {
        compile.setLibCFile(self.libc);
        // Bionic links only dynamically. Elsewhere Zig chooses.
        if (self.libc != null) compile.linkage = .dynamic;
        return compile;
    }

    /// Arguments after `--` reach the program.
    fn step(self: Programs, name: []const u8, description: []const u8, program: *std.Build.Step.Compile) void {
        const run = self.b.addRunArtifact(program);
        if (program.kind == .exe) run.addPassthruArgs();
        self.b.step(name, description).dependOn(&run.step);
    }
};

/// Whether a program for `target` can be linked on this machine. For macOS only on a Mac, which has Apple's frameworks:
/// elsewhere compile to objects, as a check.
pub fn canLink(b: *std.Build, target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag != .macos or b.graph.host.result.os.tag == .macos;
}

/// The libc of the Android NDK at `ndk`, as a libc file for `Compile.setLibCFile`. Null when `target` is not Android.
/// Every executable or library that imports zvkpu for Android needs it, so apps call this from their own `build.zig`:
/// `artifact.setLibCFile(try @import("zvkpu").androidLibc(b, target, ndk))`.
pub fn androidLibc(b: *std.Build, target: std.Build.ResolvedTarget, ndk: ?[]const u8) !?std.Build.LazyPath {
    const sysroot = try androidSysroot(b, target, ndk) orelse return null;
    // The NDK keeps crtbegin with the rest of the C runtime, where a GCC toolchain has its own directory for it.
    const contents = b.fmt(
        \\include_dir={s}
        \\sys_include_dir={s}
        \\crt_dir={s}
        \\msvc_lib_dir=
        \\kernel32_lib_dir=
        \\cc_dir={s}
        \\darwin_sdk_dir=
        \\
    , .{ sysroot.include, sysroot.arch_include, sysroot.lib, sysroot.lib });
    return b.addWriteFiles().add("android-libc.txt", contents);
}

/// Directories of `<ndk>/toolchains/llvm/prebuilt/<host>/sysroot/usr`.
const AndroidSysroot = struct {
    include: []const u8,
    /// The headers that differ between architectures.
    arch_include: []const u8,
    /// The C runtime and the system libraries of the target's API level.
    lib: []const u8,
};

fn androidSysroot(b: *std.Build, target: std.Build.ResolvedTarget, ndk: ?[]const u8) !?AndroidSysroot {
    if (!target.result.abi.isAndroid()) return null;
    const root = ndk orelse {
        std.log.err("an Android target needs the NDK: pass -Dandroid_ndk=<path> or set ANDROID_NDK_HOME", .{});
        return error.AndroidNdkMissing;
    };
    const host = switch (b.graph.host.result.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64", // The NDK ships one macOS toolchain, a universal binary under this name.
        .windows => "windows-x86_64",
        else => return error.AndroidNdkUnsupportedHost,
    };
    const triple = switch (target.result.cpu.arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        else => return error.AndroidArchUnsupported,
    };
    const usr = b.pathJoin(&.{ root, "toolchains", "llvm", "prebuilt", host, "sysroot", "usr" });
    // The API level is part of the target: aarch64-linux-android.29 by default.
    const api = b.fmt("{d}", .{target.result.os.version_range.linux.android});
    return .{
        .include = b.pathJoin(&.{ usr, "include" }),
        .arch_include = b.pathJoin(&.{ usr, "include", triple }),
        .lib = b.pathJoin(&.{ usr, "lib", triple, api }),
    };
}

/// The Emscripten SDK, which links pages for `wasm32-emscripten`, and brings a libc and libraries for them. Whoever links
/// one gives `em++` the arguments `--use-port=emdawnwebgpu` and `--js-library=` with this package's lazy path `web_js`.
pub const Emscripten = struct {
    /// Its `upstream/emscripten`.
    path: []const u8,
    /// Where it keeps what it downloads and builds.
    cache: []const u8,

    /// Where `$EMSDK` says, which the SDK's own setup sets.
    pub fn find(b: *std.Build) !Emscripten {
        const root = b.graph.environ_map.get("EMSDK") orelse {
            std.log.err("wasm32-emscripten needs the Emscripten SDK, and $EMSDK to say where it is", .{});
            return error.EmscriptenMissing;
        };
        const path = b.pathJoin(&.{ root, "upstream", "emscripten" });
        return .{ .path = path, .cache = b.graph.environ_map.get("EM_CACHE") orelse b.pathJoin(&.{ path, "cache" }) };
    }

    /// Runs one of its programs.
    pub fn run(self: Emscripten, b: *std.Build, tool: []const u8, name: []const u8) *std.Build.Step.Run {
        const step = std.Build.Step.Run.create(b, name);
        step.addFileArg(.{ .cwd_relative = b.pathJoin(&.{ self.path, tool }) });
        return step;
    }

    /// The headers of its libc, which every installation has.
    pub fn libcInclude(self: Emscripten, b: *std.Build) std.Build.LazyPath {
        return .{ .cwd_relative = b.pathJoin(&.{ self.path, "cache", "sysroot", "include" }) };
    }

    /// Gives `translation` the headers of a library Emscripten knows, in the folder `include` of its cache. It downloads
    /// and builds the library once.
    pub fn addPort(self: Emscripten, translation: *std.Build.Step.TranslateC, port: []const u8, include: []const u8) void {
        const b = translation.step.owner;
        const install = self.run(b, "embuilder", b.fmt("build {s} with Emscripten (once)", .{port}));
        install.addArgs(&.{ "build", port });
        translation.step.dependOn(&install.step);
        translation.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ self.cache, include }) });
    }
};

/// The browser's own WebGPU, through the port `emdawnwebgpu`.
fn addWebgpu(b: *std.Build, zvkpu: *std.Build.Module, emscripten: Emscripten) void {
    const header = b.addTranslateC(.{
        .root_source_file = b.path("src/wgpu/webgpu.h"),
        // It uses only fixed-width integers, pointers and size_t. Zig has headers for those on WASI, laid out the same.
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi }),
        .optimize = zvkpu.optimize.?,
    });
    emscripten.addPort(header, "emdawnwebgpu", "ports/emdawnwebgpu/emdawnwebgpu_pkg/webgpu/include");
    zvkpu.addImport("webgpu", header.createModule());
    b.addNamedLazyPath("web_js", b.path("src/wgpu/web.js"));
}

/// Links the official static library of wgpu-native, and translates its C header.
fn addWgpu(b: *std.Build, zvkpu: *std.Build.Module, android: ?AndroidSysroot) !void {
    const target = zvkpu.resolved_target.?;
    const os = target.result.os.tag;
    const is_msvc = target.result.abi == .msvc;
    // zvkpu does not compile without its header.
    const has_release = switch (os) {
        .linux => android != null or target.result.abi.isGnu(),
        .windows => is_msvc or target.result.cpu.arch == .x86_64,
        .macos => true,
        else => false,
    };
    if (!has_release) std.process.fatal("wgpu-native has no library for {t}-{t}-{t}: see the list in build.zig.zon", .{
        target.result.cpu.arch, os, target.result.abi,
    });
    // Android is Linux to Zig, with its own wgpu-native release.
    const release = try b.dependencyLazy(b.fmt("wgpu_{s}_{t}{s}", .{
        if (android != null) "android" else @tagName(os),
        target.result.cpu.arch,
        if (os != .windows) "" else if (is_msvc) "_msvc" else "_gnu",
    }), .{});

    const header = b.addTranslateC(.{
        .root_source_file = release.path("include/webgpu/wgpu.h"),
        // translate-c takes no libc file, so it cannot see the NDK. The header uses only fixed-width integers, pointers
        // and size_t, laid out the same with musl, whose headers come with Zig.
        .target = if (android == null) target else b.resolveTargetQuery(.{
            .cpu_arch = target.result.cpu.arch,
            .os_tag = .linux,
            .abi = .musl,
        }),
        .optimize = zvkpu.optimize.?,
    });
    zvkpu.addImport("webgpu", header.createModule());

    zvkpu.addObjectFile(release.path(if (is_msvc) "lib/wgpu_native.lib" else "lib/libwgpu_native.a"));
    // What the Rust library calls: an unwinder, and the system.
    if (!is_msvc) zvkpu.link_libcpp = true;
    switch (os) {
        .macos => if (canLink(b, target)) for ([_][]const u8{ "Metal", "QuartzCore", "Foundation", "CoreFoundation" }) |name|
            zvkpu.linkFramework(name, .{}),
        .windows => for ([_][]const u8{
            "ws2_32", "userenv", "ntdll", "d3dcompiler_47", "opengl32", "ole32", "oleaut32", "propsys",
        }) |name|
            zvkpu.linkSystemLibrary(name, .{}),
        else => {},
    }
    // ANativeWindow for surfaces, and the system log, from the directory of the NDK's libc.
    if (android) |sysroot| {
        zvkpu.addLibraryPath(.{ .cwd_relative = sysroot.lib });
        for ([_][]const u8{ "android", "log" }) |name| zvkpu.linkSystemLibrary(name, .{});
    }
}
