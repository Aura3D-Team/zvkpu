//! Scratch executable (`zig build run`): try the library here while it grows. It stays thin and headless.
//!
//! It lists the adapters, a small `vulkaninfo`, then runs one compute shader on the best of them: the shader writes
//! through a GPU pointer, and the CPU reads the result back. If this works, the whole headless path does.
//!
//! Anything with a window belongs to the Aura3D examples, because zvkpu knows nothing about windows.
//!
//! In Aura3D (C++ 0.13)
//! - `apps/Bench` is Aura3D's first program to port once a frame draws: 100 to 8000 quads, a fixed schedule, and a JSON
//!   report with fps and `median_record_ms`. Matching its numbers is a clear finish line for the rewrite.

const std = @import("std");

const zvkpu = @import("zvkpu");
const vk = zvkpu.vk;

const squares_spv align(4) = @embedFile("shaders/squares.spv").*;
const number_count = 1 << 20;

/// What `shaders/squares.comp` reads.
const Root = extern struct { numbers: vk.DeviceAddress, count: u32, padding: u32 = 0 };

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

    try computeSquares(gpa, init.io, &device);
}

fn computeSquares(gpa: std.mem.Allocator, io: std.Io, device: *const zvkpu.Device) !void {
    var queue: zvkpu.Queue = try .init(io, device, device.queues.graphics);
    defer queue.deinit();
    var heap: zvkpu.memory.Heap = .init(gpa, io, device, .{});
    defer heap.deinit();
    var pool: zvkpu.CommandPool = try .init(gpa, device, queue.family);
    defer pool.deinit();
    var profiler: zvkpu.Profiler = try .init(gpa, device, device.queues.graphics, .{ .frames = 1 });
    defer profiler.deinit();

    var layout: zvkpu.pipeline.Layout = try .init(device, .{ .push_size = @sizeOf(Root) });
    defer layout.deinit(device);
    var pipeline: zvkpu.pipeline.Compute = try .init(gpa, device, .{
        .shader = try .init(.{ .compute = true }, &squares_spv),
        .layout = &layout,
    });
    defer pipeline.deinit(device);
    zvkpu.debug.setName(device.proxy(), pipeline.handle, "squares", .{});

    const size = number_count * @sizeOf(u32);
    var numbers: zvkpu.memory.Buffer = try .init(&heap, .{ .size = size });
    defer numbers.deinit(&heap);
    var readback: zvkpu.memory.Buffer = try .init(&heap, .{ .size = size, .kind = .readback });
    defer readback.deinit(&heap);

    const cb = try pool.begin();
    const scope = profiler.begin(cb.cmd, "squares");
    pipeline.bind(cb.cmd);
    layout.push(cb.cmd, &Root{ .numbers = numbers.address, .count = number_count });
    pipeline.dispatch(cb.cmd, zvkpu.pipeline.Compute.groupsFor(.{ number_count, 1, 1 }, .{ 64, 1, 1 }));
    profiler.end(cb.cmd, scope);
    zvkpu.sync.barrier(cb.cmd, .compute, .transfer);
    cb.copyBuffer(&numbers, 0, &readback, 0, size);
    zvkpu.sync.barrier(cb.cmd, .transfer, .host);
    try cb.end();
    try queue.wait(try queue.submit(.{ .commands = &.{cb.cmd.handle} }));

    for (readback.slice(u32), 0..) |number, i| {
        const expected = @as(u32, @intCast(i)) *% @as(u32, @intCast(i));
        if (number != expected) {
            std.log.err("square {d} is {d} instead of {d}", .{ i, number, expected });
            return error.WrongResult;
        }
    }
    for (try profiler.beginFrame(0)) |result|
        std.log.info("{d} {s}, all correct, {d} us on the GPU", .{ number_count, result.name, result.duration_ns / 1000 });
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
