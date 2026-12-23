//! Benchmark mode without a window: draws frames to a headless surface (VK_EXT_headless_surface, which lavapipe has)
//! and writes the `Metrics` report, so CI can keep one per run and watch the numbers move.
//!
//!     zig build bench -- --frames 600 --report metrics.json
//!
//! Each frame clears a 1280x720 image, as the frame loop of a real app would before it draws: the numbers are the cost
//! of zvkpu's own path (acquire, record, submit, present), not of a scene. Exits with 1 when the verdict fails.

const std = @import("std");
const zvkpu = @import("zvkpu");
const vk = zvkpu.vk;

const Phase = enum { acquire, record, submit, present };
const Timer = zvkpu.PhaseTimer(Phase);

const Args = struct {
    frames: u64 = 600,
    warmup: u32 = 60,
    report: ?[]const u8 = null,
    width: u32 = 1280,
    height: u32 = 720,

    fn parse(args: []const [:0]const u8) !Args {
        var self: Args = .{};
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const name = args[i];
            if (i + 1 >= args.len) return usage(name);
            const value = args[i + 1];
            i += 1;
            if (std.mem.eql(u8, name, "--frames")) {
                self.frames = try std.fmt.parseInt(u64, value, 10);
            } else if (std.mem.eql(u8, name, "--warmup")) {
                self.warmup = try std.fmt.parseInt(u32, value, 10);
            } else if (std.mem.eql(u8, name, "--report")) {
                self.report = value;
            } else if (std.mem.eql(u8, name, "--width")) {
                self.width = try std.fmt.parseInt(u32, value, 10);
            } else if (std.mem.eql(u8, name, "--height")) {
                self.height = try std.fmt.parseInt(u32, value, 10);
            } else return usage(name);
        }
        return self;
    }

    fn usage(name: []const u8) error{InvalidArgument} {
        std.log.err("unknown or incomplete argument {s}: use --frames N, --warmup N, --report FILE, --width N, --height N", .{name});
        return error.InvalidArgument;
    }
};

