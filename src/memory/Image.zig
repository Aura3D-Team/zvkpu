//! A `VkImage`, its memory, and its format, extent and mip count.
//!
//! - Layouts are not tracked. A transition names the use before and after, as in
//!   `image.barrier(.sampled, .color_attachment)`, and `sync.ImageUse` holds the one table of layouts.
//! - With the descriptor heap, sampling needs no `VkImageView`. Attachments still do.
//! - Uploads: `vkCmdCopyBufferToImage2` from an upload buffer, or with `host_image_copy` the CPU writes the image
//!   directly.
//!
//! Watch out
//! - Check the format with `vkGetPhysicalDeviceFormatProperties2` before using it for storage or blending.
//! - Use `D32_SFLOAT` with reversed Z. sRGB textures use an `_SRGB` format, normal and roughness maps use `_UNORM`.
//! - Transient attachments (MSAA color, depth never read) should be `TRANSIENT_ATTACHMENT` with lazily allocated
//!   memory.

const Image = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Heap = @import("Heap.zig");
const sync = @import("../sync.zig");

const log = std.log.scoped(.zvkpu_image);

handle: vk.Image,
/// Covers every mip level and layer. `.null` when the usage allows no view, as for copy-only images.
view: vk.ImageView,
format: vk.Format,
extent: vk.Extent3D,
mip_levels: u32,
layers: u32,
samples: vk.SampleCountFlags,
allocation: Heap.Allocation,

/// What `init` makes.
pub const Options = struct {
    format: vk.Format,
    width: u32,
    height: u32 = 1,
    depth: u32 = 1,
    /// `mipCount` gives the full chain.
    mip_levels: u32 = 1,
    /// Six per cube.
    layers: u32 = 1,
    samples: vk.SampleCountFlags = .{ .@"1" = true },
    /// With `transient_attachment`, the memory is `Heap.Kind.transient`.
    usage: vk.ImageUsageFlags,
    view_type: vk.ImageViewType = .@"2d",
    /// Lets all queue families use it without ownership transfers. Some GPUs then skip their compression, so leave it
    /// off for render targets.
    shared: bool = false,
};

/// `error.ImageUnsupported` means the GPU cannot make such an image. The reason is in the log.
pub const Error = error{ImageUnsupported} ||
    Heap.Error ||
    vk.DeviceWrapper.CreateImageError ||
    vk.DeviceWrapper.BindImageMemoryError ||
    vk.DeviceWrapper.CreateImageViewError ||
    vk.InstanceWrapper.GetPhysicalDeviceImageFormatProperties2Error;

pub const WriteError = vk.DeviceWrapper.TransitionImageLayoutError || vk.DeviceWrapper.CopyMemoryToImageError;

/// The contents and the layout are undefined. The caller calls `deinit` with the same heap.
pub fn init(heap: *Heap, options: Options) Error!Image {
    const device = heap.device;
    const vkd = device.proxy();
    const info: vk.ImageCreateInfo = .{
        .flags = .{ .cube_compatible = options.view_type == .cube or options.view_type == .cube_array },
        .image_type = switch (options.view_type) {
            .@"1d", .@"1d_array" => .@"1d",
            .@"3d" => .@"3d",
            else => .@"2d",
        },
        .format = options.format,
        .extent = .{ .width = options.width, .height = options.height, .depth = options.depth },
        .mip_levels = options.mip_levels,
        .array_layers = options.layers,
        .samples = options.samples,
        .tiling = .optimal,
        .usage = options.usage,
        .sharing_mode = if (options.shared and heap.family_count > 1) .concurrent else .exclusive,
        .queue_family_index_count = heap.family_count,
        .p_queue_family_indices = &heap.families,
        .initial_layout = .undefined,
    };
    try checkSupport(device, &info);

    var dedicated = std.mem.zeroInit(vk.MemoryDedicatedRequirements, .{});
    var requirements: vk.MemoryRequirements2 = .{ .p_next = &dedicated, .memory_requirements = undefined };
    vkd.getDeviceImageMemoryRequirements(&.{ .p_create_info = &info, .plane_aspect = .{} }, &requirements);
    const alone = dedicated.requires_dedicated_allocation == .true or dedicated.prefers_dedicated_allocation == .true;

    const handle = try vkd.createImage(&info, null);
    errdefer vkd.destroyImage(handle, null);

    const kind: Heap.Kind = if (options.usage.transient_attachment) .transient else .gpu;
    const allocation = try heap.allocateImage(kind, handle, requirements.memory_requirements, alone);
    errdefer heap.free(allocation);
    try vkd.bindImageMemory(handle, allocation.block.memory, allocation.offset);

    return .{
        .handle = handle,
        .view = if (isViewable(options.usage)) try vkd.createImageView(&.{
            .image = handle,
            .view_type = options.view_type,
            .format = options.format,
            .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
            .subresource_range = wholeRange(options.format),
        }, null) else .null,
        .format = options.format,
        .extent = info.extent,
        .mip_levels = options.mip_levels,
        .layers = options.layers,
        .samples = options.samples,
        .allocation = allocation,
    };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *Image, heap: *Heap) void {
    const vkd = heap.device.proxy();
    vkd.destroyImageView(self.view, null);
    vkd.destroyImage(self.handle, null);
    heap.free(self.allocation);
    self.* = undefined;
}

