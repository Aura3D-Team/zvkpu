//! Recording helpers for what plain Vulkan makes long-winded: passes, and commands that take a `Buffer` or an `Image`.
//! Everything else goes through `cmd`, which is public: `cb.cmd.draw(3, 1, 0, 0)`, `pipeline.bind(cb.cmd)`,
//! `sync.barrier(cb.cmd, .compute, .indirect)`.
//!
//! Links
//! - Dynamic rendering: https://docs.vulkan.org/spec/latest/chapters/renderpass.html
//! - Indirect drawing: https://docs.vulkan.org/spec/latest/chapters/drawing.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/performance/multi_draw_indirect

const CommandBuffer = @This();

const std = @import("std");
const vk = @import("vulkan");
const sync = @import("sync.zig");
const Buffer = @import("memory/Buffer.zig");
const Image = @import("memory/Image.zig");

/// The most color targets of one pass.
const max_colors = 8;

cmd: vk.CommandBufferProxy,

/// One image a pass draws into. Its layout must be the one of `sync.ImageUse.color_attachment` or `.depth_attachment`.
pub const Attachment = struct {
    view: vk.ImageView,
    load: Load = .discard,
    /// False for what nothing reads after the pass, as depth often is. Tiled GPUs then skip writing it to memory.
    store: bool = true,
    /// For a multisampled attachment: the single-sampled view that receives it at the end of the pass. Colors are
    /// averaged, depth takes sample 0.
    resolve: vk.ImageView = .null,

    pub const Load = union(enum) {
        /// Keep the contents.
        keep,
        clear: vk.ClearValue,
        /// Every pixel is drawn over: the old contents may be lost.
        discard,
    };
};

pub const Pass = struct {
    extent: vk.Extent2D,
    colors: []const Attachment = &.{},
    depth: ?Attachment = null,
};

/// Ends recording. The buffer can then be submitted.
pub fn end(self: CommandBuffer) vk.DeviceWrapper.EndCommandBufferError!void {
    return self.cmd.endCommandBuffer();
}

/// Starts a pass over the whole `extent`. Viewport and scissor are separate: see `pipeline.Graphics.DynamicState`.
pub fn beginRendering(self: CommandBuffer, pass: Pass) void {
    std.debug.assert(pass.colors.len <= max_colors);
    var colors: [max_colors]vk.RenderingAttachmentInfo = undefined;
    for (pass.colors, colors[0..pass.colors.len]) |attachment, *info|
        info.* = attachmentInfo(attachment, .color_attachment, .{ .average = true });
    const depth = if (pass.depth) |attachment| attachmentInfo(attachment, .depth_attachment, .{ .sample_zero = true }) else undefined;

    self.cmd.beginRendering(&.{
        .render_area = .{ .offset = .{ .x = 0, .y = 0 }, .extent = pass.extent },
        .layer_count = 1,
        .view_mask = 0,
        .color_attachment_count = @intCast(pass.colors.len),
        .p_color_attachments = &colors,
        .p_depth_attachment = if (pass.depth != null) &depth else null,
    });
}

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
    const region: vk.BufferCopy2 = .{ .src_offset = src.offset + src_offset, .dst_offset = dst.offset + dst_offset, .size = size };
    self.cmd.copyBuffer2(&.{
        .src_buffer = src.handle,
        .dst_buffer = dst.handle,
        .region_count = 1,
        .p_regions = @ptrCast(&region),
    });
}

/// Fills one mip level, every layer, from tightly packed texels at `offset` in `src`. The image must be in the layout
/// of `sync.ImageUse.transfer_dst`, and have one aspect: color, or depth alone.
pub fn copyBufferToImage(self: CommandBuffer, src: *const Buffer, offset: vk.DeviceSize, image: *const Image, mip: u32) void {
    const region: vk.BufferImageCopy2 = .{
        .buffer_offset = src.offset + offset,
        .buffer_row_length = 0,
        .buffer_image_height = 0,
        .image_subresource = .{
            .aspect_mask = image.range().aspect_mask,
            .mip_level = mip,
            .base_array_layer = 0,
            .layer_count = image.layers,
        },
        .image_offset = .{ .x = 0, .y = 0, .z = 0 },
        .image_extent = image.mipExtent(mip),
    };
    self.cmd.copyBufferToImage2(&.{
        .src_buffer = src.handle,
        .dst_image = image.handle,
        .dst_image_layout = sync.ImageUse.transfer_dst.layout(),
        .region_count = 1,
        .p_regions = @ptrCast(&region),
    });
}

/// Sets every 4-byte word of `buffer` to `value`. Its size must be a multiple of 4.
pub fn fill(self: CommandBuffer, buffer: *const Buffer, value: u32) void {
    std.debug.assert(buffer.size % 4 == 0);
    self.cmd.fillBuffer(buffer.handle, buffer.offset, buffer.size, value);
}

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

fn attachmentInfo(attachment: Attachment, use: sync.ImageUse, resolve: vk.ResolveModeFlags) vk.RenderingAttachmentInfo {
    return .{
        .image_view = attachment.view,
        .image_layout = use.layout(),
        .resolve_mode = if (attachment.resolve != .null) resolve else .{},
        .resolve_image_view = attachment.resolve,
        .resolve_image_layout = use.layout(),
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
