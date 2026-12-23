//! What `Graphics` and `Mesh` share: everything after the vertices exist. Use those two. This file has the types of
//! their options.

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Shader = @import("../Shader.zig");
const Cache = @import("Cache.zig");
const Layout = @import("Layout.zig");

/// What graphics and mesh pipelines share.
pub const Options = struct {
    /// Used for creation only. Compile for the path that `Layout.uses_heap` says.
    layout: *const Layout,
    cache: ?*const Cache = null,
    /// The color attachments, in the order of `vkCmdBeginRendering`. Empty for a depth-only pass.
    colors: []const ColorTarget = &.{},
    depth_format: vk.Format = .undefined,
    stencil_format: vk.Format = .undefined,
    samples: vk.SampleCountFlags = .{ .@"1" = true },
    /// With MSAA, turns the alpha of the first color into coverage. For leaves and fences.
    alpha_to_coverage: bool = false,
    /// `.line` needs the `fill_mode_non_solid` capability.
    polygon_mode: vk.PolygonMode = .fill,
    /// One bit per view, for multiview rendering.
    view_mask: u32 = 0,
};

/// One color attachment, and how the pipeline writes to it.
pub const ColorTarget = struct {
    format: vk.Format,
    /// Null overwrites. Targets may only differ with the `independent_blend` capability.
    blend: ?Blend = null,
    write: vk.ColorComponentFlags = .{ .r = true, .g = true, .b = true, .a = true },
};

/// result = source * source factor (op) destination * destination factor
pub const Blend = struct {
    color: Equation,
    alpha: Equation,

    /// How the source and the destination make one result.
    pub const Equation = struct {
        source: vk.BlendFactor,
        destination: vk.BlendFactor,
        op: vk.BlendOp = .add,
    };

    /// For colors that were not multiplied by their alpha.
    pub const alpha_blend: Blend = .{
        .color = .{ .source = .src_alpha, .destination = .one_minus_src_alpha },
        .alpha = .{ .source = .one, .destination = .one_minus_src_alpha },
    };
    /// For colors already multiplied by their alpha. Filters and composes better than `alpha_blend`.
    pub const premultiplied: Blend = .{
        .color = .{ .source = .one, .destination = .one_minus_src_alpha },
        .alpha = .{ .source = .one, .destination = .one_minus_src_alpha },
    };
    /// Adds light: fire, glow.
    pub const additive: Blend = .{
        .color = .{ .source = .one, .destination = .one },
        .alpha = .{ .source = .one, .destination = .one },
    };
};

/// State that changes without a new pipeline. A new command buffer has none of it, so call `apply` once before the
/// first draw. After that, the single `vkCmdSet...` calls are enough.
pub const DynamicState = struct {
    viewport: vk.Viewport,
    scissor: vk.Rect2D,
    cull_mode: vk.CullModeFlags = .{ .back = true },
    front_face: vk.FrontFace = .counter_clockwise,
    depth_test: bool = false,
    depth_write: bool = false,
    /// For reversed Z: clear to 0, nearer is greater.
    depth_compare: vk.CompareOp = .greater,
    /// Pushes depth away from the camera, for shadow maps.
    depth_bias: ?DepthBias = null,

    /// The bias is `constant`, plus `slope` times how steep the triangle is.
    pub const DepthBias = struct { constant: f32, slope: f32 };

    /// Covers the whole target, with Y up: the viewport height is negative, so projection matrices need no flip.
    pub fn covering(extent: vk.Extent2D) DynamicState {
        const height: f32 = @floatFromInt(extent.height);
        return .{
            .viewport = .{
                .x = 0,
                .y = height,
                .width = @floatFromInt(extent.width),
                .height = -height,
                .min_depth = 0,
                .max_depth = 1,
            },
            .scissor = .{ .offset = .{ .x = 0, .y = 0 }, .extent = extent },
        };
    }

    /// Sets all of it.
    pub fn apply(self: DynamicState, cmd: vk.CommandBufferProxy) void {
        cmd.setViewportWithCount(&.{self.viewport});
        cmd.setScissorWithCount(&.{self.scissor});
        cmd.setCullMode(self.cull_mode);
        cmd.setFrontFace(self.front_face);
        cmd.setDepthTestEnable(.fromBool(self.depth_test));
        cmd.setDepthWriteEnable(.fromBool(self.depth_write));
        cmd.setDepthCompareOp(self.depth_compare);
        cmd.setDepthBiasEnable(.fromBool(self.depth_bias != null));
        const bias = self.depth_bias orelse DepthBias{ .constant = 0, .slope = 0 };
        cmd.setDepthBias(bias.constant, 0, bias.slope);
    }
};

pub const Error = error{
    /// An option needs a capability that is off. The log says which.
    CapabilityMissing,
} ||
    std.mem.Allocator.Error ||
    vk.DeviceWrapper.CreateShaderModuleError ||
    vk.DeviceWrapper.CreateGraphicsPipelinesError;

const log = std.log.scoped(.zvkpu_pipeline);

/// What the dynamic state of every pipeline covers. `Graphics` adds the topology.
const dynamic_states = [_]vk.DynamicState{
    .viewport_with_count, .scissor_with_count, .cull_mode,        .front_face,
    .depth_test_enable,   .depth_write_enable, .depth_compare_op, .depth_bias_enable,
    .depth_bias,
};

