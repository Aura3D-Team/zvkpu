//! A range of GPU memory with a pointer you can hand to a shader.
//!
//! Holds: `handle` and `offset` (the block's VkBuffer), `size`, `address` (GPU pointer), and `mapped`, an optional
//! CPU slice for upload and readback memory.
//!
//! Design
//! - The GPU address is the main way to use a buffer. Shaders receive a `u64` and read through it. No descriptor,
//!   no binding.
//! - Keep `handle` + `offset` as well. Without VK_KHR_device_address_commands, copies and indirect draws still need
//!   a `VkBuffer`.
//! - Usage flags: since the address is the interface, use one generous set for all buffers (storage, indirect,
//!   index, transfer, shader device address, and the ray tracing ones when the device has it). `Options.usage` adds
//!   special ones, such as the descriptor heap bit.
//! - Offer a typed view, for example `slice(comptime T: type) []T`, for mapped memory. Use `extern struct` for data
//!   shared with shaders, so Zig keeps the field order.
//!
//! Watch out
//! - Mapped upload memory is often write-combined: writing is fast, reading is extremely slow. Never read it back,
//!   and note that `+=` reads.
//! - A GPU pointer has no bounds check. Debug builds should catch bad ones with GPU-assisted validation.
//! - Shader-side alignment matters: with scalar layout a `float4` needs 4 bytes, with std430 it needs 16.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/src/Renderer/Vulkan/VulkanResources.cpp`: `createBuffer` makes a device-local buffer, zeroes it with
//!   `vkCmdFillBuffer` (sized up to whole words), copies the initial bytes over it, and adds barriers. `readBuffer`
//!   copies into a temporary host-cached buffer, then waits. Both used to be one mapped host buffer: simple, but every
//!   GPU access crossed the bus.
//! - Out of memory must come back as an error, not a crash: 0.13 turns a failed allocation into an invalid handle plus
//!   a log line (`_created()`). Here that is simply `error.OutOfDeviceMemory` from `init`.
//! - C++ has three buffer kinds (vertex, index, storage). One kind with a GPU address, as above, is the better design.
//!
//! Tools
//! - std: `std.mem.bytesAsSlice` turns mapped bytes into `[]T`, `std.mem.asBytes` goes the other way.
//!
//! Links
//! - Buffer device address: https://docs.vulkan.org/guide/latest/buffer_device_address.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/buffer_device_address
//! - Address-based commands: https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_device_address_commands.html
//! - Shader memory layouts: https://docs.vulkan.org/guide/latest/shader_memory_layout.html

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
