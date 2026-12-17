//! Takes a few large blocks of GPU memory and hands out pieces of them. Vulkan's own allocations are slow, and many
//! drivers allow only 4096 of them.
//!
//! One `VkBuffer` covers each buffer block, so a `Buffer` is only an offset and an address. Images have blocks of their
//! own. Anything larger than half a block gets its own allocation.
//!
//! For data rewritten every frame, bump an offset inside one large upload buffer instead: that is faster.

const Heap = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const RangeAllocator = @import("RangeAllocator.zig");

const log = std.log.scoped(.zvkpu_memory);

/// The smallest piece of a buffer block. It also satisfies every offset alignment Vulkan has for buffers.
const min_buffer_unit = 256;
const min_image_unit = 4096;
/// The first block of a class is this much smaller than `Options.block_size`, as a power of two.
const first_block_shift = 3;

device: *const Device,
allocator: std.mem.Allocator,
io: std.Io,
mutex: std.Io.Mutex,
blocks: std.ArrayList(*Block),
options: Options,
/// What every buffer can be used for.
buffer_usage: vk.BufferUsageFlags,
/// The queue families that share buffers, each once.
families: [3]u32,
family_count: u32,

pub const Kind = enum {
    /// Fast for the GPU. Textures, meshes, render targets.
    gpu,
    /// The CPU writes, the GPU reads. Reading it on the CPU is extremely slow.
    upload,
    /// The GPU writes, the CPU reads.
    readback,
    /// For attachments that are never stored. Free on most mobile GPUs, like `gpu` elsewhere.
    transient,
};

pub const Options = struct {
    /// How much to take from Vulkan at once, when a class keeps growing.
    block_size: vk.DeviceSize = 64 * 1024 * 1024,
    /// Puts `upload` memory on the GPU where possible: faster for the GPU to read, slower for the CPU to write.
    upload_on_gpu: bool = true,
};

/// A piece of memory. `Buffer` and `Image` keep it and give it back to `free`.
pub const Allocation = struct {
    block: *Block,
    /// In bytes, from the start of the block.
    offset: vk.DeviceSize,
    size: vk.DeviceSize,
    /// Null when the whole block belongs to this allocation.
    node: ?u32,
};

/// One `VkDeviceMemory`.
pub const Block = struct {
    memory: vk.DeviceMemory,
    size: vk.DeviceSize,
    class: Class,
    /// Covers the whole block. Null in image blocks.
    buffer: vk.Buffer,
    /// The GPU address of `buffer`.
    address: vk.DeviceAddress,
    /// Set when the CPU can reach the memory.
    mapped: ?[*]align(min_map_alignment) u8,
    /// Null when the block has a single owner.
    ranges: ?RangeAllocator,
    live: u32,
};

/// Vulkan guarantees at least this for mapped pointers.
pub const min_map_alignment = 64;

/// Only allocations of the same class share a block.
pub const Class = struct {
    memory_type: u32,
    /// The size of a unit in `Block.ranges`, in bytes.
    unit: vk.DeviceSize,
    contents: union(enum) { buffer: vk.BufferUsageFlags, image },
};

pub const Stats = struct {
    blocks: u32,
    /// Bytes taken from Vulkan.
    reserved: vk.DeviceSize,
    /// Bytes handed out.
    used: vk.DeviceSize,
};

/// In bytes, for one Vulkan memory heap.
pub const Budget = struct {
    /// What all of this program uses now.
    used: vk.DeviceSize,
    /// What it can use before the system starts moving memory around.
    available: vk.DeviceSize,
};

pub const Error = std.mem.Allocator.Error ||
    vk.DeviceWrapper.AllocateMemoryError ||
    vk.DeviceWrapper.CreateBufferError ||
    vk.DeviceWrapper.BindBufferMemoryError ||
    vk.DeviceWrapper.MapMemoryError;

/// Takes no GPU memory yet. `device` must outlive the heap, and neither may move. Any thread may use the heap.
pub fn init(allocator: std.mem.Allocator, io: std.Io, device: *const Device, options: Options) Heap {
    const has_rays = device.capabilities.acceleration_structure;
    var self: Heap = .{
        .device = device,
        .allocator = allocator,
        .io = io,
        .mutex = .init,
        .blocks = .empty,
        .options = options,
        .buffer_usage = .{
            .shader_device_address = true,
            .storage_buffer = true,
            .uniform_buffer = true,
            .index_buffer = true,
            .indirect_buffer = true,
            .transfer_src = true,
            .transfer_dst = true,
            .acceleration_structure_storage_khr = has_rays,
            .acceleration_structure_build_input_read_only_khr = has_rays,
            .shader_binding_table_khr = device.capabilities.ray_tracing_pipeline,
        },
        .families = undefined,
        .family_count = 0,
    };
    const queues = device.queues;
    for ([_]?Device.FamilyQueue{ queues.graphics, queues.compute, queues.transfer }) |maybe_queue| {
        const queue = maybe_queue orelse continue;
        self.families[self.family_count] = queue.family;
        self.family_count += 1;
    }
    return self;
}

