//! Scratch executable (`zig build run`): try the library here while it grows. It stays thin and headless.
//!
//! Good contents, in order
//! 1. Load Vulkan, list the adapters and print `Capabilities` for each. A small `vulkaninfo`.
//! 2. Create a device and print the limits you care about.
//! 3. Run a compute shader that writes through a GPU pointer, read it back and print the result.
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

    const adapters = try zvkpu.Adapter.enumerate(init.arena.allocator(), &instance);
    for (adapters) |*adapter| printAdapter(adapter);

    const adapter = try zvkpu.Adapter.pick(adapters, .{});
    var device: zvkpu.Device = try .init(gpa, adapter, .{});
    defer device.deinit();
    std.log.info("queue families: graphics {d}, compute {?d}, transfer {?d}", .{
        device.queues.graphics.family,
        if (device.queues.compute) |queue| queue.family else null,
        if (device.queues.transfer) |queue| queue.family else null,
    });
}

fn printAdapter(adapter: *const zvkpu.Adapter) void {
    const version = adapter.version();
    std.log.info("{s}: Vulkan {d}.{d}.{d}, {t}, {d} MiB, driver {s} {s}", .{
        adapter.name(),
        version.major,
        version.minor,
        version.patch,
        adapter.properties.core.device_type,
        adapter.localMemory() / (1024 * 1024),
        std.mem.sliceTo(&adapter.properties.v12.driver_name, 0),
        std.mem.sliceTo(&adapter.properties.v12.driver_info, 0),
    });
    if (adapter.missing) |missing| std.log.info("  not usable: no {s}", .{missing.name});
    inline for (comptime std.meta.fieldNames(zvkpu.Capabilities)) |field| {
        std.log.info("  {s}: {}", .{ field, @field(adapter.capabilities, field) });
    }
}
