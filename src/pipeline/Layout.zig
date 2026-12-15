//! What a shader receives per draw: one small block holding a root pointer. This file hides the two ways to send it.
//!
//! The root pointer idea: instead of binding buffers one by one, write all per-draw data into an upload buffer and
//! push its 8-byte GPU address. The shader follows pointers from there. Changing what a draw reads never changes
//! the pipeline.
//!
//! Path 1: descriptor heap
//! - There is no pipeline layout. The pipeline is created with `VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT`, and
//!   its `layout` must be null.
//! - Send the data with `vkCmdPushDataEXT`. `vkCmdPushConstants` does not work with these pipelines, although the
//!   shader still declares a push constant block.
//!
//! Path 2: fallback
//! - One `VkPipelineLayout` for the whole program: the bindless set from `descriptor/Heap.zig` plus one push constant
//!   range visible to all stages. Every pipeline shares it, so switching pipelines never invalidates the bindings.
//!
//! Watch out
//! - The path is chosen once, in `init`, and shaders that use descriptors must be compiled for it. A shader that only
//!   follows the root pointer works with both.
//! - Vulkan 1.3 guarantees only 128 bytes of push constants, and 1.4 guarantees 256. Push pointers, not data.
//! - Shader and Zig must agree on the block. Declare it once as an `extern struct` and check `@sizeOf` at comptime.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkPipelines/`: one shared layout. Per-draw data goes through push
//!   constants (transform + texture index for 2D); per-frame and per-instance data through dynamic uniform/storage
//!   descriptor sets, one per arena block (`VulkanBackend::_blockSet`).
//! - That block-set cache is what a root pointer replaces: the shader would receive the block's address plus an offset,
//!   and no set would exist.
//!
//! Tools
//! - std: `comptime { std.debug.assert(@sizeOf(Root) == 8); }` keeps the Zig struct and the shader block equal.
//!
//! Links
//! - Push data and mappings: https://docs.vulkan.org/guide/latest/descriptor_heap.html
//! - Push constants: https://docs.vulkan.org/guide/latest/push_constants.html
//! - The idea behind root pointers: https://www.sebastianaaltonen.com/blog/no-graphics-api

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

    // A stage may only be named when its feature is on.
    const has_mesh = device.capabilities.mesh_shader;
    const has_rays = device.capabilities.ray_tracing_pipeline;
    const stages: vk.ShaderStageFlags = .{
        .vertex = true,
        .fragment = true,
        .compute = true,
        .task_ext = has_mesh,
        .mesh_ext = has_mesh,
        .raygen_khr = has_rays,
        .any_hit_khr = has_rays,
        .closest_hit_khr = has_rays,
        .miss_khr = has_rays,
        .intersection_khr = has_rays,
        .callable_khr = has_rays,
    };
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