pub fn main(init: std.process.Init) !u8 {
    const args: Args = try .parse(try init.minimal.args.toSlice(init.arena.allocator()));
    const io = init.io;
    // Counted, so the report can tell a leak from a steady frame.
    var tracking: zvkpu.TrackingAllocator = .init(init.gpa, "bench");
    defer _ = tracking.deinit();
    const gpa = tracking.allocator();
    var driver: zvkpu.memory.DriverAllocator = .init(std.heap.c_allocator);

    var loader: zvkpu.Loader = try .init();
    defer loader.deinit();
    var instance: zvkpu.Instance = try .init(gpa, &loader, .{
        .app_name = "zvkpu bench",
        .required_extensions = &zvkpu.surface.headless_extensions,
        .allocation_callbacks = driver.callbacks(),
    });
    defer instance.deinit();
    const vki = instance.proxy();
    const surface = try zvkpu.surface.createHeadless(&instance);
    defer vki.destroySurfaceKHR(surface, null);

    const adapters = try zvkpu.Adapter.enumerate(init.arena.allocator(), &instance);
    const adapter = try zvkpu.Adapter.pick(adapters, .{ .surface = surface });
    var device: zvkpu.Device = try .init(gpa, adapter, .{ .surface = surface, .allocation_callbacks = driver.callbacks() });
    defer device.deinit();
    var queue: zvkpu.Queue = try .init(io, &device, device.queues.graphics);
    defer queue.deinit();
    var heap: zvkpu.memory.Heap = .init(gpa, io, &device, .{});
    defer heap.deinit();
    var swapchain: zvkpu.Swapchain = try .init(gpa, &device, &queue, surface, .{
        .extent = .{ .width = args.width, .height = args.height },
    });
    defer swapchain.deinit();
    var profiler: zvkpu.Profiler = try .init(gpa, &device, device.queues.graphics, .{ .frames = 2 });
    defer profiler.deinit();

    var pools: [2]zvkpu.CommandPool = undefined;
    for (&pools, 0..) |*pool, i| {
        errdefer for (pools[0..i]) |*made| made.deinit();
        pool.* = try .init(gpa, &device, queue.family);
    }
    var values: [2]u64 = .{ 0, 0 };
    defer for (&pools, values) |*pool, value| {
        queue.wait(value) catch {};
        pool.deinit();
    };

    var metrics: zvkpu.Metrics = try .init(gpa, .{
        .phases = &Timer.phase_names,
        .label = "zvkpu headless clear",
        .warmup_frames = args.warmup,
        .frames = args.frames,
    });
    defer metrics.deinit();
    var timer: Timer = .init(io);

    var drawn: u64 = 0;
    while (!metrics.isDone()) : (drawn += 1) {
        const slot: u32 = @intCast(drawn % 2);
        try pools[slot].reset(&queue, values[slot]);
        // The slot's previous frame is finished: its GPU time is ready.
        var gpu_ns: ?u64 = null;
        for (try profiler.beginFrame(slot)) |result| {
            if (result.depth == 0) gpu_ns = (gpu_ns orelse 0) + result.duration_ns;
        }

        var scope = timer.begin(.acquire);
        const frame = try swapchain.acquire() orelse return error.SurfaceUnavailable;
        timer.end(scope);

        scope = timer.begin(.record);
        const cb = try pools[slot].begin();
        const gpu_scope = profiler.begin(cb.cmd, "frame");
        cb.transition(&.{.{ .image = frame.image, .from = .present, .to = .color_attachment, .discard = true }});
        const shade: f32 = @floatFromInt(drawn % 256);
        cb.beginRendering(.{
            .extent = swapchain.extent,
            .colors = &.{.{ .view = frame.view, .load = .{ .clear = .{ .color = .{
                .float_32 = .{ shade / 255, 0.2, 0.3, 1 },
            } } } }},
        });
        cb.endRendering();
        cb.transition(&.{.{ .image = frame.image, .from = .color_attachment, .to = .present }});
        profiler.end(cb.cmd, gpu_scope);
        try cb.end();
        timer.end(scope);

        scope = timer.begin(.submit);
        values[slot] = try queue.submit(.{
            .commands = &.{cb.cmd.handle},
            .wait_for = &.{frame.acquired},
            .signal = &.{frame.rendered},
        });
        timer.end(scope);

        scope = timer.begin(.present);
        try swapchain.present(frame);
        timer.end(scope);

        const timed = timer.endFrame();
        const counted = tracking.snapshot();
        metrics.add(.{
            .ns = timed.ns,
            .phase_ns = &timed.phase_ns,
            .gpu_ns = gpu_ns,
            .live_bytes = counted.live_bytes,
            .allocations = counted.allocations,
        });
    }
    try queue.waitIdle();

    const extra: zvkpu.Metrics.Extra = .{
        .backend = "vulkan",
        .cpu = &.{.{ .tag = "bench", .snapshot = tracking.snapshot() }},
        .gpu_heap = heap.stats(),
        .gpu_budget = heap.budget(deviceLocalHeap(&device)),
        .driver = driver.snapshot(),
        .gpu_dropped = profiler.dropped,
    };
    var buffer: [4096]u8 = undefined;
    if (args.report) |path| {
        const file = try std.Io.Dir.cwd().createFile(io, path, .{});
        defer file.close(io);
        var writer = file.writer(io, &buffer);
        try metrics.writeReport(&writer.interface, gpa, extra);
        try writer.interface.flush();
        std.log.info("report written to {s}", .{path});
    } else {
        var writer = std.Io.File.stdout().writer(io, &buffer);
        try metrics.writeReport(&writer.interface, gpa, extra);
        try writer.interface.writeByte('\n');
        try writer.interface.flush();
    }
    const passes = metrics.passes();
    std.log.info("{d} frames on {s}: {s}", .{ drawn, std.mem.sliceTo(&device.properties.core.device_name, 0), if (passes) "pass" else "fail" });
    return if (passes) 0 else 1;
}

/// The first heap the GPU calls its own: where a budget matters.
fn deviceLocalHeap(device: *const zvkpu.Device) u32 {
    for (device.memory.memory_heaps[0..device.memory.memory_heap_count], 0..) |memory_heap, i| {
        if (memory_heap.flags.device_local) return @intCast(i);
    }
    return 0;
}
