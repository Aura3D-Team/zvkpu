//! Memory for command buffers: one pool per thread and per frame in flight, reset as a whole.
//!
//! A frame slot holds a pool and the timeline value of its latest submission. At the start of the frame, `reset(queue,
//! value)` waits for that value and makes every buffer recordable again. Buffers are kept, so steady frames allocate
//! nothing.
//!
//! A pool and its buffers belong to one thread at a time, and to one queue family.

const CommandPool = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const Queue = @import("Queue.zig");
const CommandBuffer = @import("CommandBuffer.zig");
const sync = @import("sync.zig");

handle: vk.CommandPool,
device: vk.DeviceProxy,
/// Given to every command buffer, for the layouts of its barriers, copies and passes.
layouts: sync.Layouts,
/// Every buffer allocated so far.
buffers: std.ArrayList(vk.CommandBuffer),
/// How many of `buffers` were handed out since the last reset.
used: usize,
allocator: std.mem.Allocator,

pub const Error = std.mem.Allocator.Error ||
    vk.DeviceWrapper.AllocateCommandBuffersError ||
    vk.DeviceWrapper.BeginCommandBufferError;

pub const ResetError = Queue.WaitError || vk.DeviceWrapper.ResetCommandPoolError;

/// A pool for the queues of `family`, such as `queue.family`. The device must outlive it. The caller calls `deinit`.
pub fn init(
    allocator: std.mem.Allocator,
    device: *const Device,
    family: u32,
) vk.DeviceWrapper.CreateCommandPoolError!CommandPool {
    const vkd = device.proxy();
    return .{
        // Transient: its buffers are recorded once and reset soon, which drivers allocate differently.
        .handle = try vkd.createCommandPool(&.{ .flags = .{ .transient = true }, .queue_family_index = family }, null),
        .device = vkd,
        .layouts = .of(device.capabilities),
        .buffers = .empty,
        .used = 0,
        .allocator = allocator,
    };
}

/// Frees the pool and every buffer from it. The GPU must be done with them.
pub fn deinit(self: *CommandPool) void {
    self.device.destroyCommandPool(self.handle, null);
    self.buffers.deinit(self.allocator);
    self.* = undefined;
}

/// A command buffer, begun for one submission. Record into it, `end` it, and submit it before the next reset.
pub fn begin(self: *CommandPool) Error!CommandBuffer {
    if (self.used == self.buffers.items.len) {
        try self.buffers.ensureUnusedCapacity(self.allocator, 1);
        var made: vk.CommandBuffer = undefined;
        try self.device.allocateCommandBuffers(&.{
            .command_pool = self.handle,
            .level = .primary,
            .command_buffer_count = 1,
        }, @ptrCast(&made));
        self.buffers.appendAssumeCapacity(made);
    }
    const handle = self.buffers.items[self.used];
    try self.device.beginCommandBuffer(handle, &.{ .flags = .{ .one_time_submit = true } });
    self.used += 1;
    return .{ .cmd = .init(handle, self.device.wrapper), .layouts = self.layouts };
}

/// Waits until `queue` reaches `value`, the latest submission that used this pool's buffers, then makes them all
/// recordable again. Buffers handed out earlier must not be used afterwards.
pub fn reset(self: *CommandPool, queue: *Queue, value: u64) ResetError!void {
    try queue.wait(value);
    try self.device.resetCommandPool(self.handle, .{});
    self.used = 0;
}