/// A transition of every mip level and layer, with the aspect of the format. Give it to `sync.transition`. A new image
/// starts at `.undefined`.
pub fn barrier(self: *const Image, from: sync.ImageUse, to: sync.ImageUse) sync.ImageBarrier {
    return .{ .image = self.handle, .from = from, .to = to, .aspect = self.range().aspect_mask };
}

/// The size of mip level `mip`.
pub fn mipExtent(self: *const Image, mip: u32) vk.Extent3D {
    return .{
        .width = @max(1, self.extent.width >> @intCast(mip)),
        .height = @max(1, self.extent.height >> @intCast(mip)),
        .depth = @max(1, self.extent.depth >> @intCast(mip)),
    };
}

/// Which part of an image a view shows.
pub const ViewOptions = struct {
    view_type: vk.ImageViewType = .@"2d",
    first_mip: u32 = 0,
    /// Storage images take one level at a time.
    mips: u32 = 1,
    first_layer: u32 = 0,
    layers: u32 = 1,
    /// Null for all the format has. To sample a format with depth and stencil, name one of them.
    aspect: ?vk.ImageAspectFlags = null,
};

/// A view of a part of the image: one mip level to write from a compute shader, one face to draw into. `view` already
/// covers it all. The caller destroys it, before the image.
pub fn createView(
    self: *const Image,
    device: *const Device,
    options: ViewOptions,
) vk.DeviceWrapper.CreateImageViewError!vk.ImageView {
    return device.proxy().createImageView(&.{
        .image = self.handle,
        .view_type = options.view_type,
        .format = self.format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{
            .aspect_mask = options.aspect orelse self.range().aspect_mask,
            .base_mip_level = options.first_mip,
            .level_count = options.mips,
            .base_array_layer = options.first_layer,
            .layer_count = options.layers,
        },
    }, null);
}

/// Fills mip levels straight from CPU memory: no upload buffer, no command buffer, any thread. `levels` has the tightly
/// packed texels of each level, level 0 first, every layer of it. The image must be new, or the GPU done with it.
/// Afterwards it is ready for `sync.ImageUse.sampled`. Needs the usage `host_transfer` and `canWriteFromCpu`.
pub fn writeFromCpu(self: *const Image, device: *const Device, levels: []const []const u8) WriteError!void {
    const vkd = device.proxy();
    try vkd.transitionImageLayout(&.{self.cpuTransition(.undefined, .general)});
    for (levels, 0..) |texels, mip| {
        const region: vk.MemoryToImageCopy = .{
            .p_host_pointer = texels.ptr,
            .memory_row_length = 0,
            .memory_image_height = 0,
            .image_subresource = .{
                .aspect_mask = self.range().aspect_mask,
                .mip_level = @intCast(mip),
                .base_array_layer = 0,
                .layer_count = self.layers,
            },
            .image_offset = .{ .x = 0, .y = 0, .z = 0 },
            .image_extent = self.mipExtent(@intCast(mip)),
        };
        try vkd.copyMemoryToImage(&.{
            .dst_image = self.handle,
            .dst_image_layout = .general,
            .region_count = 1,
            .p_regions = @ptrCast(&region),
        });
    }
    // With unified layouts the image is already where shaders read it.
    const sampled = sync.ImageUse.sampled.layout(.of(device.capabilities));
    if (sampled != .general) try vkd.transitionImageLayout(&.{self.cpuTransition(.general, sampled)});
}

