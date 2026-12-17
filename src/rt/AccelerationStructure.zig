//! The tree the GPU searches to find what a ray hits. Needs `Capabilities.acceleration_structure`.
//!
//! Two levels: a bottom level holds the triangles of one mesh, built once; a top level holds instances, each a
//! transform and a bottom level's `address`, rebuilt every frame. Builds run on the GPU:
//!
//! ```zig
//! const what: AccelerationStructure.Build = .{ .kind = .bottom, .geometries = &.{geometry}, .counts = &.{triangle_count} };
//! const sizes = AccelerationStructure.sizes(device, what);
//! var blas: AccelerationStructure = try .init(heap, .bottom, sizes.acceleration_structure_size);
//! var scratch = try AccelerationStructure.scratch(heap, sizes.build_scratch_size);
//! blas.build(cb.cmd, what, scratch.address);
//! sync.barrier(cb.cmd, .acceleration_structure_build, .acceleration_structure_build); // before the top level reads it
//! // free `scratch` once the queue passed this submission
//! ```
//!
//! A mesh that moves a little, such as a skinned character, is cheaper to `refit` than to build again. A mesh that never
//! changes takes about half the memory after compaction: see `Compaction`.
//!
//! Links
//! - Guide: https://docs.vulkan.org/guide/latest/extensions/ray_tracing.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/accelstructures.html
//! - Build best practices: https://developer.nvidia.com/blog/best-practices-for-using-nvidia-rtx-ray-tracing-updated/

const AccelerationStructure = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");
const Heap = @import("../memory/Heap.zig");
const Buffer = @import("../memory/Buffer.zig");
const sync = @import("../sync.zig");

/// The most geometries one build takes.
const max_geometries = 32;

handle: vk.AccelerationStructureKHR,
/// What a top level's instances and the shaders use to find it.
address: vk.DeviceAddress,
kind: Kind,
/// Its memory.
buffer: Buffer,

pub const Kind = enum {
    /// Triangles, or boxes.
    bottom,
    /// Instances of bottom levels.
    top,

    fn vkType(kind: Kind) vk.AccelerationStructureTypeKHR {
        return switch (kind) {
            .bottom => .bottom_level_khr,
            .top => .top_level_khr,
        };
    }
};

/// One entry of a top level's instance buffer.
pub const Instance = vk.AccelerationStructureInstanceKHR;

comptime {
    std.debug.assert(@sizeOf(Instance) == 64);
}

/// What one build reads.
pub const Build = struct {
    kind: Kind,
    /// From `triangles` or `boxes` for a bottom level, one `instances` for a top level. They and the memory they point to must
    /// live until the GPU finished the build.
    geometries: []const vk.AccelerationStructureGeometryKHR,
    /// The triangles, boxes or instances of each geometry.
    counts: []const u32,
    /// Null: fast to trace for a bottom level, fast to build for a top level, which is rebuilt every frame. `refit` needs
    /// `allow_update_khr`, and `Compaction` needs `allow_compaction_khr`.
    flags: ?vk.BuildAccelerationStructureFlagsKHR = null,

    fn geometryInfo(self: Build) vk.AccelerationStructureBuildGeometryInfoKHR {
        std.debug.assert(self.geometries.len == self.counts.len and self.geometries.len <= max_geometries);
        return .{
            .type = self.kind.vkType(),
            .flags = self.flags orelse switch (self.kind) {
                .bottom => .{ .prefer_fast_trace_khr = true },
                .top => .{ .prefer_fast_build_khr = true },
            },
            .mode = .build_khr,
            .geometry_count = @intCast(self.geometries.len),
            .p_geometries = self.geometries.ptr,
            .scratch_data = .{ .device_address = 0 },
        };
    }
};

