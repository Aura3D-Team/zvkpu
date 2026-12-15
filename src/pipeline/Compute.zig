//! Compute pipeline: one shader, no fixed-function state. The best first pipeline to write.
//!
//! Design
//! - Same `Layout` rules as graphics: push one root pointer, reach everything from it.
//! - Expose specialization constants. They let one SPIR-V file serve several workgroup sizes or quality levels.
//! - Offer direct and indirect dispatch. Indirect is how the GPU decides its own amount of work.
//!
//! Watch out
//! - `dispatch` counts workgroups, not threads: `groups = (items + local_size - 1) / local_size`.
//! - Check the result against `maxComputeWorkGroupCount`.
//! - Subgroup size differs per vendor (from 4 to 128). Do not hardcode it. Core 1.3 has subgroup size control when an
//!   algorithm really needs a fixed one.
//! - Two dispatches where the second reads the first need a barrier, even in the same command buffer.
//!
//! In Aura3D (C++ 0.13)
//! - `VulkanBackend::dispatch` in `engine/src/Renderer/Vulkan/VulkanDraw.cpp`: a barrier before (earlier copies,
//!   kernels and draws of the same buffers) and after (to every later use) each dispatch. Correct and coarse, as
//!   `sync.zig` recommends.
//! - Kernels receive their buffers as storage-buffer descriptor sets, cached per buffer list. With root pointers that
//!   cache disappears.
//!
//! Tools
//! - std: `std.math.divCeil` for the workgroup count.
//!
//! Links
//! - Compute: https://docs.vulkan.org/spec/latest/chapters/dispatch.html
//! - Compute tutorial: https://docs.vulkan.org/tutorial/latest/11_Compute_Shader.html
//! - Subgroups: https://docs.vulkan.org/guide/latest/subgroups.html

const Compute = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Shader = @import("../Shader.zig");
const Buffer = @import("../memory/Buffer.zig");
const Cache = @import("Cache.zig");
const Layout = @import("Layout.zig");

handle: vk.Pipeline,
/// The most workgroups one dispatch may have, per dimension.
max_groups: [3]u32,

pub const Options = struct {
    shader: Shader,
    /// Used for creation only. Compile for the path that `Layout.uses_heap` says.
    layout: *const Layout,
    cache: ?*const Cache = null,
};

pub const Error = std.mem.Allocator.Error ||
    vk.DeviceWrapper.CreateShaderModuleError ||
    vk.DeviceWrapper.CreateComputePipelinesError;

/// `allocator` is only used during the call. The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, device: *const Device, options: Options) Error!Compute {
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();

    const stages: Shader.Stages = try .init(arena_state.allocator(), device, &.{options.shader});
    defer stages.deinit();

    const flags = options.layout.createFlags();
    const info: vk.ComputePipelineCreateInfo = .{
        .p_next = if (options.layout.uses_heap) &flags else null,
        .stage = stages.infos[0],
        .layout = options.layout.handle,
        .base_pipeline_index = -1,
    };
    var pipeline: vk.Pipeline = .null;
    const cache: vk.PipelineCache = if (options.cache) |cache| cache.handle else .null;
    _ = try device.proxy().createComputePipelines(cache, &.{info}, null, (&pipeline)[0..1]);
    return .{
        .handle = pipeline,
        .max_groups = device.properties.core.limits.max_compute_work_group_count,
    };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *Compute, device: *const Device) void {
    device.proxy().destroyPipeline(self.handle, null);
    self.* = undefined;
}

pub fn bind(self: *const Compute, cmd: vk.CommandBufferProxy) void {
    cmd.bindPipeline(.compute, self.handle);
}

/// Runs `groups` workgroups. Bind it first.
pub fn dispatch(self: *const Compute, cmd: vk.CommandBufferProxy, groups: [3]u32) void {
    for (groups, self.max_groups) |count, max| std.debug.assert(count <= max);
    cmd.dispatch(groups[0], groups[1], groups[2]);
}

/// Reads a `vk.DispatchIndirectCommand` at `offset` in `arguments`, so the GPU can decide the size. Bind it first.
pub fn dispatchIndirect(
    _: *const Compute,
    cmd: vk.CommandBufferProxy,
    arguments: *const Buffer,
    offset: vk.DeviceSize,
) void {
    std.debug.assert(offset % 4 == 0 and offset + @sizeOf(vk.DispatchIndirectCommand) <= arguments.size);
    cmd.dispatchIndirect(arguments.handle, arguments.offset + offset);
}

/// How many workgroups cover `items`. `local_size` is the shader's `numthreads`.
pub fn groupsFor(items: [3]u32, local_size: [3]u32) [3]u32 {
    var groups: [3]u32 = undefined;
    for (&groups, items, local_size) |*count, item_count, local| {
        std.debug.assert(local > 0);
        count.* = std.math.divCeil(u32, item_count, local) catch unreachable;
    }
    return groups;
}
