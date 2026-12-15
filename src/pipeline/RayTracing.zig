//! Optional: ray tracing pipeline and its shader binding table (VK_KHR_ray_tracing_pipeline).
//!
//! Do ray queries first. They work inside any compute or fragment shader, need only `rt/AccelerationStructure.zig`,
//! and are enough for shadows, ambient occlusion and simple reflections. This file pays off when hits need many
//! different materials, as in path tracing.
//!
//! Build it in this order
//! 1. Shader groups: ray generation, miss, and hit (closest hit, any hit, intersection).
//! 2. `vkCreateRayTracingPipelinesKHR`. Keep the recursion depth at 1 and loop in the ray generation shader.
//! 3. The shader binding table: a buffer with the group handles. Its records can carry root pointers too.
//! 4. `vkCmdTraceRaysKHR`, or `vkCmdTraceRaysIndirect2KHR` when the GPU sets the size.
//!
//! Today's extras, each optional
//! - VK_EXT_ray_tracing_invocation_reorder: sorts rays by material before shading. Good for path tracing.
//! - VK_KHR_opacity_micromap: skips most any-hit calls on leaves and fences. Requires
//!   VK_KHR_device_address_commands.
//!
//! Watch out
//! - Three alignments apply to the table: `shaderGroupHandleSize`, `shaderGroupHandleAlignment` and
//!   `shaderGroupBaseAlignment`. Most first-time crashes come from mixing them up.
//!
//! In Aura3D (C++ 0.13)
//! - Nothing in Aura3D. New ground.
//!
//! Tools
//! - std: `std.mem.alignForward` for the three table alignments.
//! - Nsight Graphics shows the binding table contents. Free, not open source, Nvidia only.
//!
//! Links
//! - Guide: https://docs.vulkan.org/guide/latest/extensions/ray_tracing.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/raytracing.html
//! - Khronos tutorial: https://docs.vulkan.org/tutorial/latest/courses/18_Ray_tracing/00_Overview.html
//! - Invocation reorder: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_ray_tracing_invocation_reorder.html
//! - Opacity micromaps: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_opacity_micromap.html

const RayTracing = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Shader = @import("../Shader.zig");
const Buffer = @import("../memory/Buffer.zig");
const Heap = @import("../memory/Heap.zig");
const Cache = @import("Cache.zig");
const Layout = @import("Layout.zig");

handle: vk.Pipeline,
/// The shader binding table.
table: Buffer,
/// Where each kind of shader is in `table`. Indexed by `Section`.
regions: [section_count]vk.StridedDeviceAddressRegionKHR,
/// The size of the handle at the start of each record. The record's data follows.
handle_size: u32,

/// The four parts of the table, in order.
pub const Section = enum(u2) { ray_generation, miss, hit, callable };
const section_count = 4;

/// What runs when a ray meets a geometry. An instance's and a geometry's offset together choose the group.
pub const HitGroup = struct {
    closest_hit: ?Shader = null,
    /// Decides whether a hit counts, for example by reading a leaf texture's alpha. Runs often: avoid it.
    any_hit: ?Shader = null,
    /// Set only for shapes that are not triangles.
    intersection: ?Shader = null,
};

pub const Options = struct {
    ray_generation: Shader,
    miss: []const Shader = &.{},
    hit: []const HitGroup = &.{},
    callable: []const Shader = &.{},
    /// Used for creation only. Compile for the path that `Layout.uses_heap` says.
    layout: *const Layout,
    cache: ?*const Cache = null,
    /// 1 means that only the ray generation shader traces rays.
    max_recursion: u32 = 1,
    /// Bytes of your own data in every record, for example a root pointer per material. See `recordData`.
    record_data_size: u32 = 0,
};

pub const Error = error{
    RayTracingUnsupported,
    /// `max_recursion` or `record_data_size` is beyond the device's limits.
    RayTracingLimitExceeded,
} ||
    Heap.Error ||
    vk.DeviceWrapper.CreateShaderModuleError ||
    vk.DeviceWrapper.CreateRayTracingPipelinesKHRError ||
    vk.DeviceWrapper.GetRayTracingShaderGroupHandlesKHRError;

