//! What a shader receives per draw: one small block holding a root pointer. This file hides the two ways to send it.
//!
//! Per-draw data goes into an upload buffer and its 8-byte GPU address is pushed. The shader follows pointers from
//! there, so changing what a draw reads never changes the pipeline.
//!
//! - Descriptor heap: no pipeline layout (`layout` must be null, the pipeline gets
//!   `VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT`). The data is sent with `vkCmdPushDataEXT`.
//! - Fallback: one `VkPipelineLayout` for the whole program, the bindless set from `descriptor/Heap.zig` plus one push
//!   constant range for all stages. Every pipeline shares it.
//!
//! Watch out
//! - The path is chosen once, in `init`. A shader that only follows the root pointer works with both.
//! - Vulkan 1.3 guarantees 128 bytes of push constants, 1.4 guarantees 256. Push pointers, not data.
//! - Shader and Zig must agree on the block: one `extern struct`, with `@sizeOf` checked at comptime.

const Layout = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");

/// `.null` on the descriptor heap path.
handle: vk.PipelineLayout,
/// Which of the two paths this is.
uses_heap: bool,
/// Size of the push block, in bytes.
push_size: u32,
/// The stages that see the block.
stages: vk.ShaderStageFlags,

/// What the pipelines of this layout can reach.
pub const Options = struct {
    /// In bytes, a multiple of 4. Every device has 128.
    push_size: u32 = 128,
    /// For the fallback path. Asking for sets selects it.
    set_layouts: []const vk.DescriptorSetLayout = &.{},
    /// Set to false to use the fallback path on a device that has descriptor heaps.
    allow_heap: bool = true,
};

pub const Error = error{
    /// `push_size` is larger than the device allows.
    PushBlockTooLarge,
} || vk.DeviceWrapper.CreatePipelineLayoutError;

/// One is enough for the whole program. The caller calls `deinit`.
pub fn init(device: *const Device, options: Options) Error!Layout {
    std.debug.assert(options.push_size > 0 and options.push_size % 4 == 0);

    const uses_heap = options.allow_heap and options.set_layouts.len == 0 and device.capabilities.descriptor_heap;
    const limit = if (uses_heap)
        device.properties.descriptor_heap.?.max_push_data_size
    else
        device.properties.core.limits.max_push_constants_size;
    if (options.push_size > limit) return error.PushBlockTooLarge;

    const stages = device.capabilities.shaderStages();
    const block: vk.PushConstantRange = .{ .stage_flags = stages, .offset = 0, .size = options.push_size };
    return .{
        .handle = if (uses_heap) .null else try device.proxy().createPipelineLayout(&.{
            .set_layout_count = @intCast(options.set_layouts.len),
            .p_set_layouts = options.set_layouts.ptr,
            .push_constant_range_count = 1,
            .p_push_constant_ranges = @ptrCast(&block),
        }, null),
        .uses_heap = uses_heap,
        .push_size = options.push_size,
        .stages = stages,
    };
}

/// Pipelines made with it keep working.
pub fn deinit(self: *Layout, device: *const Device) void {
    device.proxy().destroyPipelineLayout(self.handle, null);
    self.* = undefined;
}

/// Sends the block to the shaders of the following draws and dispatches. `block` is a pointer to an `extern struct`, or
/// to a GPU address: `layout.push(cmd, &buffer.address)`.
pub fn push(self: *const Layout, cmd: vk.CommandBufferProxy, block: anytype) void {
    const Block = @typeInfo(@TypeOf(block)).pointer.child;
    comptime switch (@typeInfo(Block)) {
        .@"struct" => |info| if (info.layout == .auto) @compileError("the shader needs a fixed field order: make " ++
            @typeName(Block) ++ " an extern struct"),
        else => {},
    };
    comptime std.debug.assert(@sizeOf(Block) % 4 == 0);
    std.debug.assert(@sizeOf(Block) <= self.push_size);

    if (self.uses_heap)
        cmd.pushDataEXT(&.{ .offset = 0, .data = .{ .address = block, .size = @sizeOf(Block) } })
    else
        cmd.pushConstants(self.handle, self.stages, 0, @sizeOf(Block), block);
}

/// The flags struct to chain into a pipeline made for this layout. The pipeline files use it.
pub fn createFlags(self: *const Layout) vk.PipelineCreateFlags2CreateInfo {
    return .{ .flags = .{ .descriptor_heap_ext = self.uses_heap } };
}
