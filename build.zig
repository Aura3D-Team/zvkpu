const std = @import("std");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const with_wgpu = b.option(bool, "wgpu", "Add WebGPU through wgpu-native (default: false)") orelse false;

    const options = b.addOptions();
    options.addOption(bool, "wgpu", with_wgpu);

    // Vulkan bindings: vulkan-zig generates `vk.zig` from the official registry (vk.xml)
    // shipped in Vulkan-Headers. No Vulkan SDK or C headers needed; libvulkan is loaded
    // at runtime (dlopen / LoadLibrary), so nothing links against the loader here.
    const vulkan = b.dependency("vulkan_zig", .{
        .registry = b.dependency("vulkan_headers", .{}).path("registry/vk.xml"),
    }).module("vulkan-zig");

    // The library module consumers import as `@import("zvkpu")`.
    const mod = b.addModule("zvkpu", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        // std.DynLib needs libc to open libvulkan on Linux. See src/Loader.zig.
        .link_libc = true,
        .imports = &.{
            .{ .name = "vulkan", .module = vulkan },
        },
    });
    mod.addOptions("build_options", options);
    if (with_wgpu) try addWgpu(b, mod, target, optimize);

    // Scratch executable for trying the library while it grows.
    const exe = b.addExecutable(.{
        .name = "zvkpu",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zvkpu", .module = mod },
                .{ .name = "vulkan", .module = vulkan },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run the scratch executable").dependOn(&run_cmd.step);

    // Unit tests of every file, through root.zig. They need no GPU.
    const unit_tests = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    // Tests that create a device and a swapchain. They need a Vulkan driver: lavapipe is enough.
    const gpu_tests = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/gpu.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zvkpu", .module = mod }},
        }),
    }));
    b.step("test", "Run the unit tests").dependOn(&unit_tests.step);
    b.step("test-gpu", "Run the tests that need a Vulkan driver").dependOn(&gpu_tests.step);
}

/// Links the official static library of wgpu-native, and translates its C header.
fn addWgpu(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.Optimize,
) !void {
    const os = target.result.os.tag;
    const is_msvc = target.result.abi == .msvc;
    const release = try b.dependencyLazy(b.fmt("wgpu_{t}_{t}{s}", .{
        os,
        target.result.cpu.arch,
        if (os != .windows) "" else if (is_msvc) "_msvc" else "_gnu",
    }), .{});

    const header = b.addTranslateC(.{
        .root_source_file = release.path("include/webgpu/wgpu.h"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("webgpu", header.createModule());

    mod.link_libc = true;
    mod.addObjectFile(release.path(if (is_msvc) "lib/wgpu_native.lib" else "lib/libwgpu_native.a"));
    // What the Rust library calls: an unwinder, and the system.
    switch (os) {
        .macos => for ([_][]const u8{ "Metal", "QuartzCore", "Foundation", "CoreFoundation" }) |name|
            mod.linkFramework(name, .{}),
        .windows => for ([_][]const u8{
            "ws2_32", "userenv", "ntdll", "d3dcompiler_47", "opengl32", "ole32", "oleaut32", "propsys",
        }) |name|
            mod.linkSystemLibrary(name, .{}),
        else => {},
    }
    if (!is_msvc) mod.link_libcpp = true;
}