/// Every buffer and image must be gone, and the GPU done with them.
pub fn deinit(self: *Heap) void {
    var leaked: u32 = 0;
    for (self.blocks.items) |block| {
        leaked += block.live;
        self.destroyBlock(block);
    }
    if (leaked > 0) log.warn("{d} allocations were never freed", .{leaked});
    self.blocks.deinit(self.allocator);
    self.* = undefined;
}

/// Most code wants `Buffer.init` instead. `alignment` is a power of two. `extra_usage` is added to `buffer_usage`.
pub fn allocateBuffer(
    self: *Heap,
    kind: Kind,
    size: vk.DeviceSize,
    alignment: vk.DeviceSize,
    extra_usage: vk.BufferUsageFlags,
) Error!Allocation {
    const usage = self.buffer_usage.merge(extra_usage);
    var requirements: vk.MemoryRequirements2 = .{ .memory_requirements = undefined };
    self.device.proxy().getDeviceBufferMemoryRequirements(
        &.{ .p_create_info = &self.bufferInfo(size, usage) },
        &requirements,
    );
    return self.allocate(.{
        .kind = kind,
        .size = size,
        .unit = @max(min_buffer_unit, alignment),
        .type_bits = requirements.memory_requirements.memory_type_bits,
        .contents = .{ .buffer = usage },
        .dedicated_image = .null,
        .alone = false,
    });
}

/// Most code wants `Image.init` instead. Does not bind the memory. `alone` gives the image its own allocation.
pub fn allocateImage(
    self: *Heap,
    kind: Kind,
    image: vk.Image,
    requirements: vk.MemoryRequirements,
    alone: bool,
) Error!Allocation {
    return self.allocate(.{
        .kind = kind,
        .size = requirements.size,
        .unit = @max(min_image_unit, requirements.alignment),
        .type_bits = requirements.memory_type_bits,
        .contents = .image,
        .dedicated_image = image,
        .alone = alone,
    });
}

/// The GPU must be done with the memory.
pub fn free(self: *Heap, allocation: Allocation) void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    const block = allocation.block;
    block.live -= 1;
    if (block.ranges) |*ranges| ranges.free(.{
        .offset = @intCast(allocation.offset / block.class.unit),
        .node = allocation.node.?,
    });
    if (block.live > 0) return;

    // One empty block per class stays, so a resource recreated every frame does not allocate every frame.
    const keep = block.ranges != null and for (self.blocks.items) |other| {
        if (other != block and other.live == 0 and std.meta.eql(other.class, block.class)) break false;
    } else true;
    if (keep) return;

    const index = std.mem.indexOfScalar(*Block, self.blocks.items, block).?;
    _ = self.blocks.swapRemove(index);
    self.destroyBlock(block);
}

pub fn stats(self: *Heap) Stats {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    var result: Stats = .{ .blocks = @intCast(self.blocks.items.len), .reserved = 0, .used = 0 };
    for (self.blocks.items) |block| {
        result.reserved += block.size;
        result.used += block.size - if (block.ranges) |ranges| ranges.free_units * block.class.unit else 0;
    }
    return result;
}

/// The budget of one of `device.memory.memory_heaps`. Null without VK_EXT_memory_budget.
pub fn budget(self: *const Heap, memory_heap: u32) ?Budget {
    if (!self.device.capabilities.memory_budget) return null;
    var budgets = std.mem.zeroInit(vk.PhysicalDeviceMemoryBudgetPropertiesEXT, .{});
    var properties: vk.PhysicalDeviceMemoryProperties2 = .{ .p_next = &budgets, .memory_properties = undefined };
    self.device.instance.getPhysicalDeviceMemoryProperties2(self.device.physical_device, &properties);
    return .{ .used = budgets.heap_usage[memory_heap], .available = budgets.heap_budget[memory_heap] };
}

