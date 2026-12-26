//! Takes a few large blocks of GPU memory and hands out pieces of them, from any thread, with atomics only. Vulkan's
//! own allocations are slow, and many drivers allow only 4096 of them.
//!
//! Sizes are rounded up into classes 12.5% apart, kept apart by memory type, alignment and contents. A class cuts its
//! blocks into equal slots. A slot comes from the class's free list, a lock-free stack, or else from the end of its
//! newest block, by one atomic add. `free` pushes it back. Nothing is joined or moved, and blocks stay until `deinit`:
//! speed comes first, and at most 12.5% of a slot goes unused.
//!
//! One `VkBuffer` covers each buffer block, so a `Buffer` is only an offset and an address. Images have blocks of their
//! own. Anything larger than half a block gets its own allocation, which `free` gives back at once.
//!
//! For data rewritten every frame, bump an offset inside one large upload buffer instead: that is faster.

const Heap = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");

const log = std.log.scoped(.zvkpu_memory);

/// The smallest piece of a buffer block. It also satisfies every offset alignment Vulkan has for buffers.
const min_buffer_unit = 256;
const min_image_unit = 4096;
/// The first block of a class, unless one slot is larger. Each next block is twice as large, up to `Options.block_size`.
const min_first_block = 1024 * 1024;
/// More classes than an app has sizes, memory types and alignments together.
const class_bits = 10;
const max_classes = 1 << class_bits;
/// A slot id is its block's index in the class, then the slot's index in the block.
const slot_bits = 25;
const max_blocks = 64;
/// Sizes in a class differ by at most 1/8.
const mantissa_bits = 3;

device: *const Device,
/// Thread-safe.
allocator: std.mem.Allocator,
/// Found by `Class.key`. An entry only goes from null to a class.
classes: [max_classes]std.atomic.Value(?*Class),
options: Options,
/// What every buffer can be used for.
buffer_usage: vk.BufferUsageFlags,
/// The queue families that share buffers, each once.
families: [3]u32,
family_count: u32,
/// Allocations not freed yet.
live: std.atomic.Value(u32),
block_count: std.atomic.Value(u32),
reserved: std.atomic.Value(vk.DeviceSize),
used: std.atomic.Value(vk.DeviceSize),

/// Who writes the memory and who reads it.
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

/// How the heap takes memory from Vulkan.
pub const Options = struct {
    /// The largest block a class takes from Vulkan at once.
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
    /// The slot's id in `block.class`. Null when the whole block belongs to this allocation.
    slot: ?u32,
};

/// One `VkDeviceMemory`.
pub const Block = struct {
    memory: vk.DeviceMemory,
    size: vk.DeviceSize,
    /// Covers the whole block. Null in image blocks.
    buffer: vk.Buffer,
    /// The GPU address of `buffer`.
    address: vk.DeviceAddress,
    /// Set when the CPU can reach the memory.
    mapped: ?[*]align(min_map_alignment) u8,
    /// Null when the block has a single owner.
    class: ?*Class,
    /// Slots handed out from the end. Goes past `next_free.len` when threads race for the last one.
    bump: std.atomic.Value(u32),
    /// For each slot on the free list, the id + 1 of the slot below it, or 0 at the bottom.
    next_free: []std.atomic.Value(u32),
};

/// Vulkan guarantees at least this for mapped pointers.
pub const min_map_alignment = 64;

/// Equal slots of one size, memory type, alignment and contents.
pub const Class = struct {
    key: u64,
    memory_type: u32,
    contents: Contents,
    /// In bytes. Also the alignment of every slot.
    slot_size: vk.DeviceSize,
    /// The top of the free list: a count of changes in the high half, against ABA, and the slot's id + 1 in the low.
    free: std.atomic.Value(u64),
    /// Oldest first. Only the newest of the first `count` still has slots at its end.
    blocks: [max_blocks]std.atomic.Value(?*Block),
    count: std.atomic.Value(u32),
};

/// What the blocks of a class hold.
pub const Contents = union(enum) { buffer: vk.BufferUsageFlags, image };

