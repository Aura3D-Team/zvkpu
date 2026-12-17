//! Tests on a real driver, with a headless surface (VK_EXT_headless_surface) instead of a window. Lavapipe, Mesa's CPU
//! driver, is enough: `zig build test-gpu`. Without a driver that has the extension, the tests are skipped.

const std = @import("std");
const zvkpu = @import("zvkpu");
const vk = zvkpu.vk;

const testing = std.testing;

/// Everything up to a device that presents to a headless surface.
const Context = struct {
    loader: zvkpu.Loader,
    instance: zvkpu.Instance,
    surface: vk.SurfaceKHR,
    device: zvkpu.Device,
    queue: zvkpu.Queue,

    /// In place, because the queue and the proxies point into it.
    fn init(self: *Context) !void {
        self.loader = zvkpu.Loader.init() catch return error.SkipZigTest;
        errdefer self.loader.deinit();

        self.instance = zvkpu.Instance.init(testing.allocator, &self.loader, .{
            .required_extensions = &.{
                vk.instance_extensions.khr_surface.name,
                vk.instance_extensions.ext_headless_surface.name,
            },
        }) catch |err| switch (err) {
            error.ExtensionNotPresent => return error.SkipZigTest,
            else => return err,
        };
        errdefer self.instance.deinit();

        const vki = self.instance.proxy();
        self.surface = try vki.createHeadlessSurfaceEXT(&.{}, null);
        errdefer vki.destroySurfaceKHR(self.surface, null);

        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const adapters = try zvkpu.Adapter.enumerate(arena.allocator(), &self.instance);
        const adapter = zvkpu.Adapter.pick(adapters, .{ .surface = self.surface, .preference = .any }) catch
            return error.SkipZigTest;

        self.device = try .init(testing.allocator, adapter, .{ .surface = self.surface });
        errdefer self.device.deinit();
        self.queue = try .init(testing.io, &self.device, self.device.queues.graphics);
    }

    fn deinit(self: *Context) void {
        self.queue.deinit();
        self.device.deinit();
        self.instance.proxy().destroySurfaceKHR(self.surface, null);
        self.instance.deinit();
        self.loader.deinit();
    }
};

/// Two frames in flight: a command pool and the timeline value of its latest submission each.
const Frames = struct {
    pools: [2]zvkpu.CommandPool,
    values: [2]u64 = .{ 0, 0 },
    count: u64 = 0,

    fn init(device: *const zvkpu.Device, family: u32) !Frames {
        var first: zvkpu.CommandPool = try .init(testing.allocator, device, family);
        errdefer first.deinit();
        return .{ .pools = .{ first, try .init(testing.allocator, device, family) } };
    }

    /// Waits for both slots first: a pool may not go while its commands run.
    fn deinit(self: *Frames, queue: *zvkpu.Queue) void {
        for (&self.pools, self.values) |*pool, value| {
            queue.wait(value) catch {};
            pool.deinit();
        }
    }

    /// Draws one frame that clears the image. False when there was nothing to draw.
    fn draw(self: *Frames, queue: *zvkpu.Queue, swapchain: *zvkpu.Swapchain) !bool {
        const slot = self.count % 2;
        const pool = &self.pools[slot];
        try pool.reset(queue, self.values[slot]);

        const frame = try swapchain.acquire() orelse return false;
        const cb = try pool.begin();
        zvkpu.sync.transition(cb.cmd, &.{
            .{ .image = frame.image, .from = .present, .to = .color_attachment, .discard = true },
        });
        cb.beginRendering(.{
            .extent = swapchain.extent,
            .colors = &.{.{ .view = frame.view, .load = .{ .clear = .{ .color = .{
                .float_32 = .{ 0.1, 0.2, 0.3, 1 },
            } } } }},
        });
        cb.endRendering();
        zvkpu.sync.transition(cb.cmd, &.{.{ .image = frame.image, .from = .color_attachment, .to = .present }});
        try cb.end();

        self.values[slot] = try queue.submit(.{
            .commands = &.{cb.cmd.handle},
            .wait_for = &.{frame.acquired},
            .signal = &.{frame.rendered},
        });
        try swapchain.present(frame);
        self.count += 1;
        return true;
    }
};