const Request = struct {
    kind: Kind,
    size: vk.DeviceSize,
    unit: vk.DeviceSize,
    type_bits: u32,
    contents: @FieldType(Class, "contents"),
    dedicated_image: vk.Image,
    alone: bool,
};

fn allocate(self: *Heap, request: Request) Error!Allocation {
    std.debug.assert(request.size > 0);
    std.debug.assert(std.math.isPowerOfTwo(request.unit));

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    var types: [vk.MAX_MEMORY_TYPES]u32 = undefined;
    const candidates = self.rankTypes(request.kind, request.type_bits, &types);

    // Going over budget is slow, but still better than failing.
    for ([_]bool{ true, false }) |respect_budget| {
        for (candidates) |memory_type| {
            const class: Class = .{ .memory_type = memory_type, .unit = request.unit, .contents = request.contents };
            return self.allocateFrom(class, request, respect_budget) catch |err| switch (err) {
                error.OutOfDeviceMemory => continue,
                else => return err,
            };
        }
    }
    log.warn("no memory left for {d} bytes of {t}", .{ request.size, request.kind });
    return error.OutOfDeviceMemory;
}

/// `error.OutOfDeviceMemory` here means that another memory type may still work.
fn allocateFrom(self: *Heap, class: Class, request: Request, respect_budget: bool) Error!Allocation {
    const limit = self.blockLimit(class.memory_type);
    if (request.alone or request.size > limit / 2) {
        const block = try self.createBlock(class, request.size, request.dedicated_image, respect_budget);
        block.live = 1;
        return .{ .block = block, .offset = 0, .size = request.size, .node = null };
    }

    const units: u32 = @intCast(std.mem.alignForward(vk.DeviceSize, request.size, class.unit) / class.unit);
    var siblings: u32 = 0;
    for (self.blocks.items) |block| {
        if (block.ranges == null or !std.meta.eql(block.class, class)) continue;
        siblings += 1;
        if (try self.takeRange(block, units, request.size)) |allocation| return allocation;
    }

    const shift: u6 = @intCast(first_block_shift -| siblings);
    const size = std.mem.alignForward(vk.DeviceSize, @max(limit >> shift, request.size * 2), class.unit);
    const block = try self.createBlock(class, size, null, respect_budget);
    return (try self.takeRange(block, units, request.size)).?;
}

fn takeRange(self: *Heap, block: *Block, units: u32, size: vk.DeviceSize) std.mem.Allocator.Error!?Allocation {
    const range = try block.ranges.?.allocate(self.allocator, units) orelse return null;
    block.live += 1;
    return .{ .block = block, .offset = range.offset * block.class.unit, .size = size, .node = range.node };
}

/// `sole_owner` is null for a shared block. Otherwise it is the image the block is for, or `.null` for a buffer.
fn createBlock(
    self: *Heap,
    class: Class,
    size: vk.DeviceSize,
    sole_owner: ?vk.Image,
    respect_budget: bool,
) Error!*Block {
    const vkd = self.device.proxy();
    const memory_type = self.device.memory.memory_types[class.memory_type];

    if (size > self.device.properties.v11.max_memory_allocation_size) return error.OutOfDeviceMemory;
    if (class.contents == .buffer and size > self.device.properties.v13.max_buffer_size) return error.OutOfDeviceMemory;
    if (respect_budget) if (self.budget(memory_type.heap_index)) |current| {
        if (current.used + size > current.available) return error.OutOfDeviceMemory;
    };

    try self.blocks.ensureUnusedCapacity(self.allocator, 1);
    const block = try self.allocator.create(Block);
    errdefer self.allocator.destroy(block);
    block.* = .{
        .memory = .null,
        .size = size,
        .class = class,
        .buffer = .null,
        .address = 0,
        .mapped = null,
        .ranges = if (sole_owner == null) try .init(self.allocator, @intCast(size / class.unit)) else null,
        .live = 0,
    };
    errdefer if (block.ranges) |*ranges| ranges.deinit(self.allocator);

    var memory_size = size;
    if (class.contents == .buffer) {
        block.buffer = try vkd.createBuffer(&self.bufferInfo(size, class.contents.buffer), null);
        // Vulkan may want a few more bytes than the buffer has.
        memory_size = vkd.getBufferMemoryRequirements(block.buffer).size;
    }
    errdefer vkd.destroyBuffer(block.buffer, null);

    const flags: vk.MemoryAllocateFlagsInfo = .{ .flags = .{ .device_address = true }, .device_mask = 0 };
    const dedicated: vk.MemoryDedicatedAllocateInfo = .{ .image = sole_owner orelse .null };
    block.memory = try vkd.allocateMemory(&.{
        .p_next = if (class.contents == .buffer) &flags else if (sole_owner != null) &dedicated else null,
        .allocation_size = memory_size,
        .memory_type_index = class.memory_type,
    }, null);
    errdefer vkd.freeMemory(block.memory, null);

    if (class.contents == .buffer) {
        try vkd.bindBufferMemory(block.buffer, block.memory, 0);
        block.address = vkd.getBufferDeviceAddress(&.{ .buffer = block.buffer });
        // On integrated GPUs this is also true for the `gpu` kind.
        if (memory_type.property_flags.host_visible and memory_type.property_flags.host_coherent)
            block.mapped = @ptrCast(@alignCast((try vkd.mapMemory(block.memory, 0, vk.WHOLE_SIZE, .{})).?));
    }

    self.blocks.appendAssumeCapacity(block);
    log.debug("new {d} KiB block of memory type {d} for {t}", .{ size / 1024, class.memory_type, class.contents });
    return block;
}

