//! Optional: task + mesh shaders (VK_EXT_mesh_shader). Replaces vertex input and index buffers.
//!
//! The mesh is cut into meshlets. A task shader discards whole clusters that are off screen, back-facing or hidden
//! before any vertex work happens.
//!
//! - No vertex input state and no input assembly state. The rest matches `Graphics.zig`.
//! - Meshlet data lives in buffers behind the root pointer.
//! - Draw with `vkCmdDrawMeshTasksIndirectCountEXT`: the GPU culls instances and writes the draw list itself.
//!
//! Watch out
//! - Use VK_EXT_mesh_shader, not the old vendor VK_NV_mesh_shader.
//! - 64 vertices and 124 triangles per meshlet is a common start. Read the `maxPreferred*` and `prefers*` properties.
//! - Keep the task payload small. Build meshlets offline or at load time, in the framework.

const Mesh = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Shader = @import("../Shader.zig");
const raster = @import("raster.zig");

pub const Options = raster.Options;
pub const Error = raster.Error || error{MeshShaderUnsupported};

handle: vk.Pipeline,

/// The stages that take the place of the vertex shader.
pub const Shaders = struct {
    /// Null when nothing is culled in clusters.
    task: ?Shader = null,
    mesh: Shader,
    /// Null for a depth-only pass.
    fragment: ?Shader = null,
};

/// Compiles the shaders, which can take long: do it on a worker thread, not during a frame. `allocator` is only used
/// during the call. The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, device: *const Device, shaders: Shaders, options: Options) Error!Mesh {
    if (!device.capabilities.mesh_shader) return error.MeshShaderUnsupported;

    var list: [3]Shader = undefined;
    var count: usize = 0;
    for ([_]?Shader{ shaders.task, shaders.mesh, shaders.fragment }) |maybe_shader| {
        list[count] = maybe_shader orelse continue;
        count += 1;
    }
    return .{ .handle = try raster.create(allocator, device, list[0..count], null, options) };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *Mesh, device: *const Device) void {
    device.proxy().destroyPipeline(self.handle, null);
    self.* = undefined;
}

/// Also needs `Graphics.DynamicState.apply` once per command buffer.
pub fn bind(self: *const Mesh, cmd: vk.CommandBufferProxy) void {
    cmd.bindPipeline(.graphics, self.handle);
}