/// `topology` is null for mesh shaders, which have no vertex input. `allocator` is only used during the call.
pub fn create(
    allocator: std.mem.Allocator,
    device: *const Device,
    shaders: []const Shader,
    topology: ?vk.PrimitiveTopology,
    options: Options,
) Error!vk.Pipeline {
    try checkCapabilities(device, options);

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stages: Shader.Stages = try .init(arena, device, shaders);
    defer stages.deinit();

    const formats = try arena.alloc(vk.Format, options.colors.len);
    const blends = try arena.alloc(vk.PipelineColorBlendAttachmentState, options.colors.len);
    for (options.colors, formats, blends) |color, *format, *blend| {
        format.* = color.format;
        blend.* = attachmentBlend(color);
    }

    const flags = options.layout.createFlags();
    const rendering: vk.PipelineRenderingCreateInfo = .{
        .p_next = if (options.layout.uses_heap) &flags else null,
        .view_mask = options.view_mask,
        .color_attachment_count = @intCast(formats.len),
        .p_color_attachment_formats = formats.ptr,
        .depth_attachment_format = options.depth_format,
        .stencil_attachment_format = options.stencil_format,
    };

    const no_stencil: vk.StencilOpState = .{
        .fail_op = .keep,
        .pass_op = .keep,
        .depth_fail_op = .keep,
        .compare_op = .always,
        .compare_mask = 0,
        .write_mask = 0,
        .reference = 0,
    };
    const with_topology = dynamic_states ++ [_]vk.DynamicState{.primitive_topology};
    const dynamic: []const vk.DynamicState = if (topology != null) &with_topology else &dynamic_states;

    // Values named in `dynamic_states` are ignored here. Vulkan still wants them initialized.
    const info: vk.GraphicsPipelineCreateInfo = .{
        .p_next = &rendering,
        .stage_count = @intCast(stages.infos.len),
        .p_stages = stages.infos.ptr,
        .p_vertex_input_state = if (topology != null) &.{} else null,
        .p_input_assembly_state = if (topology) |class|
            &.{ .topology = class, .primitive_restart_enable = .false }
        else
            null,
        .p_viewport_state = &.{},
        .p_rasterization_state = &.{
            .depth_clamp_enable = .false,
            .rasterizer_discard_enable = .false,
            .polygon_mode = options.polygon_mode,
            .front_face = .counter_clockwise,
            .depth_bias_enable = .false,
            .depth_bias_constant_factor = 0,
            .depth_bias_clamp = 0,
            .depth_bias_slope_factor = 0,
            .line_width = 1,
        },
        .p_multisample_state = &.{
            .rasterization_samples = options.samples,
            .sample_shading_enable = .false,
            .min_sample_shading = 0,
            .alpha_to_coverage_enable = .fromBool(options.alpha_to_coverage),
            .alpha_to_one_enable = .false,
        },
        .p_depth_stencil_state = &.{
            .depth_test_enable = .false,
            .depth_write_enable = .false,
            .depth_compare_op = .always,
            .depth_bounds_test_enable = .false,
            .stencil_test_enable = .false,
            .front = no_stencil,
            .back = no_stencil,
            .min_depth_bounds = 0,
            .max_depth_bounds = 1,
        },
        .p_color_blend_state = &.{
            .logic_op_enable = .false,
            .logic_op = .copy,
            .attachment_count = @intCast(blends.len),
            .p_attachments = blends.ptr,
            .blend_constants = @splat(0),
        },
        .p_dynamic_state = &.{
            .dynamic_state_count = @intCast(dynamic.len),
            .p_dynamic_states = dynamic.ptr,
        },
        .layout = options.layout.handle,
        .subpass = 0,
        .base_pipeline_index = -1,
    };

    var pipeline: vk.Pipeline = .null;
    const cache: vk.PipelineCache = if (options.cache) |cache| cache.handle else .null;
    _ = try device.proxy().createGraphicsPipelines(cache, &.{info}, null, (&pipeline)[0..1]);
    return pipeline;
}

fn checkCapabilities(device: *const Device, options: Options) error{CapabilityMissing}!void {
    if (options.polygon_mode != .fill and !device.capabilities.fill_mode_non_solid) {
        log.warn("polygon mode {t} needs fill_mode_non_solid", .{options.polygon_mode});
        return error.CapabilityMissing;
    }
    if (device.capabilities.independent_blend) return;
    for (options.colors) |color| {
        if (std.meta.eql(color.blend, options.colors[0].blend) and color.write == options.colors[0].write) continue;
        log.warn("color targets with different blending need independent_blend", .{});
        return error.CapabilityMissing;
    }
}

fn attachmentBlend(color: ColorTarget) vk.PipelineColorBlendAttachmentState {
    const overwrite: Blend = .{
        .color = .{ .source = .one, .destination = .zero },
        .alpha = .{ .source = .one, .destination = .zero },
    };
    const blend = color.blend orelse overwrite;
    return .{
        .blend_enable = .fromBool(color.blend != null),
        .src_color_blend_factor = blend.color.source,
        .dst_color_blend_factor = blend.color.destination,
        .color_blend_op = blend.color.op,
        .src_alpha_blend_factor = blend.alpha.source,
        .dst_alpha_blend_factor = blend.alpha.destination,
        .alpha_blend_op = blend.alpha.op,
        .color_write_mask = color.write,
    };
}
