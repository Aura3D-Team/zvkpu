const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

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
