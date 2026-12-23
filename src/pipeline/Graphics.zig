//! Vertex + fragment pipeline for dynamic rendering. No `VkRenderPass`, no `VkFramebuffer`.
//!
//! - `PipelineRenderingCreateInfo` carries the color, depth and stencil formats. They must match `vkCmdBeginRendering`.
//! - The vertex input is empty: the vertex shader pulls vertices through the root pointer, so one pipeline fits any
//!   format.
//! - Viewport, scissor, cull mode, front face, topology and depth state are dynamic: fewer pipelines.
//! - With the descriptor heap, `PipelineCreateFlags2CreateInfo` is chained. See `Layout.zig`.
//!
//! Watch out
//! - Clip space has Y down and Z from 0 to 1. Flip with a negative viewport height.
//! - Reversed Z: clear depth to 0 and compare with GREATER.
//! - Create pipelines at load time on worker threads, never during a frame. Share one `Cache`.

const Graphics = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Shader = @import("../Shader.zig");
const raster = @import("raster.zig");

pub const Options = raster.Options;
pub const ColorTarget = raster.ColorTarget;
pub const Blend = raster.Blend;
pub const DynamicState = raster.DynamicState;
pub const Error = raster.Error;

handle: vk.Pipeline,
topology: vk.PrimitiveTopology,

/// The stages, and what the vertices form.
pub const Shaders = struct {
    vertex: Shader,
    /// Null for a depth-only pass.
    fragment: ?Shader = null,
    /// `bind` sets it. `vkCmdSetPrimitiveTopology` can then switch to another of the same family, such as a strip.
    topology: vk.PrimitiveTopology = .triangle_list,
};

/// Compiles the shaders, which can take long: do it on a worker thread, not during a frame. `allocator` is only used
/// during the call. The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, device: *const Device, shaders: Shaders, options: Options) Error!Graphics {
    const all: []const Shader = if (shaders.fragment) |fragment| &.{ shaders.vertex, fragment } else &.{shaders.vertex};
    return .{
        .handle = try raster.create(allocator, device, all, shaders.topology, options),
        .topology = shaders.topology,
    };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *Graphics, device: *const Device) void {
    device.proxy().destroyPipeline(self.handle, null);
    self.* = undefined;
}

/// Also needs `DynamicState.apply` once per command buffer.
pub fn bind(self: *const Graphics, cmd: vk.CommandBufferProxy) void {
    cmd.bindPipeline(.graphics, self.handle);
    cmd.setPrimitiveTopology(self.topology);
}
