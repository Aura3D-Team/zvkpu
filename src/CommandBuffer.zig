//! Recording helpers for what plain Vulkan makes long-winded: passes, and commands that take a `Buffer` or an `Image`.
//! Everything else goes through the public `cmd`: `cb.cmd.draw(3, 1, 0, 0)`,
//! `sync.barrier(cb.cmd, .compute, .indirect)`.
//!
//! A large pass can be recorded by several threads, each into a secondary buffer from its own `CommandPool`:
//! `beginSecondary` on each worker, then `beginRendering(.{ ..., .contents = .secondary })`, `execute(&parts)` and
//! `endRendering()` on the main thread.

const CommandBuffer = @This();

const std = @import("std");
const vk = @import("vulkan");
const sync = @import("sync.zig");
const Buffer = @import("memory/Buffer.zig");
const Image = @import("memory/Image.zig");

/// The most color targets of one pass.
pub const max_colors = 8;
/// The most one `vkCmdExecuteCommands` gets. Longer lists are split.
const max_secondaries = 32;

cmd: vk.CommandBufferProxy,
/// The device's choice, from `CommandPool`.
layouts: sync.Layouts,

/// One image a pass draws into. Its layout must be the one of `sync.ImageUse.color_attachment` or `.depth_attachment`.
pub const Attachment = struct {
    view: vk.ImageView,
    load: Load = .discard,
    /// False for what nothing reads after the pass, as depth often is. Tiled GPUs then skip writing it to memory.
    store: bool = true,
    /// For a multisampled attachment: the single-sampled view that receives it at the end of the pass. Colors are
    /// averaged, depth takes sample 0.
    resolve: vk.ImageView = .null,

    /// What the attachment holds when the pass starts.
    pub const Load = union(enum) {
        /// Keep the contents.
        keep,
        clear: vk.ClearValue,
        /// Every pixel is drawn over: the old contents may be lost.
        discard,
    };
};

/// What `beginRendering` draws into.
pub const Pass = struct {
    extent: vk.Extent2D,
    colors: []const Attachment = &.{},
    depth: ?Attachment = null,
    /// The view of `depth` again when its format has both, with its own load and store.
    stencil: ?Attachment = null,
    /// Of layered rendering. Ignored with a `view_mask`.
    layers: u32 = 1,
    /// One bit per view, for multiview rendering.
    view_mask: u32 = 0,
    contents: Contents = .direct,
};

/// Where the draws of a pass are recorded.
pub const Contents = enum {
    /// In the command buffer that began it.
    direct,
    /// In secondary command buffers only.
    secondary,
    /// In both. Needs `Capabilities.maintenance7`.
    mixed,

    fn flags(contents: Contents) vk.RenderingFlags {
        return switch (contents) {
            .direct => .{},
            .secondary => .{ .contents_secondary_command_buffers = true },
            .mixed => .{ .contents_secondary_command_buffers = true, .contents_inline_khr = true },
        };
    }
};

/// What a secondary command buffer must know about the pass it will run in: the same formats, samples, views and
/// contents.
pub const Inheritance = struct {
    colors: []const vk.Format = &.{},
    depth_format: vk.Format = .undefined,
    stencil_format: vk.Format = .undefined,
    samples: vk.SampleCountFlags = .{ .@"1" = true },
    view_mask: u32 = 0,
    contents: Contents = .secondary,

    /// For `CommandPool.beginSecondary`. Points into `self`.
    pub fn info(self: *const Inheritance) vk.CommandBufferInheritanceRenderingInfo {
        std.debug.assert(self.contents != .direct and self.colors.len <= max_colors);
        return .{
            .flags = self.contents.flags(),
            .view_mask = self.view_mask,
            .color_attachment_count = @intCast(self.colors.len),
            .p_color_attachment_formats = self.colors.ptr,
            .depth_attachment_format = self.depth_format,
            .stencil_attachment_format = self.stencil_format,
            .rasterization_samples = self.samples,
        };
    }
};

