//! Barriers, small on purpose: name what happened before and what happens next, and one synchronization2 barrier covers
//! it. Resources are not tracked one by one, because drivers merge fine-grained barriers into the same cache flushes.

const std = @import("std");
const vk = @import("vulkan");

/// The most image barriers one `vkCmdPipelineBarrier2` gets. Longer lists are split.
const max_image_barriers = 8;

/// Only writes need to be made available. Reads on the source side are left out, so a write-after-read barrier is an
/// execution dependency only, which is all it needs.
const writes: vk.AccessFlags2 = .{
    .shader_write = true,
    .shader_storage_write = true,
    .color_attachment_write = true,
    .depth_stencil_attachment_write = true,
    .transfer_write = true,
    .host_write = true,
    .memory_write = true,
    .acceleration_structure_write_khr = true,
};

/// One side of a dependency: the stages, and how they touch memory there. The same scope serves as source and as
/// destination, so each use is named once instead of once per pair.
pub const Scope = struct {
    stages: vk.PipelineStageFlags2 = .{},
    access: vk.AccessFlags2 = .{},

    /// Nothing to wait for, or nothing that waits.
    pub const none: Scope = .{};
    /// Copies, blits, clears and resolves.
    pub const transfer: Scope = .{
        .stages = .{ .all_transfer = true },
        .access = .{ .transfer_read = true, .transfer_write = true },
    };
    pub const compute: Scope = .{
        .stages = .{ .compute_shader = true },
        .access = .{ .shader_read = true, .shader_write = true },
    };
    /// The vertex, task, mesh and fragment shaders, reading and writing through pointers or storage images.
    pub const draw: Scope = .{
        .stages = .{ .pre_rasterization_shaders = true, .fragment_shader = true },
        .access = .{ .shader_read = true, .shader_write = true },
    };
    /// Arguments and counts of `...Indirect` and `...IndirectCount` commands. Read before any shader runs.
    pub const indirect: Scope = .{
        .stages = .{ .draw_indirect = true },
        .access = .{ .indirect_command_read = true },
    };
    pub const index: Scope = .{
        .stages = .{ .index_input = true },
        .access = .{ .index_read = true },
    };
    pub const color_attachment: Scope = .{
        .stages = .{ .color_attachment_output = true },
        .access = .{ .color_attachment_read = true, .color_attachment_write = true },
    };
    /// Both test stages: a clear writes in the early one, a store in the late one.
    pub const depth_attachment: Scope = .{
        .stages = .{ .early_fragment_tests = true, .late_fragment_tests = true },
        .access = .{ .depth_stencil_attachment_read = true, .depth_stencil_attachment_write = true },
    };
    /// Building acceleration structures: reading the geometry, writing the result and the scratch memory. Needs
    /// `Capabilities.acceleration_structure`. For the shaders that trace: `ray_tracing`, or `compute.tracing()`.
    pub const acceleration_structure_build: Scope = .{
        .stages = .{ .acceleration_structure_build_khr = true },
        .access = .{
            .shader_read = true,
            .acceleration_structure_read_khr = true,
            .acceleration_structure_write_khr = true,
        },
    };
    /// The shaders of a ray tracing pipeline. Needs `Capabilities.ray_tracing_pipeline`.
    pub const ray_tracing: Scope = .{
        .stages = .{ .ray_tracing_shader_khr = true },
        .access = .{ .shader_read = true, .shader_write = true, .acceleration_structure_read_khr = true },
    };
    /// The CPU, through mapped memory. As a destination, for readback after the GPU wrote.
    pub const host: Scope = .{
        .stages = .{ .host = true },
        .access = .{ .host_read = true, .host_write = true },
    };
    /// Always correct and slow. To find out whether a bug is a barrier bug; then narrow it.
    pub const all: Scope = .{
        .stages = .{ .all_commands = true },
        .access = .{ .memory_read = true, .memory_write = true },
    };

    /// The same shaders, also tracing rays with ray queries: `Scope.compute.tracing()`. Needs `Capabilities.ray_query`.
    pub fn tracing(self: Scope) Scope {
        return self.with(.{ .access = .{ .acceleration_structure_read_khr = true } });
    }

    /// Both together, when two kinds of work come before or after one barrier.
    pub fn with(self: Scope, other: Scope) Scope {
        return .{ .stages = self.stages.merge(other.stages), .access = self.access.merge(other.access) };
    }
};

