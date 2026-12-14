//! Scratch executable (`zig build run`): try the library here while it grows. It stays thin and headless.
//!
//! Good contents, in order
//! 1. Load Vulkan, list the adapters and print `Capabilities` for each. A small `vulkaninfo`.
//! 2. Create a device and print the limits you care about.
//! 3. Run the compute shader from `tests/headless_compute.zig` and print the result.
//!
//! Anything with a window belongs to the Aura3D examples, because zvkpu knows nothing about windows.
//!
//! In Aura3D (C++ 0.13)
//! - `apps/Bench` is Aura3D's first program to port once a frame draws: 100 to 8000 quads, a fixed schedule, and a JSON
//!   report with fps and `median_record_ms`. Matching its numbers is a clear finish line for the rewrite.

const std = @import("std");

const zvkpu = @import("zvkpu");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;

    var loader: zvkpu.Loader = try .init();
    defer loader.deinit();

    var instance: zvkpu.Instance = try .init(gpa, &loader, .{ .app_name = "zvkpu scratch" });
    defer instance.deinit();
    std.log.info("enabled: {any}", .{instance.enabled});

    // TODO(ArthurRL): replace with `Adapter` when it has code.
    const vki = instance.proxy();
    const devices = try vki.enumeratePhysicalDevicesAlloc(gpa);
    defer gpa.free(devices);
    for (devices) |device| {
        const properties = vki.getPhysicalDeviceProperties(device);
        const version: zvkpu.vk.Version = @bitCast(properties.api_version);
        std.log.info("{s}: Vulkan {d}.{d}.{d}", .{
            std.mem.sliceTo(&properties.device_name, 0), version.major, version.minor, version.patch,
        });
    }
}