/// A box of texels in one mip level.
pub const Region = struct {
    mip: u32 = 0,
    first_layer: u32 = 0,
    layers: u32 = 1,
    origin: vk.Offset3D = .{ .x = 0, .y = 0, .z = 0 },
    extent: vk.Extent3D,
    /// Texels from one row to the next in the buffer. 0 when rows are tightly packed.
    row_length: u32 = 0,

    /// All of one mip level, every layer.
    pub fn whole(image: *const Image, mip: u32) Region {
        return .{ .mip = mip, .layers = image.layers, .extent = image.mipExtent(mip) };
    }
};

/// Moves images from one use to the next, in the device's layouts: see `sync.transition`.
pub fn transition(self: CommandBuffer, barriers: []const sync.ImageBarrier) void {
    sync.transition(self.cmd, self.layouts, barriers);
}

/// Ends recording. The buffer can then be submitted.
pub fn end(self: CommandBuffer) vk.DeviceWrapper.EndCommandBufferError!void {
    return self.cmd.endCommandBuffer();
}

/// Starts a pass over the whole `extent`. Viewport and scissor are separate: see `pipeline.Graphics.DynamicState`.
pub fn beginRendering(self: CommandBuffer, pass: Pass) void {
    std.debug.assert(pass.colors.len <= max_colors);
    var colors: [max_colors]vk.RenderingAttachmentInfo = undefined;
    for (pass.colors, colors[0..pass.colors.len]) |attachment, *info|
        info.* = attachmentInfo(attachment, .color_attachment, self.layouts, .{ .average = true });
    const depth = if (pass.depth) |attachment|
        attachmentInfo(attachment, .depth_attachment, self.layouts, .{ .sample_zero = true })
    else
        undefined;
    const stencil = if (pass.stencil) |attachment|
        attachmentInfo(attachment, .depth_attachment, self.layouts, .{ .sample_zero = true })
    else
        undefined;

    self.cmd.beginRendering(&.{
        .flags = pass.contents.flags(),
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = pass.extent },
        .layer_count = pass.layers,
        .view_mask = pass.view_mask,
        .color_attachment_count = @intCast(pass.colors.len),
        .p_color_attachments = &colors,
        .p_depth_attachment = if (pass.depth != null) &depth else null,
        .p_stencil_attachment = if (pass.stencil != null) &stencil else null,
    });
}

/// Runs secondary command buffers, in order. Afterwards nothing is bound and no dynamic state is set.
pub fn execute(self: CommandBuffer, secondaries: []const CommandBuffer) void {
    var handles: [max_secondaries]vk.CommandBuffer = undefined;
    var rest = secondaries;
    while (rest.len > 0) {
        const count = @min(rest.len, max_secondaries);
        for (rest[0..count], handles[0..count]) |secondary, *handle| handle.* = secondary.cmd.handle;
        self.cmd.executeCommands(handles[0..count]);
        rest = rest[count..];
    }
}

/// Ends the pass that `beginRendering` began: stores and resolves its attachments.
pub fn endRendering(self: CommandBuffer) void {
    self.cmd.endRendering();
}

/// Copies `size` bytes. Offsets count from the start of each buffer.
pub fn copyBuffer(
    self: CommandBuffer,
    src: *const Buffer,
    src_offset: vk.DeviceSize,
    dst: *const Buffer,
    dst_offset: vk.DeviceSize,
    size: vk.DeviceSize,
) void {
    std.debug.assert(src_offset + size <= src.size and dst_offset + size <= dst.size);
    const region: vk.BufferCopy2 = .{
        .src_offset = src.offset + src_offset,
        .dst_offset = dst.offset + dst_offset,
        .size = size,
    };
    self.cmd.copyBuffer2(&.{
        .src_buffer = src.handle,
        .dst_buffer = dst.handle,
        .region_count = 1,
        .p_regions = @ptrCast(&region),
    });
}

