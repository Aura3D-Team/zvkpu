//! Ordinary descriptor sets, for shaders that name each resource with a binding of its own. Another pool is added when
//! the last has run out. One thread at a time.

const Pools = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");

list: std.ArrayList(vk.DescriptorPool),
/// Whether sets may hold acceleration structures.
has_acceleration_structures: bool,
device: vk.DeviceProxy,
allocator: std.mem.Allocator,

/// Of each pool.
const max_sets = 256;
const sizes = [_]vk.DescriptorPoolSize{
    .{ .type = .uniform_buffer, .descriptor_count = 512 },
    .{ .type = .uniform_buffer_dynamic, .descriptor_count = 256 },
    .{ .type = .storage_buffer, .descriptor_count = 512 },
    .{ .type = .storage_buffer_dynamic, .descriptor_count = 256 },
    .{ .type = .sampled_image, .descriptor_count = 1024 },
    .{ .type = .storage_image, .descriptor_count = 256 },
    .{ .type = .sampler, .descriptor_count = 512 },
    .{ .type = .acceleration_structure_khr, .descriptor_count = 32 },
};

/// A set, and the pool to give it back to.
pub const Set = struct { handle: vk.DescriptorSet, pool: vk.DescriptorPool };

pub const Error = std.mem.Allocator.Error ||
    vk.DeviceWrapper.CreateDescriptorPoolError ||
    vk.DeviceWrapper.AllocateDescriptorSetsError;

pub fn init(allocator: std.mem.Allocator, device: *const Device) Pools {
    return .{
        .list = .empty,
        .has_acceleration_structures = device.capabilities.acceleration_structure,
        .device = device.proxy(),
        .allocator = allocator,
    };
}

/// Frees every set. The GPU must be done with them.
pub fn deinit(self: *Pools) void {
    for (self.list.items) |pool| self.device.destroyDescriptorPool(pool, null);
    self.list.deinit(self.allocator);
    self.* = undefined;
}

/// A set with nothing in it yet. `error.OutOfPoolMemory` when even an empty pool is too small for the layout.
pub fn allocate(self: *Pools, layout: vk.DescriptorSetLayout) Error!Set {
    // The newest pool most likely has room.
    var i = self.list.items.len;
    while (i > 0) {
        i -= 1;
        return self.allocateFrom(self.list.items[i], layout) catch |err| switch (err) {
            error.OutOfPoolMemory, error.FragmentedPool => continue,
            else => return err,
        };
    }
    try self.list.ensureUnusedCapacity(self.allocator, 1);
    const pool = try self.device.createDescriptorPool(&.{
        .flags = .{ .free_descriptor_set = true },
        .max_sets = max_sets,
        .pool_size_count = if (self.has_acceleration_structures) sizes.len else sizes.len - 1,
        .p_pool_sizes = &sizes,
    }, null);
    self.list.appendAssumeCapacity(pool);
    return self.allocateFrom(pool, layout);
}

/// The GPU must be done with it.
pub fn free(self: *Pools, set: Set) void {
    // It cannot fail: https://docs.vulkan.org/refpages/latest/refpages/source/vkFreeDescriptorSets.html
    self.device.freeDescriptorSets(set.pool, &.{set.handle}) catch {};
}

fn allocateFrom(self: *Pools, pool: vk.DescriptorPool, layout: vk.DescriptorSetLayout) Error!Set {
    var set: Set = .{ .handle = undefined, .pool = pool };
    try self.device.allocateDescriptorSets(&.{
        .descriptor_pool = pool,
        .descriptor_set_count = 1,
        .p_set_layouts = @ptrCast(&layout),
    }, @ptrCast(&set.handle));
    return set;
}
