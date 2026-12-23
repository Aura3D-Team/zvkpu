//! A range of GPU memory with a pointer you can hand to a shader.
//!
//! Holds `handle` and `offset` (the block's VkBuffer), `size`, `address` (GPU pointer) and `mapped`, an optional CPU
//! slice for upload and readback memory.
//!
//! - The GPU address is the main interface: shaders receive a `u64` and read through it, with no descriptor.
//! - `handle` + `offset` stay for copies and indirect draws, which still need a `VkBuffer`.
//! - One generous usage set covers every buffer. `Options.usage` adds special bits, such as the descriptor heap one.
//! - Use `extern struct` for data shared with shaders, so Zig keeps the field order.
//!
//! Watch out
//! - Mapped upload memory is often write-combined: writing is fast, reading is extremely slow. `+=` reads.
//! - A GPU pointer has no bounds check. Use GPU-assisted validation in debug builds.

const Buffer = @This();

const std = @import("std");
const vk = @import("vulkan");
const Heap = @import("Heap.zig");

/// The `VkBuffer` of the whole block. Always use it together with `offset`.
handle: vk.Buffer,
offset: vk.DeviceSize,
size: vk.DeviceSize,
/// The GPU pointer. Put it in a struct that a shader reads.
address: vk.DeviceAddress,
/// The same memory for the CPU. Always set for `upload` and `readback`. For `gpu` it is set when the CPU can reach the
/// memory anyway, as on integrated GPUs: write there and skip the copy.
mapped: ?[]align(Heap.min_map_alignment) u8,
allocation: Heap.Allocation,

/// What `init` makes.
pub const Options = struct {
    /// In bytes, not 0.
    size: vk.DeviceSize,
    kind: Heap.Kind = .gpu,
    /// Of the offset and the address. Below 256 it makes no difference: that is the minimum.
    alignment: vk.DeviceSize = 256,
    /// Added to the usage all buffers have: see `Heap.buffer_usage`.
    usage: vk.BufferUsageFlags = .{},
};

/// The contents are undefined. The caller calls `deinit` with the same heap.
pub fn init(heap: *Heap, options: Options) Heap.Error!Buffer {
    const allocation = try heap.allocateBuffer(options.kind, options.size, options.alignment, options.usage);
    const block = allocation.block;
    const start: usize = @intCast(allocation.offset);
    return .{
        .handle = block.buffer,
        .offset = allocation.offset,
        .size = options.size,
        .address = block.address + allocation.offset,
        .mapped = if (block.mapped) |base| @alignCast(base[start..][0..@intCast(options.size)]) else null,
        .allocation = allocation,
    };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *Buffer, heap: *Heap) void {
    heap.free(self.allocation);
    self.* = undefined;
}

/// The mapped memory as a slice of `T`. Use an `extern struct`, so that the shader sees the same field order. A rest
/// too small for one `T` is left out. Asserts that the buffer is mapped.
pub fn slice(self: *const Buffer, comptime T: type) []T {
    comptime std.debug.assert(@alignOf(T) <= Heap.min_map_alignment);
    const bytes = self.mapped.?;
    return std.mem.bytesAsSlice(T, bytes[0 .. bytes.len - bytes.len % @sizeOf(T)]);
}
