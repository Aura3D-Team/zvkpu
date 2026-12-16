//! The bindless tables: one descriptor set, bound once per command buffer, with an array of textures, one of storage
//! images and one of samplers. Shaders pick an entry by a plain `u32` index, usually read through the root pointer.
//!
//! In the shader, as set 0 of `pipeline.Layout` (Slang shown; GLSL needs `nonuniformEXT` on varying indices):
//!
//! ```slang
//! [[vk::binding(0, 0)]] Texture2D textures[];
//! [[vk::binding(1, 0)]] RWTexture2D<float4> storage_images[];
//! [[vk::binding(2, 0)]] SamplerState samplers[];
//! ```
//!
//! Entries can be added while earlier frames still run: the bindings are partially bound, updated after bind, and
//! updated while unused by pending work. Only an index that the GPU may still read must not be removed or reused.
//!
//! Links
//! - Descriptor indexing: https://docs.vulkan.org/guide/latest/extensions/VK_EXT_descriptor_indexing.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/descriptorsets.html

const Heap = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const sync = @import("../sync.zig");
const Layout = @import("../pipeline/Layout.zig");

const log = std.log.scoped(.zvkpu_descriptor);

/// Give it to `pipeline.Layout.init` as `.set_layouts = &.{heap.set_layout}`.
set_layout: vk.DescriptorSetLayout,
pool: vk.DescriptorPool,
set: vk.DescriptorSet,
/// The free indices of each table, as set bits.
free: [table_count]std.DynamicBitSetUnmanaged,
/// Ray tracing pipelines bind it too.
ray_tracing: bool,
device: vk.DeviceProxy,
allocator: std.mem.Allocator,

/// The binding of each table in the set.
pub const Table = enum(u32) {
    /// `vk.DescriptorType.sampled_image`, read in the layout of `sync.ImageUse.sampled`.
    textures,
    /// `vk.DescriptorType.storage_image`, in the layout of `sync.ImageUse.storage`.
    storage_images,
    samplers,

    fn descriptorType(table: Table) vk.DescriptorType {
        return switch (table) {
            .textures => .sampled_image,
            .storage_images => .storage_image,
            .samplers => .sampler,
        };
    }
};

const table_count = std.meta.fieldNames(Table).len;

/// How many entries each table has. They cost little until used.
pub const Options = struct {
    textures: u32 = 16384,
    storage_images: u32 = 1024,
    samplers: u32 = 64,
};

pub const Error = error{
    /// A table is larger than the device allows. The limit is in the log.
    TooManyDescriptors,
} || std.mem.Allocator.Error ||
    vk.DeviceWrapper.CreateDescriptorSetLayoutError ||
    vk.DeviceWrapper.CreateDescriptorPoolError ||
    vk.DeviceWrapper.AllocateDescriptorSetsError;

pub const AddError = error{
    /// Every index of the table is in use.
    TableFull,
};

/// Creates the set with every entry free. The device must outlive it. The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, device: *const Device, options: Options) Error!Heap {
    const sizes = [table_count]u32{ options.textures, options.storage_images, options.samplers };
    try checkLimits(&device.properties.v12, sizes);

    const vkd = device.proxy();
    const stages = device.capabilities.shaderStages();
    var bindings: [table_count]vk.DescriptorSetLayoutBinding = undefined;
    var pool_sizes: [table_count]vk.DescriptorPoolSize = undefined;
    for (&bindings, &pool_sizes, sizes, 0..) |*binding, *pool_size, size, i| {
        const kind = @as(Table, @fromBackingInt(@intCast(i))).descriptorType();
        binding.* = .{ .binding = @intCast(i), .descriptor_type = kind, .descriptor_count = size, .stage_flags = stages };
        pool_size.* = .{ .type = kind, .descriptor_count = size };
    }
    const flags: vk.DescriptorBindingFlags = .{
        .partially_bound = true,
        .update_after_bind = true,
        .update_unused_while_pending = true,
    };
    const binding_flags: [table_count]vk.DescriptorBindingFlags = @splat(flags);
    const flags_info: vk.DescriptorSetLayoutBindingFlagsCreateInfo = .{
        .binding_count = table_count,
        .p_binding_flags = &binding_flags,
    };

    const set_layout = try vkd.createDescriptorSetLayout(&.{
        .p_next = &flags_info,
        .flags = .{ .update_after_bind_pool = true },
        .binding_count = table_count,
        .p_bindings = &bindings,
    }, null);
    errdefer vkd.destroyDescriptorSetLayout(set_layout, null);

    const pool = try vkd.createDescriptorPool(&.{
        .flags = .{ .update_after_bind = true },
        .max_sets = 1,
        .pool_size_count = table_count,
        .p_pool_sizes = &pool_sizes,
    }, null);
    errdefer vkd.destroyDescriptorPool(pool, null);

    var set: vk.DescriptorSet = undefined;
    try vkd.allocateDescriptorSets(&.{
        .descriptor_pool = pool,
        .descriptor_set_count = 1,
        .p_set_layouts = @ptrCast(&set_layout),
    }, @ptrCast(&set));

    var free: [table_count]std.DynamicBitSetUnmanaged = undefined;
    var made: usize = 0;
    errdefer for (free[0..made]) |*bits| bits.deinit(allocator);
    for (&free, sizes) |*bits, size| {
        bits.* = try .initFull(allocator, size);
        made += 1;
    }

    return .{
        .set_layout = set_layout,
        .pool = pool,
        .set = set,
        .free = free,
        .ray_tracing = device.capabilities.ray_tracing_pipeline,
        .device = vkd,
        .allocator = allocator,
    };
}