/// How much memory the heap holds, and how much of it is in use.
pub const Stats = struct {
    blocks: u32,
    /// Bytes taken from Vulkan.
    reserved: vk.DeviceSize,
    /// Bytes handed out, slots counted whole.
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

/// Takes no GPU memory yet. `device` must outlive the heap, and neither may move. Any thread may use the heap, so
/// `allocator` must be thread-safe. Nothing waits, so the heap needs no `std.Io`.
pub fn init(allocator: std.mem.Allocator, _: std.Io, device: *const Device, options: Options) Heap {
    const has_rays = device.capabilities.acceleration_structure;
    var self: Heap = .{
        .device = device,
        .allocator = allocator,
        .classes = @splat(.init(null)),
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
        },
        .families = undefined,
        .family_count = 0,
        .live = .init(0),
        .block_count = .init(0),
        .reserved = .init(0),
        .used = .init(0),
    };
    const queues = device.queues;
    for ([_]?Device.FamilyQueue{ queues.graphics, queues.compute, queues.transfer }) |maybe_queue| {
        const queue = maybe_queue orelse continue;
        self.families[self.family_count] = queue.family;
        self.family_count += 1;
    }
    return self;
}

/// Every buffer and image must be gone, and the GPU done with them. No other thread may use the heap meanwhile.
pub fn deinit(self: *Heap) void {
    const leaked = self.live.load(.acquire);
    if (leaked > 0) log.warn("{d} allocations were never freed", .{leaked});
    for (&self.classes) |*entry| {
        const class = entry.load(.acquire) orelse continue;
        for (&class.blocks) |*slot| if (slot.load(.acquire)) |block| self.destroyBlock(block);
        self.allocator.destroy(class);
    }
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
    _ = self.live.fetchSub(1, .monotonic);
    const block = allocation.block;
    const class = block.class orelse {
        _ = self.used.fetchSub(block.size, .monotonic);
        self.destroyBlock(block);
        return;
    };
    _ = self.used.fetchSub(class.slot_size, .monotonic);
    const id = allocation.slot.?;
    var top = class.free.load(.monotonic);
    while (true) {
        block.next_free[id & slot_mask].store(@truncate(top), .monotonic);
        const changed = (top >> 32) +% 1;
        top = class.free.cmpxchgWeak(top, changed << 32 | (id + 1), .release, .monotonic) orelse return;
    }
}

/// The totals now. From any thread.
pub fn stats(self: *const Heap) Stats {
    return .{
        .blocks = self.block_count.load(.monotonic),
        .reserved = self.reserved.load(.monotonic),
        .used = self.used.load(.monotonic),
    };
}

/// The budget of one of `device.memory.memory_heaps`. Null without VK_EXT_memory_budget.
pub fn budget(self: *const Heap, memory_heap: u32) ?Budget {
    if (!self.device.capabilities.memory_budget) return null;
    var budgets = std.mem.zeroInit(vk.PhysicalDeviceMemoryBudgetPropertiesEXT, .{});
    var properties: vk.PhysicalDeviceMemoryProperties2 = .{ .p_next = &budgets, .memory_properties = undefined };
    self.device.instance.getPhysicalDeviceMemoryProperties2(self.device.physical_device, &properties);
    return .{ .used = budgets.heap_usage[memory_heap], .available = budgets.heap_budget[memory_heap] };
}

const slot_mask = (1 << slot_bits) - 1;

const Request = struct {
    kind: Kind,
    size: vk.DeviceSize,
    unit: vk.DeviceSize,
    type_bits: u32,
    contents: Contents,
    dedicated_image: vk.Image,
    alone: bool,
};

fn allocate(self: *Heap, request: Request) Error!Allocation {
    std.debug.assert(request.size > 0);
    std.debug.assert(std.math.isPowerOfTwo(request.unit));

    var types: [vk.MAX_MEMORY_TYPES]u32 = undefined;
    const candidates = self.rankTypes(request.kind, request.type_bits, &types);

    // Going over budget is slow, but still better than failing.
    for ([_]bool{ true, false }) |respect_budget| {
        for (candidates) |memory_type| {
            const allocation = self.allocateFrom(memory_type, request, respect_budget) catch |err| switch (err) {
                error.OutOfDeviceMemory => continue,
                else => return err,
            };
            _ = self.live.fetchAdd(1, .monotonic);
            return allocation;
        }
    }
    log.warn("no memory left for {d} bytes of {t}", .{ request.size, request.kind });
    return error.OutOfDeviceMemory;
}