/// Copies finished structures into ones of the size they really need, which the GPU only knows after the build:
///
/// 1. Build with `allow_compaction_khr`, then `record` in the same command buffer.
/// 2. Once the queue passed it, `read` the sizes and make a new, smaller structure for each.
/// 3. `compactInto` in a later command buffer. Use the new one from then on: its address differs.
pub const Compaction = struct {
    pool: vk.QueryPool,
    capacity: u32,
    device: vk.DeviceProxy,

    /// For up to `capacity` structures at once. The caller calls `deinit`.
    pub fn init(device: *const Device, capacity: u32) vk.DeviceWrapper.CreateQueryPoolError!Compaction {
        const vkd = device.proxy();
        return .{
            .pool = try vkd.createQueryPool(&.{
                .query_type = .acceleration_structure_compacted_size_khr,
                .query_count = capacity,
            }, null),
            .capacity = capacity,
            .device = vkd,
        };
    }

    pub fn deinit(self: *Compaction) void {
        self.device.destroyQueryPool(self.pool, null);
        self.* = undefined;
    }

    /// Asks for the compacted sizes of `structures`, which were just built. Includes the barrier after the builds. The
    /// GPU must be done with the previous `record`.
    pub fn record(self: *Compaction, cmd: vk.CommandBufferProxy, structures: []const AccelerationStructure) void {
        std.debug.assert(structures.len <= self.capacity);
        self.device.resetQueryPool(self.pool, 0, self.capacity);
        sync.barrier(cmd, .acceleration_structure_build, .acceleration_structure_build);
        for (structures, 0..) |structure, i| cmd.writeAccelerationStructuresPropertiesKHR(
            &.{structure.handle},
            .acceleration_structure_compacted_size_khr,
            self.pool,
            @intCast(i),
        );
    }

    /// The sizes, in the order of `record`. Waits for them, so call it once the queue passed that submission.
    pub fn read(self: *const Compaction, out: []vk.DeviceSize) vk.DeviceWrapper.GetQueryPoolResultsError!void {
        std.debug.assert(out.len > 0 and out.len <= self.capacity);
        _ = try self.device.getQueryPoolResults(
            self.pool,
            0,
            @intCast(out.len),
            out.len * @sizeOf(vk.DeviceSize),
            out.ptr,
            @sizeOf(vk.DeviceSize),
            .{ .@"64" = true, .wait = true },
        );
    }
};

pub const Error = Heap.Error || vk.DeviceWrapper.CreateAccelerationStructureKHRError;

/// An empty structure of `size` bytes: `sizes(...).acceleration_structure_size`. The caller calls `deinit` with the
/// same heap.
pub fn init(heap: *Heap, kind: Kind, size: vk.DeviceSize) Error!AccelerationStructure {
    // A structure must start at a multiple of 256 in its buffer, and buffers already do.
    var buffer: Buffer = try .init(heap, .{ .size = size });
    errdefer buffer.deinit(heap);
    const vkd = heap.device.proxy();
    const handle = try vkd.createAccelerationStructureKHR(&.{
        .buffer = buffer.handle,
        .offset = buffer.offset,
        .size = size,
        .type = kind.vkType(),
    }, null);
    return .{
        .handle = handle,
        .address = vkd.getAccelerationStructureDeviceAddressKHR(&.{ .acceleration_structure = handle }),
        .kind = kind,
        .buffer = buffer,
    };
}

/// The GPU must be done with it: see `Queue.isDone`.
pub fn deinit(self: *AccelerationStructure, heap: *Heap) void {
    heap.device.proxy().destroyAccelerationStructureKHR(self.handle, null);
    self.buffer.deinit(heap);
    self.* = undefined;
}

/// How much memory `build` needs: for the structure, and for scratch.
pub fn sizes(device: *const Device, what: Build) vk.AccelerationStructureBuildSizesInfoKHR {
    const info = what.geometryInfo();
    var result: vk.AccelerationStructureBuildSizesInfoKHR = .{
        .acceleration_structure_size = 0,
        .update_scratch_size = 0,
        .build_scratch_size = 0,
    };
    device.proxy().getAccelerationStructureBuildSizesKHR(.device_khr, &info, what.counts.ptr, &result);
    return result;
}

/// Scratch memory of `size` bytes for a build, aligned as the device requires. Free it with `deinit` on the same
/// heap once the GPU finished the build.
pub fn scratch(heap: *Heap, size: vk.DeviceSize) Heap.Error!Buffer {
    const alignment = heap.device.properties.acceleration_structure.?.min_acceleration_structure_scratch_offset_alignment;
    return .init(heap, .{ .size = size, .alignment = @max(256, alignment) });
}