/// Whether `writeFromCpu` works for images of `format`. Otherwise use an upload buffer.
pub fn canWriteFromCpu(device: *const Device, format: vk.Format) bool {
    if (!device.capabilities.host_image_copy or !formatFeatures(device, format).host_image_transfer) return false;

    // The layout to end in must be one the CPU may transition to.
    var layouts: [64]vk.ImageLayout = undefined;
    var ignored: [64]vk.ImageLayout = undefined;
    var copy = std.mem.zeroInit(vk.PhysicalDeviceHostImageCopyProperties, .{
        .copy_src_layout_count = ignored.len,
        .p_copy_src_layouts = &ignored,
        .copy_dst_layout_count = layouts.len,
        .p_copy_dst_layouts = &layouts,
    });
    var properties: vk.PhysicalDeviceProperties2 = .{ .p_next = &copy, .properties = undefined };
    device.instance.getPhysicalDeviceProperties2(device.physical_device, &properties);
    return std.mem.findScalar(
        vk.ImageLayout,
        layouts[0..copy.copy_dst_layout_count],
        sync.ImageUse.sampled.layout(.of(device.capabilities)),
    ) != null;
}

/// Whether `CommandBuffer.generateMips` works for images of `format`. Integer, depth and compressed formats cannot.
pub fn canGenerateMips(device: *const Device, format: vk.Format) bool {
    const features = formatFeatures(device, format);
    return features.blit_src and features.blit_dst and features.sampled_image_filter_linear;
}

/// Every mip level and layer, for barriers and views.
pub fn range(self: *const Image) vk.ImageSubresourceRange {
    return wholeRange(self.format);
}

/// The number of mip levels down to 1x1.
pub fn mipCount(width: u32, height: u32, depth: u32) u32 {
    return @as(u32, std.math.log2_int(u32, @max(width, height, depth))) + 1;
}

/// What the GPU can do with a format in a normal (optimal tiling) image. Check `color_attachment_blend` before
/// blending.
pub fn formatFeatures(device: *const Device, format: vk.Format) vk.FormatFeatureFlags2 {
    var features: vk.FormatProperties3 = .{};
    var properties: vk.FormatProperties2 = .{ .p_next = &features, .format_properties = undefined };
    device.instance.getPhysicalDeviceFormatProperties2(device.physical_device, format, &properties);
    return features.optimal_tiling_features;
}

fn cpuTransition(self: *const Image, from: vk.ImageLayout, to: vk.ImageLayout) vk.HostImageLayoutTransitionInfo {
    return .{ .image = self.handle, .old_layout = from, .new_layout = to, .subresource_range = self.range() };
}

fn checkSupport(device: *const Device, info: *const vk.ImageCreateInfo) Error!void {
    var properties: vk.ImageFormatProperties2 = .{ .image_format_properties = undefined };
    device.instance.getPhysicalDeviceImageFormatProperties2(device.physical_device, &.{
        .format = info.format,
        .type = info.image_type,
        .tiling = info.tiling,
        .usage = info.usage,
        .flags = info.flags,
    }, &properties) catch |err| switch (err) {
        error.FormatNotSupported => {
            log.warn("{t} images do not support the usage {f}", .{ info.format, info.usage });
            return error.ImageUnsupported;
        },
        else => return err,
    };

    const limits = properties.image_format_properties;
    if (info.extent.width > limits.max_extent.width or
        info.extent.height > limits.max_extent.height or
        info.extent.depth > limits.max_extent.depth or
        info.mip_levels > limits.max_mip_levels or
        info.array_layers > limits.max_array_layers or
        !limits.sample_counts.contains(info.samples))
    {
        const max = limits.max_extent;
        log.warn("{t} image of {d}x{d}x{d}, {d} mips, {d} layers, samples {f} is too much", .{
            info.format,     info.extent.width, info.extent.height, info.extent.depth,
            info.mip_levels, info.array_layers, info.samples,
        });
        log.warn("the limits are {d}x{d}x{d}, {d} mips, {d} layers, samples {f}", .{
            max.width,             max.height,              max.depth,
            limits.max_mip_levels, limits.max_array_layers, limits.sample_counts,
        });
        return error.ImageUnsupported;
    }
}

fn isViewable(usage: vk.ImageUsageFlags) bool {
    return usage.sampled or usage.storage or usage.color_attachment or usage.depth_stencil_attachment or
        usage.input_attachment;
}

fn wholeRange(format: vk.Format) vk.ImageSubresourceRange {
    return .{
        .aspect_mask = switch (format) {
            .d16_unorm, .x8_d24_unorm_pack32, .d32_sfloat => .{ .depth = true },
            .d16_unorm_s8_uint, .d24_unorm_s8_uint, .d32_sfloat_s8_uint => .{ .depth = true, .stencil = true },
            .s8_uint => .{ .stencil = true },
            else => .{ .color = true },
        },
        .base_mip_level = 0,
        .level_count = vk.REMAINING_MIP_LEVELS,
        .base_array_layer = 0,
        .layer_count = vk.REMAINING_ARRAY_LAYERS,
    };
}
