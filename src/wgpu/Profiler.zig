//! GPU time per pass: what `zvkpu.Profiler` is for Vulkan, with the same results. WebGPU writes timestamps only where
//! a pass begins and ends, so scopes do not nest.

const Profiler = @This();

const std = @import("std");
const core = @import("core.zig");
const c = core.c;
const Device = @import("Device.zig");
const vulkan = @import("../Profiler.zig");

pub const Options = vulkan.Options;
pub const Result = vulkan.Result;

device: *Device,
queries: c.WGPUQuerySet,
/// On the GPU. Copied to the slot's `readbacks`.
resolved: c.WGPUBuffer,
slots: []Slot,
slot: u32,
max_scopes: u32,
/// `max_scopes` for each slot, one slot after the other.
names: [][]const u8,
/// Memory for what `beginFrame` returns.
results: []Result,
allocator: std.mem.Allocator,

const Slot = struct { readback: c.WGPUBuffer, mapping: Device.Mapping, used: u32 };

/// Needs `WGPUFeatureName_TimestampQuery`. Not on the web, since `beginFrame` waits. `device` must outlive the profiler.
/// The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, device: *Device, options: Options) core.Error!Profiler {
    const size = options.max_scopes * @sizeOf([2]u64);
    var self: Profiler = .{
        .device = device,
        .queries = null,
        .resolved = null,
        .slots = &.{},
        .slot = 0,
        .max_scopes = options.max_scopes,
        .names = &.{},
        .results = &.{},
        .allocator = allocator,
    };
    errdefer self.deinit();
    self.names = try allocator.alloc([]const u8, options.frames * options.max_scopes);
    self.results = try allocator.alloc(Result, options.max_scopes);
    self.slots = try allocator.alloc(Slot, options.frames);
    @memset(self.slots, .{ .readback = null, .mapping = .{}, .used = 0 });
    self.queries = try device.create("QuerySet", &.{
        .type = c.WGPUQueryType_Timestamp,
        .count = 2 * options.max_scopes,
    });
    self.resolved = try device.create("Buffer", &.{
        .size = size,
        .usage = c.WGPUBufferUsage_QueryResolve | c.WGPUBufferUsage_CopySrc,
    });
    for (self.slots) |*slot| slot.readback = try device.create("Buffer", &.{
        .size = size,
        .usage = c.WGPUBufferUsage_MapRead | c.WGPUBufferUsage_CopyDst,
    });
    return self;
}

pub fn deinit(self: *Profiler) void {
    for (self.slots) |slot| core.release(slot.readback);
    core.release(self.resolved);
    core.release(self.queries);
    self.allocator.free(self.slots);
    self.allocator.free(self.results);
    self.allocator.free(self.names);
    self.* = undefined;
}

/// Starts frame slot `slot`, and returns what it measured the last time. The GPU must be done with that frame. The
/// result is valid until the next call.
pub fn beginFrame(self: *Profiler, slot: u32) error{ DeviceLost, Rejected }![]const Result {
    self.slot = slot;
    const count = self.slots[slot].used;
    if (count == 0) return &.{};
    self.slots[slot].used = 0;

    const readback = &self.slots[slot];
    const bytes = try self.device.map(readback.readback, count * @sizeOf([2]u64), &readback.mapping);
    defer Device.unmap(readback.readback, &readback.mapping);
    const ticks: []const [2]u64 = @alignCast(std.mem.bytesAsSlice([2]u64, bytes));
    var first = ticks[0][0];
    for (ticks) |pair| first = @min(first, pair[0]);
    const names = self.names[slot * self.max_scopes ..][0..count];
    for (ticks, names, self.results[0..count]) |pair, name, *result| result.* = .{
        .name = name,
        .depth = 0,
        .start_ns = self.nanoseconds(pair[0] - first),
        .duration_ns = self.nanoseconds(pair[1] -| pair[0]),
    };
    return self.results[0..count];
}

/// For the descriptor of the next pass. Null when the frame has no room left. `name` must live until the results are
/// read, so use string literals.
pub fn pass(self: *Profiler, name: []const u8) ?c.WGPUPassTimestampWrites {
    const used = &self.slots[self.slot].used;
    if (used.* == self.max_scopes) return null;
    defer used.* += 1;
    self.names[self.slot * self.max_scopes + used.*] = name;
    return .{
        .querySet = self.queries,
        .beginningOfPassWriteIndex = 2 * used.*,
        .endOfPassWriteIndex = 2 * used.* + 1,
    };
}

/// Records the copy of the frame's results, after its last pass.
pub fn resolve(self: *Profiler, encoder: c.WGPUCommandEncoder) void {
    const slot = self.slots[self.slot];
    if (slot.used == 0) return;
    c.wgpuCommandEncoderResolveQuerySet(encoder, self.queries, 0, 2 * slot.used, self.resolved, 0);
    const size = slot.used * @sizeOf([2]u64);
    c.wgpuCommandEncoderCopyBufferToBuffer(encoder, self.resolved, 0, slot.readback, 0, size);
}

fn nanoseconds(self: *const Profiler, ticks: u64) u64 {
    const period: f64 = c.wgpuQueueGetTimestampPeriod(self.device.queue);
    return @intFromFloat(@as(f64, @floatFromInt(ticks)) * period);
}
