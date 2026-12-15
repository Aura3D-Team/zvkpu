//! Vertex + fragment pipeline for dynamic rendering. No `VkRenderPass`, no `VkFramebuffer`.
//!
//! Build it in this order
//! 1. Chain `PipelineRenderingCreateInfo` with the color, depth and stencil formats. It replaces the render pass.
//! 2. Leave the vertex input empty. The vertex shader reads vertices through the root pointer with
//!    `SV_VertexID` / `gl_VertexIndex`. This is called vertex pulling, and one pipeline then fits any vertex format.
//! 3. Make everything core 1.3 allows dynamic: viewport and scissor with count, cull mode, front face, topology,
//!    depth test, depth write and depth compare. Fewer pipelines, fewer compile hitches.
//! 4. Chain `PipelineCreateFlags2CreateInfo` when using the descriptor heap. See `Layout.zig`.
//!
//! Watch out
//! - Formats at creation must match the formats in `vkCmdBeginRendering`.
//! - Vulkan's clip space has Y pointing down and Z from 0 to 1. Flip with a negative viewport height (core 1.1)
//!   instead of editing every projection matrix.
//! - Reversed Z: clear depth to 0 and compare with GREATER. Precision is much better at a distance.
//! - Create pipelines on worker threads at load time, never during a frame. Share one `Cache`.
//!
//! Next step, only when hitches show up in a real app: VK_EXT_graphics_pipeline_library compiles the halves early
//! and links them fast.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkPipelines/`: the engine's pipelines (scene, batch, quad) are built
//!   per pass formats (colour, depth, MSAA) on first use and kept in `gpu::EnginePipelines`, shared with WebGPU. Custom
//!   pipelines do the same (`_variant`).
//! - The batch and quad pipelines disable culling on purpose: 2D quads need not agree on a winding.
//! - The quad pipeline (0.13) pulls nothing but a 24-byte instance and builds a 4-vertex triangle strip from
//!   `vertex_index`. That is vertex pulling for the simplest case, and a good first test of the design above.
//!
//! Tools
//! - std: `std.Io.Group` compiles several pipelines at once and waits for all of them.
//! - RenderDoc: shows each pipeline's state and what every draw produced.
//!
//! Links
//! - Pipelines: https://docs.vulkan.org/spec/latest/chapters/pipelines.html
//! - Dynamic rendering: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_dynamic_rendering.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/dynamic_rendering
//! - Dynamic state: https://docs.vulkan.org/guide/latest/dynamic_state.html
//! - Reversed Z: https://developer.nvidia.com/content/depth-precision-visualized
//! - Pipeline libraries: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_graphics_pipeline_library.html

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
