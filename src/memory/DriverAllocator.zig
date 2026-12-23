//! Counts the CPU memory the Vulkan driver allocates for itself: small, but invisible to anything that wraps the app's
//! allocators, because the driver calls malloc. Give `callbacks` to `Instance.Options.allocation_callbacks` and
//! `Device.Options.allocation_callbacks`:
//!
//! ```zig
//! var driver: zvkpu.memory.DriverAllocator = .init(std.heap.c_allocator);
//! var instance: zvkpu.Instance = try .init(gpa, &loader, .{ .allocation_callbacks = driver.callbacks() });
//! ```
//!
//! It counts what the driver allocates for the instance and the device. Objects zvkpu creates pass no callbacks, so the
//! driver's memory for each of them is its own business, as Vulkan allows.
//!
//! Watch out
//! - It must outlive the instance and stay where it is: the driver keeps the callbacks' pointer.
//! - The driver calls it from any thread, so `child` must be thread-safe: `std.heap.c_allocator` is.

const DriverAllocator = @This();

const std = @import("std");
const vk = @import("vulkan");
const TrackingAllocator = @import("../TrackingAllocator.zig");

child: std.mem.Allocator,
counters: TrackingAllocator.Counters,
/// Memory the driver allocated itself and only told us about, such as executable code.
internal_bytes: std.atomic.Value(u64),
/// Points back to this struct.
vk_callbacks: vk.AllocationCallbacks,

/// Vulkan's free gets only the pointer, so the size and the alignment travel in front of every block.
const Header = struct {
    /// What the driver asked for.
    size: usize,
    /// From the start of the child's block to the driver's memory.
    offset: u32,
    alignment: std.mem.Alignment,
};

/// Call `callbacks` only once the result is where it stays.
pub fn init(child: std.mem.Allocator) DriverAllocator {
    return .{
        .child = child,
        .counters = .{},
        .internal_bytes = .init(0),
        .vk_callbacks = undefined,
    };
}

/// What to give Vulkan. Valid while this struct lives and stays where it is.
pub fn callbacks(self: *DriverAllocator) *const vk.AllocationCallbacks {
    self.vk_callbacks = .{
        .p_user_data = self,
        .pfn_allocation = onAllocation,
        .pfn_reallocation = onReallocation,
        .pfn_free = onFree,
        .pfn_internal_allocation = onInternalAllocation,
        .pfn_internal_free = onInternalFree,
    };
    return &self.vk_callbacks;
}

/// What the driver allocated on the CPU so far. From any thread.
pub fn snapshot(self: *const DriverAllocator) TrackingAllocator.Snapshot {
    return self.counters.snapshot();
}

fn allocate(self: *DriverAllocator, size: usize, requested: usize) ?[*]u8 {
    // Vulkan's alignment is a power of two. The header needs its own.
    const alignment: std.mem.Alignment = .fromByteUnits(@max(requested, @alignOf(Header)));
    const offset = alignment.forward(@sizeOf(Header));
    const total = std.math.add(usize, size, offset) catch return null;
    const base = self.child.rawAlloc(total, alignment, @returnAddress()) orelse return null;
    const memory = base + offset;
    headerOf(memory).* = .{ .size = size, .offset = @intCast(offset), .alignment = alignment };
    self.counters.recordAllocation(size);
    return memory;
}

fn release(self: *DriverAllocator, memory: [*]u8) void {
    const header = headerOf(memory).*;
    const base = memory - header.offset;
    self.child.rawFree(base[0 .. header.offset + header.size], header.alignment, @returnAddress());
    self.counters.recordFree(header.size);
}

fn headerOf(memory: [*]u8) *align(1) Header {
    return @ptrCast(memory - @sizeOf(Header));
}

fn fromUserData(user_data: ?*anyopaque) *DriverAllocator {
    return @ptrCast(@alignCast(user_data.?));
}

fn onAllocation(
    user_data: ?*anyopaque,
    size: usize,
    alignment: usize,
    _: vk.SystemAllocationScope,
) callconv(vk.vulkan_call_conv) ?*anyopaque {
    if (size == 0) return null;
    return fromUserData(user_data).allocate(size, alignment);
}

fn onReallocation(
    user_data: ?*anyopaque,
    original: ?*anyopaque,
    size: usize,
    alignment: usize,
    scope: vk.SystemAllocationScope,
) callconv(vk.vulkan_call_conv) ?*anyopaque {
    const self = fromUserData(user_data);
    const old: [*]u8 = @ptrCast(original orelse return onAllocation(user_data, size, alignment, scope));
    if (size == 0) {
        self.release(old);
        return null;
    }
    // On failure Vulkan expects the original to stay valid.
    const new = self.allocate(size, alignment) orelse return null;
    const kept = @min(size, headerOf(old).size);
    @memcpy(new[0..kept], old[0..kept]);
    self.release(old);
    return new;
}

fn onFree(user_data: ?*anyopaque, memory: ?*anyopaque) callconv(vk.vulkan_call_conv) void {
    fromUserData(user_data).release(@ptrCast(memory orelse return));
}

fn onInternalAllocation(
    user_data: ?*anyopaque,
    size: usize,
    _: vk.InternalAllocationType,
    _: vk.SystemAllocationScope,
) callconv(vk.vulkan_call_conv) void {
    _ = fromUserData(user_data).internal_bytes.fetchAdd(size, .monotonic);
}

fn onInternalFree(
    user_data: ?*anyopaque,
    size: usize,
    _: vk.InternalAllocationType,
    _: vk.SystemAllocationScope,
) callconv(vk.vulkan_call_conv) void {
    _ = fromUserData(user_data).internal_bytes.fetchSub(size, .monotonic);
}