/// `error.OutOfDeviceMemory` here means that another memory type may still work.
fn allocateFrom(self: *Heap, memory_type: u32, request: Request, respect_budget: bool) Error!Allocation {
    const limit = self.blockLimit(memory_type);
    if (!request.alone and request.size <= limit / 2) {
        // `unit` is a power of two, and `limit` keeps the count small.
        const units: u32 = @intCast(std.math.divCeil(vk.DeviceSize, request.size, request.unit) catch unreachable);
        const bin = binRoundUp(units);
        const slot_size = @as(vk.DeviceSize, binSize(bin)) * request.unit;
        if (slot_size <= limit / 2) {
            const class = try self.classFor(memory_type, request, bin, slot_size);
            const taken = self.takeSlot(class, limit, respect_budget) catch |err| switch (err) {
                // There is no room for another block of many slots, but maybe for this one alone.
                error.OutOfDeviceMemory => null,
                else => return err,
            };
            if (taken) |slot| {
                _ = self.used.fetchAdd(slot_size, .monotonic);
                return .{ .block = slot.block, .offset = slot.offset, .size = request.size, .slot = slot.slot };
            }
        }
    }
    const image = request.dedicated_image;
    const block = try self.createBlock(memory_type, request.contents, request.size, image, respect_budget);
    _ = self.used.fetchAdd(request.size, .monotonic);
    return .{ .block = block, .offset = 0, .size = request.size, .slot = null };
}

/// The class of `bin`, made on first use.
fn classFor(self: *Heap, memory_type: u32, request: Request, bin: u32, slot_size: vk.DeviceSize) Error!*Class {
    const usage: u64 = switch (request.contents) {
        .buffer => |usage| usage.toInt(),
        .image => 0,
    };
    const key = usage | @as(u64, memory_type) << 32 | @as(u64, @intFromBool(request.contents == .image)) << 37 |
        @as(u64, std.math.log2_int(vk.DeviceSize, request.unit)) << 38 | @as(u64, bin) << 44 | 1 << 63;

    var index: usize = @intCast((key *% 0x9e37_79b9_7f4a_7c15) >> (64 - class_bits));
    var made: ?*Class = null;
    defer if (made) |class| self.allocator.destroy(class);
    for (0..max_classes) |_| {
        const entry = &self.classes[index];
        const found = entry.load(.acquire) orelse found: {
            const class = made orelse try self.allocator.create(Class);
            made = null;
            class.* = .{
                .key = key,
                .memory_type = memory_type,
                .contents = request.contents,
                .slot_size = slot_size,
                .free = .init(0),
                .blocks = @splat(.init(null)),
                .count = .init(0),
            };
            // Another thread may have filled the entry first: then keep the class for the next one.
            const other = entry.cmpxchgStrong(null, class, .acq_rel, .acquire) orelse return class;
            made = class;
            break :found other.?;
        };
        if (found.key == key) return found;
        index = (index + 1) % max_classes;
    }
    log.warn("more than {d} memory classes", .{max_classes});
    return error.OutOfDeviceMemory;
}

/// Null when the class has no room for more blocks.
fn takeSlot(self: *Heap, class: *Class, limit: vk.DeviceSize, respect_budget: bool) Error!?Allocation {
    while (true) {
        var top = class.free.load(.acquire);
        while (@as(u32, @truncate(top)) != 0) {
            const id: u32 = @as(u32, @truncate(top)) - 1;
            const block = class.blocks[id >> slot_bits].load(.acquire).?;
            const below: u64 = block.next_free[id & slot_mask].load(.monotonic);
            const changed = (top >> 32) +% 1;
            top = class.free.cmpxchgWeak(top, changed << 32 | below, .acquire, .acquire) orelse
                return slotAllocation(class, block, id);
        }

        const count = class.count.load(.acquire);
        if (count > 0) {
            const block = class.blocks[count - 1].load(.acquire).?;
            const slot = block.bump.fetchAdd(1, .monotonic);
            if (slot < block.next_free.len) return slotAllocation(class, block, (count - 1) << slot_bits | slot);
        }
        if (count == max_blocks) return null;
        // Another thread added the next block, but did not count it yet.
        if (class.blocks[count].load(.monotonic) != null) {
            _ = class.count.cmpxchgStrong(count, count + 1, .release, .monotonic);
            continue;
        }

        // Most large sizes, such as a render target's, are asked for once: no room for more of them yet.
        const first = @max(class.slot_size, min_first_block);
        const target = @min(limit, first << @intCast(@min(count, 16)));
        const slots = @min(target / class.slot_size, 1 << slot_bits);
        const size = slots * class.slot_size;
        const block = try self.createBlock(class.memory_type, class.contents, size, .null, respect_budget);
        block.class = class;
        block.next_free = self.allocator.alloc(std.atomic.Value(u32), @intCast(slots)) catch |err| {
            self.destroyBlock(block);
            return err;
        };
        // The first slot is ours before anybody sees the block.
        block.bump = .init(1);
        if (class.blocks[count].cmpxchgStrong(null, block, .release, .monotonic) == null) {
            _ = class.count.cmpxchgStrong(count, count + 1, .release, .monotonic);
            return slotAllocation(class, block, count << slot_bits);
        }
        // Another thread added a block first: use that one.
        self.destroyBlock(block);
    }
}