/// The GPU must be done with every submission that bound it.
pub fn deinit(self: *Heap) void {
    for (&self.free) |*bits| bits.deinit(self.allocator);
    // Destroying the pool frees the set.
    self.device.destroyDescriptorPool(self.pool, null);
    self.device.destroyDescriptorSetLayout(self.set_layout, null);
    self.* = undefined;
}

/// Makes the tables visible to every pipeline made with `layout`, which must have been given `set_layout`. Once per
/// command buffer, before the first draw or dispatch.
pub fn bind(self: *const Heap, cmd: vk.CommandBufferProxy, layout: *const Layout) void {
    std.debug.assert(!layout.uses_heap);
    const sets = (&self.set)[0..1];
    cmd.bindDescriptorSets(.graphics, layout.handle, 0, sets, null);
    cmd.bindDescriptorSets(.compute, layout.handle, 0, sets, null);
    if (self.ray_tracing) cmd.bindDescriptorSets(.ray_tracing_khr, layout.handle, 0, sets, null);
}

/// Puts a sampled image view in the next free entry and returns its index. Tip: add a magenta texture first, so a
/// bad index shows on screen instead of losing the device.
pub fn addTexture(self: *Heap, view: vk.ImageView) AddError!u32 {
    return self.add(.textures, .{ .sampler = .null, .image_view = view, .image_layout = sync.ImageUse.sampled.layout() });
}

pub fn addStorageImage(self: *Heap, view: vk.ImageView) AddError!u32 {
    return self.add(.storage_images, .{ .sampler = .null, .image_view = view, .image_layout = sync.ImageUse.storage.layout() });
}

pub fn addSampler(self: *Heap, sampler: vk.Sampler) AddError!u32 {
    return self.add(.samplers, .{ .sampler = sampler, .image_view = .null, .image_layout = .undefined });
}

/// Frees an index for reuse. The GPU must be done with every submission that may read it: keep the timeline value of
/// the last one with it, and remove when `Queue.isDone` says so.
pub fn remove(self: *Heap, table: Table, index: u32) void {
    const bits = &self.free[@backingInt(table)];
    std.debug.assert(!bits.isSet(index));
    bits.set(index);
}

fn add(self: *Heap, table: Table, info: vk.DescriptorImageInfo) AddError!u32 {
    const bits = &self.free[@backingInt(table)];
    const index = bits.findFirstSet() orelse return error.TableFull;
    bits.unset(index);
    self.device.updateDescriptorSets(&.{.{
        .dst_set = self.set,
        .dst_binding = @backingInt(table),
        .dst_array_element = @intCast(index),
        .descriptor_count = 1,
        .descriptor_type = table.descriptorType(),
        .p_image_info = @ptrCast(&info),
    }}, null);
    return @intCast(index);
}

fn checkLimits(limits: *const vk.PhysicalDeviceVulkan12Properties, sizes: [table_count]u32) Error!void {
    const maxima = [table_count]u32{
        @min(limits.max_per_stage_descriptor_update_after_bind_sampled_images, limits.max_descriptor_set_update_after_bind_sampled_images),
        @min(limits.max_per_stage_descriptor_update_after_bind_storage_images, limits.max_descriptor_set_update_after_bind_storage_images),
        @min(limits.max_per_stage_descriptor_update_after_bind_samplers, limits.max_descriptor_set_update_after_bind_samplers),
    };
    var too_many = false;
    for (sizes, maxima, 0..) |size, max, i| {
        if (size <= max) continue;
        log.warn("{d} {t} asked, the device allows {d}", .{ size, @as(Table, @fromBackingInt(@intCast(i))), max });
        too_many = true;
    }
    const total = @as(u64, sizes[0]) + sizes[1] + sizes[2];
    if (total > limits.max_per_stage_update_after_bind_resources) {
        log.warn("{d} entries in all, the device allows {d} per stage", .{ total, limits.max_per_stage_update_after_bind_resources });
        too_many = true;
    }
    if (too_many) return error.TooManyDescriptors;
}