/// Fills one mip level, every layer, from the texels at `offset` in `src`. The image must be in the layout
/// of `sync.ImageUse.transfer_dst`, and have one aspect: color, or depth alone.
pub fn copyBufferToImage(
    self: CommandBuffer,
    src: *const Buffer,
    offset: vk.DeviceSize,
    image: *const Image,
    mip: u32,
) void {
    self.copyBufferToRegion(src, offset, image, .whole(image, mip));
}

/// Like `copyBufferToImage`, for a part of the image: a glyph in an atlas, one face of a cube.
pub fn copyBufferToRegion(
    self: CommandBuffer,
    src: *const Buffer,
    offset: vk.DeviceSize,
    image: *const Image,
    region: Region,
) void {
    const copy = bufferImageCopy(src, offset, image, region);
    self.cmd.copyBufferToImage2(&.{
        .src_buffer = src.handle,
        .dst_image = image.handle,
        .dst_image_layout = sync.ImageUse.transfer_dst.layout(self.layouts),
        .region_count = 1,
        .p_regions = @ptrCast(&copy),
    });
}

/// Writes the texels of `region` to `offset` in `dst`. For screenshots and tests, with a `readback`
/// buffer and `sync.barrier(cmd, .transfer, .host)` after it. The image must be in the layout of
/// `sync.ImageUse.transfer_src`.
pub fn copyRegionToBuffer(
    self: CommandBuffer,
    image: *const Image,
    region: Region,
    dst: *const Buffer,
    offset: vk.DeviceSize,
) void {
    const copy = bufferImageCopy(dst, offset, image, region);
    self.cmd.copyImageToBuffer2(&.{
        .src_image = image.handle,
        .src_image_layout = sync.ImageUse.transfer_src.layout(self.layouts),
        .dst_buffer = dst.handle,
        .region_count = 1,
        .p_regions = @ptrCast(&copy),
    });
}

/// Makes every mip level from level 0, each from the one before it. Takes the whole image in the layout of
/// `.transfer_dst`, as it is after filling level 0, and leaves it in the one of `.transfer_src`. The image needs both
/// transfer usages and `Image.canGenerateMips`, and the queue must be able to draw.
pub fn generateMips(self: CommandBuffer, image: *const Image) void {
    const aspect = image.range().aspect_mask;
    var ready = image.barrier(.transfer_dst, .transfer_src);
    ready.mip_count = 1;
    for (1..image.mip_levels) |i| {
        const mip: u32 = @intCast(i);
        ready.base_mip = mip - 1;
        self.transition(&.{ready});

        const blit: vk.ImageBlit2 = .{
            .src_subresource = .{
                .aspect_mask = aspect,
                .mip_level = mip - 1,
                .base_array_layer = 0,
                .layer_count = image.layers,
            },
            .src_offsets = corners(image.mipExtent(mip - 1)),
            .dst_subresource = .{
                .aspect_mask = aspect,
                .mip_level = mip,
                .base_array_layer = 0,
                .layer_count = image.layers,
            },
            .dst_offsets = corners(image.mipExtent(mip)),
        };
        self.cmd.blitImage2(&.{
            .src_image = image.handle,
            .src_image_layout = sync.ImageUse.transfer_src.layout(self.layouts),
            .dst_image = image.handle,
            .dst_image_layout = sync.ImageUse.transfer_dst.layout(self.layouts),
            .region_count = 1,
            .p_regions = @ptrCast(&blit),
            .filter = .linear,
        });
    }
    ready.base_mip = image.mip_levels - 1;
    self.transition(&.{ready});
}

/// Sets every 4-byte word of `buffer` to `value`. Its size must be a multiple of 4.
pub fn fill(self: CommandBuffer, buffer: *const Buffer, value: u32) void {
    std.debug.assert(buffer.size % 4 == 0);
    self.cmd.fillBuffer(buffer.handle, buffer.offset, buffer.size, value);
}