/// What an image is used for on one side of a transition. Each use has its stages, accesses and layout in one place.
pub const ImageUse = enum {
    /// A new image: nothing to wait for and no contents. Only as `from`.
    undefined,
    transfer_src,
    transfer_dst,
    /// Read through a sampler by any shader of a draw or dispatch.
    sampled,
    /// Read and written as a storage image by the compute or fragment shader.
    storage,
    /// Both of the above without a transition in between: sampled and written by any shader of a draw or dispatch.
    general,
    /// `sampled` and `storage` for the shaders of a ray tracing pipeline. Needs `Capabilities.ray_tracing_pipeline`.
    ray_sampled,
    ray_storage,
    color_attachment,
    depth_attachment,
    /// Owned by the presentation engine. As `from` it is an image just acquired: its stage is the one the acquire
    /// semaphore is waited at (see `Swapchain.Frame`), so the transition runs after that wait.
    present,

    pub fn scope(use: ImageUse) Scope {
        return switch (use) {
            .undefined => .none,
            .transfer_src => .{ .stages = .{ .all_transfer = true }, .access = .{ .transfer_read = true } },
            .transfer_dst => .{ .stages = .{ .all_transfer = true }, .access = .{ .transfer_write = true } },
            .sampled => .{
                .stages = .{ .pre_rasterization_shaders = true, .fragment_shader = true, .compute_shader = true },
                .access = .{ .shader_sampled_read = true },
            },
            .storage => .{
                .stages = .{ .fragment_shader = true, .compute_shader = true },
                .access = .{ .shader_storage_read = true, .shader_storage_write = true },
            },
            .general => .{
                .stages = .{ .pre_rasterization_shaders = true, .fragment_shader = true, .compute_shader = true },
                .access = .{ .shader_sampled_read = true, .shader_storage_read = true, .shader_storage_write = true },
            },
            .ray_sampled => .{
                .stages = .{ .ray_tracing_shader_khr = true },
                .access = .{ .shader_sampled_read = true },
            },
            .ray_storage => .{
                .stages = .{ .ray_tracing_shader_khr = true },
                .access = .{ .shader_storage_read = true, .shader_storage_write = true },
            },
            .color_attachment => .color_attachment,
            .depth_attachment => .depth_attachment,
            .present => .{ .stages = .{ .color_attachment_output = true } },
        };
    }

    pub fn layout(use: ImageUse) vk.ImageLayout {
        return switch (use) {
            .undefined => .undefined,
            .transfer_src => .transfer_src_optimal,
            .transfer_dst => .transfer_dst_optimal,
            .sampled, .ray_sampled => .read_only_optimal,
            .storage, .ray_storage, .general => .general,
            .color_attachment, .depth_attachment => .attachment_optimal,
            .present => .present_src_khr,
        };
    }
};

/// Moves an image, every layer, from one use to the next. `memory.Image.barrier` fills in the aspect.
pub const ImageBarrier = struct {
    image: vk.Image,
    from: ImageUse,
    to: ImageUse,
    /// Wait for `from` but drop the contents, so the driver does not preserve texels a clear or a full overwrite is
    /// about to replace. Set it for a swapchain image that is drawn over completely.
    discard: bool = false,
    aspect: vk.ImageAspectFlags = .{ .color = true },
    /// One level at a time when a mip chain is made with blits.
    base_mip: u32 = 0,
    mip_count: u32 = vk.REMAINING_MIP_LEVELS,
};

/// One global memory barrier: everything `src` wrote is visible to `dst`. Buffers are synchronized this way only:
/// a per-buffer barrier would just be longer to write.
pub fn barrier(cmd: vk.CommandBufferProxy, src: Scope, dst: Scope) void {
    const memory: vk.MemoryBarrier2 = .{
        .src_stage_mask = src.stages,
        .src_access_mask = src.access.intersect(writes),
        .dst_stage_mask = dst.stages,
        .dst_access_mask = dst.access,
    };
    cmd.pipelineBarrier2(&.{ .memory_barrier_count = 1, .p_memory_barriers = @ptrCast(&memory) });
}

/// Records all of `barriers` together, so the GPU waits once instead of once per image.
pub fn transition(cmd: vk.CommandBufferProxy, barriers: []const ImageBarrier) void {
    var buffer: [max_image_barriers]vk.ImageMemoryBarrier2 = undefined;
    var rest = barriers;
    while (rest.len > 0) {
        const count = @min(rest.len, max_image_barriers);
        for (rest[0..count], buffer[0..count]) |use, *info| info.* = imageBarrier(use);
        cmd.pipelineBarrier2(&.{ .image_memory_barrier_count = @intCast(count), .p_image_memory_barriers = &buffer });
        rest = rest[count..];
    }
}

/// A timeline semaphore starting at `initial`. The caller destroys it.
pub fn createTimeline(device: vk.DeviceProxy, initial: u64) vk.DeviceWrapper.CreateSemaphoreError!vk.Semaphore {
    const kind: vk.SemaphoreTypeCreateInfo = .{ .semaphore_type = .timeline, .initial_value = initial };
    return device.createSemaphore(&.{ .p_next = &kind }, null);
}

fn imageBarrier(use: ImageBarrier) vk.ImageMemoryBarrier2 {
    const src = use.from.scope();
    const dst = use.to.scope();
    return .{
        .src_stage_mask = src.stages,
        .src_access_mask = src.access.intersect(writes),
        .dst_stage_mask = dst.stages,
        .dst_access_mask = dst.access,
        .old_layout = if (use.discard) .undefined else use.from.layout(),
        .new_layout = use.to.layout(),
        .src_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .dst_queue_family_index = vk.QUEUE_FAMILY_IGNORED,
        .image = use.image,
        .subresource_range = .{
            .aspect_mask = use.aspect,
            .base_mip_level = use.base_mip,
            .level_count = use.mip_count,
            .base_array_layer = 0,
            .layer_count = vk.REMAINING_ARRAY_LAYERS,
        },
    };
}

test "source accesses keep only writes" {
    const info = imageBarrier(.{ .image = .null, .from = .sampled, .to = .color_attachment });
    try std.testing.expectEqual(vk.AccessFlags2{}, info.src_access_mask);
    try std.testing.expectEqual(vk.ImageLayout.read_only_optimal, info.old_layout);
    try std.testing.expectEqual(vk.ImageLayout.attachment_optimal, info.new_layout);
}

test "discard waits for the old use but drops its layout" {
    const info = imageBarrier(.{ .image = .null, .from = .present, .to = .color_attachment, .discard = true });
    try std.testing.expect(info.src_stage_mask.color_attachment_output);
    try std.testing.expectEqual(vk.ImageLayout.undefined, info.old_layout);
}