fn destroyBlock(self: *Heap, block: *Block) void {
    const vkd = self.device.proxy();
    vkd.destroyBuffer(block.buffer, null);
    vkd.freeMemory(block.memory, null);
    if (block.ranges) |*ranges| ranges.deinit(self.allocator);
    self.allocator.destroy(block);
}

/// The largest shared block for a memory type. Smaller on small heaps.
fn blockLimit(self: *const Heap, memory_type: u32) vk.DeviceSize {
    const memory = &self.device.memory;
    return @min(self.options.block_size, memory.memory_heaps[memory.memory_types[memory_type].heap_index].size / 8);
}

/// Writes the memory types that can hold `kind` to `out`, best first.
fn rankTypes(self: *const Heap, kind: Kind, type_bits: u32, out: *[vk.MAX_MEMORY_TYPES]u32) []const u32 {
    const Flags = vk.MemoryPropertyFlags;
    const required: Flags, const wanted: Flags, const unwanted: Flags =
        switch (kind) {
            .gpu => .{ .{ .device_local = true }, .{}, .{ .host_visible = true } },
            .transient => .{ .{ .device_local = true }, .{ .lazily_allocated = true }, .{ .host_visible = true } },
            .upload => .{
                .{ .host_visible = true, .host_coherent = true },
                .{ .device_local = self.options.upload_on_gpu },
                .{ .device_local = !self.options.upload_on_gpu, .host_cached = true },
            },
            // Coherent is required, so nobody has to invalidate ranges by hand.
            .readback => .{
                .{ .host_visible = true, .host_coherent = true },
                .{ .host_cached = true },
                .{ .device_local = true },
            },
        };
    const never: vk.MemoryPropertyFlags = .{
        .protected = true,
        .lazily_allocated = kind != .transient,
        .device_coherent_amd = true,
        .device_uncached_amd = true,
        .rdma_capable_nv = true,
    };

    const memory = &self.device.memory;
    var scores: [vk.MAX_MEMORY_TYPES]i32 = undefined;
    var count: usize = 0;
    for (memory.memory_types[0..memory.memory_type_count], 0..) |memory_type, i| {
        const flags = memory_type.property_flags;
        if (type_bits & (@as(u32, 1) << @intCast(i)) == 0) continue;
        if (!flags.contains(required) or flags.intersect(never).toInt() != 0) continue;

        const score = 2 * @as(i32, @popCount(flags.intersect(wanted).toInt())) -
            @as(i32, @popCount(flags.intersect(unwanted).toInt()));
        // Insertion sort. Equal types keep Vulkan's order, which lists faster ones first.
        var at = count;
        while (at > 0 and scores[at - 1] < score) : (at -= 1) {
            scores[at] = scores[at - 1];
            out[at] = out[at - 1];
        }
        scores[at] = score;
        out[at] = @intCast(i);
        count += 1;
    }
    return out[0..count];
}

/// All queue families share buffers. Unlike images, buffers do not get slower from it.
fn bufferInfo(self: *const Heap, size: vk.DeviceSize, usage: vk.BufferUsageFlags) vk.BufferCreateInfo {
    return .{
        .size = size,
        .usage = usage,
        .sharing_mode = if (self.family_count > 1) .concurrent else .exclusive,
        .queue_family_index_count = self.family_count,
        .p_queue_family_indices = &self.families,
    };
}