/// Records the build. `build` must be what `sizes` was asked about, or smaller. Follow it with a barrier from
/// `sync.Scope.acceleration_structure_build` to whatever reads the structure.
pub fn build(self: *const AccelerationStructure, cmd: vk.CommandBufferProxy, what: Build, scratch_address: vk.DeviceAddress) void {
    self.recordBuild(cmd, what, scratch_address, .build_khr);
}

/// Moves the existing tree to new vertices, boxes or instances, in place. Much cheaper than `build`, but tracing slows
/// down as things move away from where they were built, so build again now and then. `what` must be as in `build`,
/// with the same counts and with `allow_update_khr`; only the data may differ. Needs `update_scratch_size` of scratch.
pub fn refit(self: *const AccelerationStructure, cmd: vk.CommandBufferProxy, what: Build, scratch_address: vk.DeviceAddress) void {
    std.debug.assert(what.flags != null and what.flags.?.allow_update_khr);
    self.recordBuild(cmd, what, scratch_address, .update_khr);
}

/// Copies into `target`, made with the size from `Compaction.read`. Follow it with the same barrier as a build.
pub fn compactInto(self: *const AccelerationStructure, cmd: vk.CommandBufferProxy, target: *const AccelerationStructure) void {
    std.debug.assert(self.kind == target.kind);
    cmd.copyAccelerationStructureKHR(&.{ .src = self.handle, .dst = target.handle, .mode = .compact_khr });
}

/// Triangles with `f32` x, y, z positions and `u32` indices, both read through GPU addresses. Opaque: no any-hit
/// shader runs for them.
pub fn triangles(
    vertices: vk.DeviceAddress,
    vertex_count: u32,
    stride: vk.DeviceSize,
    indices: vk.DeviceAddress,
) vk.AccelerationStructureGeometryKHR {
    std.debug.assert(vertex_count > 0);
    return .{
        .geometry_type = .triangles_khr,
        .geometry = .{ .triangles = .{
            .vertex_format = .r32g32b32_sfloat,
            .vertex_data = .{ .device_address = vertices },
            .vertex_stride = stride,
            .max_vertex = vertex_count - 1,
            .index_type = .uint32,
            .index_data = .{ .device_address = indices },
            .transform_data = .{ .device_address = 0 },
        } },
        .flags = .{ .opaque_khr = true },
    };
}

/// The `vk.AabbPositionsKHR`s at `address`, `stride` bytes apart, both multiples of 8. An intersection shader decides
/// what a ray hits inside each box: spheres, voxels, curves. Opaque, like `triangles`.
pub fn boxes(address: vk.DeviceAddress, stride: vk.DeviceSize) vk.AccelerationStructureGeometryKHR {
    std.debug.assert(address % 8 == 0 and stride % 8 == 0);
    return .{
        .geometry_type = .aabbs_khr,
        .geometry = .{ .aabbs = .{ .data = .{ .device_address = address }, .stride = stride } },
        .flags = .{ .opaque_khr = true },
    };
}

/// The `Instance`s at `address`, for a top level. The address must be a multiple of 16.
pub fn instances(address: vk.DeviceAddress) vk.AccelerationStructureGeometryKHR {
    std.debug.assert(address % 16 == 0);
    return .{
        .geometry_type = .instances_khr,
        .geometry = .{ .instances = .{ .array_of_pointers = .false, .data = .{ .device_address = address } } },
    };
}

fn recordBuild(
    self: *const AccelerationStructure,
    cmd: vk.CommandBufferProxy,
    what: Build,
    scratch_address: vk.DeviceAddress,
    mode: vk.BuildAccelerationStructureModeKHR,
) void {
    std.debug.assert(what.kind == self.kind);
    var info = what.geometryInfo();
    info.mode = mode;
    if (mode == .update_khr) info.src_acceleration_structure = self.handle;
    info.dst_acceleration_structure = self.handle;
    info.scratch_data = .{ .device_address = scratch_address };

    var ranges: [max_geometries]vk.AccelerationStructureBuildRangeInfoKHR = undefined;
    for (what.counts, ranges[0..what.counts.len]) |count, *range|
        range.* = .{ .primitive_count = count, .primitive_offset = 0, .first_vertex = 0, .transform_offset = 0 };
    const all_ranges: [*]const vk.AccelerationStructureBuildRangeInfoKHR = &ranges;
    cmd.buildAccelerationStructuresKHR(&.{info}, &.{all_ranges});
}