/// For the indexed draws that follow, from the start of `buffer`.
pub fn bindIndexBuffer(self: CommandBuffer, buffer: *const Buffer, index_type: vk.IndexType) void {
    self.cmd.bindIndexBuffer(buffer.handle, buffer.offset, index_type);
}

/// Draws up to `max_draws` from the `vk.DrawIndirectCommand`s in `args`. The GPU reads how many from the `u32` at the
/// start of `count`, so a compute pass can decide.
pub fn drawIndirectCount(self: CommandBuffer, args: *const Buffer, count: *const Buffer, max_draws: u32) void {
    const stride = checkArgs(vk.DrawIndirectCommand, args, max_draws);
    self.cmd.drawIndirectCount(args.handle, args.offset, count.handle, count.offset, max_draws, stride);
}

/// Like `drawIndirectCount`, with `vk.DrawIndexedIndirectCommand`s and the bound index buffer.
pub fn drawIndexedIndirectCount(self: CommandBuffer, args: *const Buffer, count: *const Buffer, max_draws: u32) void {
    const stride = checkArgs(vk.DrawIndexedIndirectCommand, args, max_draws);
    self.cmd.drawIndexedIndirectCount(args.handle, args.offset, count.handle, count.offset, max_draws, stride);
}

/// Like `drawIndirectCount`, with `vk.DrawMeshTasksIndirectCommandEXT`s. Needs `Capabilities.mesh_shader`.
pub fn drawMeshTasksIndirectCount(self: CommandBuffer, args: *const Buffer, count: *const Buffer, max_draws: u32) void {
    const stride = checkArgs(vk.DrawMeshTasksIndirectCommandEXT, args, max_draws);
    self.cmd.drawMeshTasksIndirectCountEXT(args.handle, args.offset, count.handle, count.offset, max_draws, stride);
}

fn checkArgs(comptime Args: type, args: *const Buffer, max_draws: u32) u32 {
    std.debug.assert(@as(vk.DeviceSize, max_draws) * @sizeOf(Args) <= args.size);
    return @sizeOf(Args);
}

fn bufferImageCopy(
    buffer: *const Buffer,
    offset: vk.DeviceSize,
    image: *const Image,
    region: Region,
) vk.BufferImageCopy2 {
    return .{
        .buffer_offset = buffer.offset + offset,
        .buffer_row_length = region.row_length,
        .buffer_image_height = 0,
        .image_subresource = .{
            .aspect_mask = image.range().aspect_mask,
            .mip_level = region.mip,
            .base_array_layer = region.first_layer,
            .layer_count = region.layers,
        },
        .image_offset = region.origin,
        .image_extent = region.extent,
    };
}

/// A whole mip level, as the two corners a blit takes.
fn corners(extent: vk.Extent3D) [2]vk.Offset3D {
    return .{
        .{ .x = 0, .y = 0, .z = 0 },
        .{ .x = @intCast(extent.width), .y = @intCast(extent.height), .z = @intCast(extent.depth) },
    };
}

fn attachmentInfo(
    attachment: Attachment,
    use: sync.ImageUse,
    layouts: sync.Layouts,
    resolve: vk.ResolveModeFlags,
) vk.RenderingAttachmentInfo {
    return .{
        .image_view = attachment.view,
        .image_layout = use.layout(layouts),
        .resolve_mode = if (attachment.resolve != .null) resolve else .{},
        .resolve_image_view = attachment.resolve,
        .resolve_image_layout = use.layout(layouts),
        .load_op = switch (attachment.load) {
            .keep => .load,
            .clear => .clear,
            .discard => .dont_care,
        },
        .store_op = if (attachment.store) .store else .dont_care,
        .clear_value = switch (attachment.load) {
            .clear => |value| value,
            .keep, .discard => std.mem.zeroes(vk.ClearValue),
        },
    };
}