/// Compiles the shaders and builds the table. `allocator` is only used during the call. The caller calls `deinit` with
/// the same heap.
pub fn init(allocator: std.mem.Allocator, heap: *Heap, options: Options) Error!RayTracing {
    const device = heap.device;
    if (!device.capabilities.ray_tracing_pipeline) return error.RayTracingUnsupported;
    const limits = device.properties.ray_tracing_pipeline.?;
    if (options.max_recursion > limits.max_ray_recursion_depth) return error.RayTracingLimitExceeded;

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var builder: GroupBuilder = .{ .arena = arena };
    try builder.addGeneral(options.ray_generation);
    for (options.miss) |shader| try builder.addGeneral(shader);
    for (options.hit) |group| try builder.addHit(group);
    for (options.callable) |shader| try builder.addGeneral(shader);

    const pipeline = try createPipeline(arena, device, &builder, options);
    errdefer device.proxy().destroyPipeline(pipeline, null);

    // Records are aligned to one limit, and the start of each section to another.
    const stride = std.mem.alignForward(
        u64,
        limits.shader_group_handle_size + options.record_data_size,
        limits.shader_group_handle_alignment,
    );
    if (stride > limits.max_shader_group_stride) return error.RayTracingLimitExceeded;

    const counts = [section_count]usize{ 1, options.miss.len, options.hit.len, options.callable.len };
    var regions: [section_count]vk.StridedDeviceAddressRegionKHR = undefined;
    var table_size: u64 = 0;
    for (counts, &regions, 0..) |count, *region, i| {
        // The ray generation section has a single record, and Vulkan wants its size and stride to be equal.
        const section_stride = if (i == @backingInt(Section.ray_generation))
            std.mem.alignForward(u64, stride, limits.shader_group_base_alignment)
        else
            stride;
        region.* = .{ .stride = section_stride, .size = section_stride * count };
        table_size += std.mem.alignForward(u64, region.size, limits.shader_group_base_alignment);
    }

    const handle_size = limits.shader_group_handle_size;
    const handles = try arena.alloc(u8, builder.groups.items.len * handle_size);
    try device.proxy().getRayTracingShaderGroupHandlesKHR(
        pipeline,
        0,
        @intCast(builder.groups.items.len),
        handles.len,
        handles.ptr,
    );

    const table: Buffer = try .init(heap, .{
        .size = table_size,
        .kind = .upload,
        .alignment = limits.shader_group_base_alignment,
    });
    const bytes = table.mapped.?;
    @memset(bytes, 0);

    var group: usize = 0;
    var section_start: u64 = 0;
    for (counts, &regions) |count, *region| {
        // An address of 0 says that the section is empty.
        if (count == 0) continue;
        region.device_address = table.address + section_start;
        for (0..count) |record| {
            const at: usize = @intCast(section_start + record * region.stride);
            @memcpy(bytes[at..][0..handle_size], handles[group * handle_size ..][0..handle_size]);
            group += 1;
        }
        section_start += std.mem.alignForward(u64, region.size, limits.shader_group_base_alignment);
    }

    return .{ .handle = pipeline, .table = table, .regions = regions, .handle_size = handle_size };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *RayTracing, heap: *Heap) void {
    heap.device.proxy().destroyPipeline(self.handle, null);
    self.table.deinit(heap);
    self.* = undefined;
}

/// The data of one record, which its shaders see as `shaderRecordEXT`. At least `Options.record_data_size` bytes. Write
/// it before the GPU uses the table, and do not read it.
pub fn recordData(self: *const RayTracing, section: Section, index: u32) []u8 {
    const region = self.regions[@backingInt(section)];
    std.debug.assert(index * region.stride < region.size);
    const start: usize = @intCast(region.device_address - self.table.address + index * region.stride);
    return self.table.mapped.?[start..][self.handle_size..@intCast(region.stride)];
}

pub fn bind(self: *const RayTracing, cmd: vk.CommandBufferProxy) void {
    cmd.bindPipeline(.ray_tracing_khr, self.handle);
}

/// Runs the ray generation shader once per pixel. Bind it first.
pub fn trace(self: *const RayTracing, cmd: vk.CommandBufferProxy, width: u32, height: u32, depth: u32) void {
    cmd.traceRaysKHR(&self.regions[0], &self.regions[1], &self.regions[2], &self.regions[3], width, height, depth);
}

fn createPipeline(
    arena: std.mem.Allocator,
    device: *const Device,
    builder: *const GroupBuilder,
    options: Options,
) Error!vk.Pipeline {
    const stages: Shader.Stages = try .init(arena, device, builder.shaders.items);
    defer stages.deinit();

    const flags = options.layout.createFlags();
    const info: vk.RayTracingPipelineCreateInfoKHR = .{
        .p_next = if (options.layout.uses_heap) &flags else null,
        .stage_count = @intCast(stages.infos.len),
        .p_stages = stages.infos.ptr,
        .group_count = @intCast(builder.groups.items.len),
        .p_groups = builder.groups.items.ptr,
        .max_pipeline_ray_recursion_depth = options.max_recursion,
        .layout = options.layout.handle,
        .base_pipeline_index = -1,
    };
    var pipeline: vk.Pipeline = .null;
    const cache: vk.PipelineCache = if (options.cache) |cache| cache.handle else .null;
    _ = try device.proxy().createRayTracingPipelinesKHR(.null, cache, &.{info}, null, (&pipeline)[0..1]);
    return pipeline;
}

/// Collects the shaders, and the groups that refer to them by index.
const GroupBuilder = struct {
    arena: std.mem.Allocator,
    shaders: std.ArrayList(Shader) = .empty,
    groups: std.ArrayList(vk.RayTracingShaderGroupCreateInfoKHR) = .empty,

    fn addGeneral(self: *GroupBuilder, shader: Shader) std.mem.Allocator.Error!void {
        try self.groups.append(self.arena, .{
            .type = .general_khr,
            .general_shader = try self.addShader(shader),
            .closest_hit_shader = vk.SHADER_UNUSED_KHR,
            .any_hit_shader = vk.SHADER_UNUSED_KHR,
            .intersection_shader = vk.SHADER_UNUSED_KHR,
        });
    }

    fn addHit(self: *GroupBuilder, group: HitGroup) std.mem.Allocator.Error!void {
        try self.groups.append(self.arena, .{
            .type = if (group.intersection != null) .procedural_hit_group_khr else .triangles_hit_group_khr,
            .general_shader = vk.SHADER_UNUSED_KHR,
            .closest_hit_shader = try self.addShader(group.closest_hit),
            .any_hit_shader = try self.addShader(group.any_hit),
            .intersection_shader = try self.addShader(group.intersection),
        });
    }

    fn addShader(self: *GroupBuilder, maybe_shader: ?Shader) std.mem.Allocator.Error!u32 {
        const shader = maybe_shader orelse return vk.SHADER_UNUSED_KHR;
        try self.shaders.append(self.arena, shader);
        return @intCast(self.shaders.items.len - 1);
    }
};