test "frames survive resizes, minimizing and a replaced surface" {
    var context: Context = undefined;
    try context.init();
    defer context.deinit();

    var swapchain: zvkpu.Swapchain = try .init(testing.allocator, &context.device, &context.queue, context.surface, .{
        .extent = .{ .width = 64, .height = 48 },
    });
    defer swapchain.deinit();
    var frames: Frames = try .init(&context.device, context.queue.family);
    defer frames.deinit(&context.queue);

    for (0..8) |_| try testing.expect(try frames.draw(&context.queue, &swapchain));
    try testing.expectEqual(vk.Extent2D{ .width = 64, .height = 48 }, swapchain.extent);

    // Resizing every frame keeps every frame drawn, and old swapchains are freed as their presents finish.
    for (0..8) |i| {
        swapchain.resize(.{ .width = 32 + @as(u32, @intCast(i)), .height = 40 });
        try testing.expect(try frames.draw(&context.queue, &swapchain));
        try testing.expectEqual(32 + @as(u32, @intCast(i)), swapchain.extent.width);
    }
    try context.queue.waitIdle();
    for (0..4) |_| try testing.expect(try frames.draw(&context.queue, &swapchain));
    try testing.expect(swapchain.retired.items.len <= 1);

    // A minimized window draws nothing, and the same size again costs no rebuild.
    swapchain.resize(.{ .width = 0, .height = 0 });
    try testing.expect(!try frames.draw(&context.queue, &swapchain));
    swapchain.resize(.{ .width = 50, .height = 50 });
    try testing.expect(try frames.draw(&context.queue, &swapchain));
    const handle = swapchain.current.handle;
    swapchain.resize(.{ .width = 50, .height = 50 });
    try testing.expect(try frames.draw(&context.queue, &swapchain));
    try testing.expectEqual(handle, swapchain.current.handle);

    // A new surface, as after error.SurfaceLostKHR.
    const vki = context.instance.proxy();
    const surface = try vki.createHeadlessSurfaceEXT(&.{}, null);
    try swapchain.replaceSurface(surface);
    vki.destroySurfaceKHR(context.surface, null);
    context.surface = surface;
    for (0..4) |_| try testing.expect(try frames.draw(&context.queue, &swapchain));
}

test "bindless tables hand out and reuse indices" {
    var context: Context = undefined;
    try context.init();
    defer context.deinit();

    var heap: zvkpu.memory.Heap = .init(testing.allocator, testing.io, &context.device, .{});
    defer heap.deinit();
    var image: zvkpu.memory.Image = try .init(&heap, .{
        .format = .r8g8b8a8_unorm,
        .width = 4,
        .height = 4,
        .usage = .{ .sampled = true, .transfer_dst = true },
    });
    defer image.deinit(&heap);

    var tables: zvkpu.descriptor.Heap = try .init(testing.allocator, &context.device, .{ .textures = 2 });
    defer tables.deinit();
    var layout: zvkpu.pipeline.Layout = try .init(&context.device, .{ .set_layouts = &.{tables.set_layout} });
    defer layout.deinit(&context.device);

    try testing.expectEqual(0, try tables.addTexture(image.view));
    try testing.expectEqual(1, try tables.addTexture(image.view));
    try testing.expectError(error.TableFull, tables.addTexture(image.view));
    tables.remove(.textures, 0);
    try testing.expectEqual(0, try tables.addTexture(image.view));

    // Upload texels, bind the tables, and make the image readable by shaders.
    var upload: zvkpu.memory.Buffer = try .init(&heap, .{ .size = 4 * 4 * 4, .kind = .upload });
    defer upload.deinit(&heap);
    @memset(upload.mapped.?, 0xff);

    var pool: zvkpu.CommandPool = try .init(testing.allocator, &context.device, context.queue.family);
    defer pool.deinit();
    const cb = try pool.begin();
    tables.bind(cb.cmd, &layout);
    zvkpu.sync.transition(cb.cmd, &.{image.barrier(.undefined, .transfer_dst)});
    cb.copyBufferToImage(&upload, 0, &image, 0);
    zvkpu.sync.transition(cb.cmd, &.{image.barrier(.transfer_dst, .sampled)});
    try cb.end();
    try context.queue.wait(try context.queue.submit(.{ .commands = &.{cb.cmd.handle} }));
}