fn slotAllocation(class: *const Class, block: *Block, id: u32) Allocation {
    return .{ .block = block, .offset = (id & slot_mask) * class.slot_size, .size = class.slot_size, .slot = id };
}

/// `image` is the image the block is for, or `.null`.
fn createBlock(
    self: *Heap,
    memory_type: u32,
    contents: Contents,
    size: vk.DeviceSize,
    image: vk.Image,
    respect_budget: bool,
) Error!*Block {
    const vkd = self.device.proxy();
    const properties = self.device.memory.memory_types[memory_type];

    if (size > self.device.properties.v11.max_memory_allocation_size) return error.OutOfDeviceMemory;
    if (contents == .buffer and size > self.device.properties.v13.max_buffer_size) return error.OutOfDeviceMemory;
    if (respect_budget) if (self.budget(properties.heap_index)) |current| {
        if (current.used + size > current.available) return error.OutOfDeviceMemory;
    };

    const block = try self.allocator.create(Block);
    errdefer self.allocator.destroy(block);
    block.* = .{
        .memory = .null,
        .size = size,
        .buffer = .null,
        .address = 0,
        .mapped = null,
        .class = null,
        .bump = .init(0),
        .next_free = &.{},
    };

    var memory_size = size;
    if (contents == .buffer) {
        block.buffer = try vkd.createBuffer(&self.bufferInfo(size, contents.buffer), null);
        // Vulkan may want a few more bytes than the buffer has.
        memory_size = vkd.getBufferMemoryRequirements(block.buffer).size;
    }
    errdefer vkd.destroyBuffer(block.buffer, null);

    const flags: vk.MemoryAllocateFlagsInfo = .{ .flags = .{ .device_address = true }, .device_mask = 0 };
    const dedicated: vk.MemoryDedicatedAllocateInfo = .{ .image = image };
    block.memory = try vkd.allocateMemory(&.{
        .p_next = if (contents == .buffer) &flags else if (image != .null) &dedicated else null,
        .allocation_size = memory_size,
        .memory_type_index = memory_type,
    }, null);
    errdefer vkd.freeMemory(block.memory, null);

    if (contents == .buffer) {
        try vkd.bindBufferMemory(block.buffer, block.memory, 0);
        block.address = vkd.getBufferDeviceAddress(&.{ .buffer = block.buffer });
        // On integrated GPUs this is also true for the `gpu` kind.
        if (properties.property_flags.host_visible and properties.property_flags.host_coherent)
            block.mapped = @ptrCast(@alignCast((try vkd.mapMemory(block.memory, 0, vk.WHOLE_SIZE, .{})).?));
    }

    _ = self.block_count.fetchAdd(1, .monotonic);
    _ = self.reserved.fetchAdd(size, .monotonic);
    log.debug("new {d} KiB block of memory type {d} for {t}", .{ size / 1024, memory_type, contents });
    return block;
}

fn destroyBlock(self: *Heap, block: *Block) void {
    const vkd = self.device.proxy();
    vkd.destroyBuffer(block.buffer, null);
    vkd.freeMemory(block.memory, null);
    _ = self.block_count.fetchSub(1, .monotonic);
    _ = self.reserved.fetchSub(block.size, .monotonic);
    self.allocator.free(block.next_free);
    self.allocator.destroy(block);
}

/// The largest shared block for a memory type. Smaller on small heaps.
fn blockLimit(self: *const Heap, memory_type: u32) vk.DeviceSize {
    const memory = &self.device.memory;
    return @min(self.options.block_size, memory.memory_heaps[memory.memory_types[memory_type].heap_index].size / 8);
}

/// The class whose slots hold `units`: sizes grow like a small float, 3 mantissa bits.
fn binRoundUp(units: u32) u32 {
    const leaves = 1 << mantissa_bits;
    if (units < leaves) return units;
    const highest_bit: u32 = 31 - @clz(units);
    const shift: u5 = @intCast(highest_bit - mantissa_bits);
    const bin = (@as(u32, shift) + 1) * leaves + ((units >> shift) & (leaves - 1));
    return if (binSize(bin) < units) bin + 1 else bin;
}

/// The units in a slot of class `bin`.
fn binSize(bin: u32) u32 {
    const leaves = 1 << mantissa_bits;
    const exponent = bin / leaves;
    const mantissa = bin % leaves;
    if (exponent == 0) return mantissa;
    return (mantissa | leaves) << @intCast(exponent - 1);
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