test "a buffer filled and copied on the GPU reads back" {
    var context: Context = undefined;
    try context.init();
    defer context.deinit();

    var heap: zvkpu.memory.Heap = .init(testing.allocator, testing.io, &context.device, .{});
    defer heap.deinit();
    var source: zvkpu.memory.Buffer = try .init(&heap, .{ .size = 256 });
    defer source.deinit(&heap);
    var readback: zvkpu.memory.Buffer = try .init(&heap, .{ .size = 256, .kind = .readback });
    defer readback.deinit(&heap);

    var pool: zvkpu.CommandPool = try .init(testing.allocator, &context.device, context.queue.family);
    defer pool.deinit();
    for (0..3) |round| {
        // Every round reuses the same command buffer after the reset.
        const value: u32 = 0x1234_0000 + @as(u32, @intCast(round));
        const cb = try pool.begin();
        cb.fill(&source, value);
        zvkpu.sync.barrier(cb.cmd, .transfer, .transfer);
        cb.copyBuffer(&source, 0, &readback, 0, 256);
        zvkpu.sync.barrier(cb.cmd, .transfer, .host);
        try cb.end();
        const done = try context.queue.submit(.{ .commands = &.{cb.cmd.handle} });
        try pool.reset(&context.queue, done);
        try testing.expectEqual(1, pool.buffers.items.len);
        for (readback.slice(u32)) |word| try testing.expectEqual(value, word);
    }
}

test "a bottom level acceleration structure builds" {
    var context: Context = undefined;
    try context.init();
    defer context.deinit();
    if (!context.device.capabilities.acceleration_structure) return error.SkipZigTest;

    var heap: zvkpu.memory.Heap = .init(testing.allocator, testing.io, &context.device, .{});
    defer heap.deinit();
    var mesh: zvkpu.memory.Buffer = try .init(&heap, .{ .size = 256, .kind = .upload });
    defer mesh.deinit(&heap);
    const positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 };
    @memcpy(mesh.slice(f32)[0..9], &positions);
    @memcpy(mesh.slice(u32)[16..19], &[_]u32{ 0, 1, 2 });

    const AccelerationStructure = zvkpu.rt.AccelerationStructure;
    const geometry = AccelerationStructure.triangles(mesh.address, 3, 12, mesh.address + 64);
    const what: AccelerationStructure.Build = .{ .kind = .bottom, .geometries = &.{geometry}, .counts = &.{1} };
    const sizes = AccelerationStructure.sizes(&context.device, what);
    var blas: AccelerationStructure = try .init(&heap, .bottom, sizes.acceleration_structure_size);
    defer blas.deinit(&heap);
    var scratch = try AccelerationStructure.scratch(&heap, sizes.build_scratch_size);
    defer scratch.deinit(&heap);

    var pool: zvkpu.CommandPool = try .init(testing.allocator, &context.device, context.queue.family);
    defer pool.deinit();
    const cb = try pool.begin();
    blas.build(cb.cmd, what, scratch.address);
    zvkpu.sync.barrier(cb.cmd, .acceleration_structure_build, .acceleration_structure_build);
    try cb.end();
    try context.queue.wait(try context.queue.submit(.{ .commands = &.{cb.cmd.handle} }));
    try testing.expect(blas.address != 0);
}
