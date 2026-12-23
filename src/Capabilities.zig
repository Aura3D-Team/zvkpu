//! What an adapter can do, as a plain struct of bools: the one place that turns a pile of extension names into answers
//! the rest of the code can ask. The limits are in `Adapter.Properties`.

const Capabilities = @This();

const std = @import("std");
const vk = @import("vulkan");
const Instance = @import("Instance.zig");

const extension = vk.device_extensions;

/// The device runs Vulkan 1.4 or newer, so its core functions may be called.
vulkan14: bool = false,

// Core features that a driver may lack.
sampler_anisotropy: bool = false,
/// Samplers may return the minimum or maximum of the texels, for depth pyramids.
sampler_filter_minmax: bool = false,
/// More than one draw per `vkCmdDrawIndirect`.
multi_draw_indirect: bool = false,
/// Without it, `first_instance` must be 0 in indirect draws.
draw_indirect_first_instance: bool = false,
/// Color targets of one pipeline may blend differently.
independent_blend: bool = false,
/// Wireframe.
fill_mode_non_solid: bool = false,
/// Shaders may read the draw index, base vertex and base instance.
shader_draw_parameters: bool = false,
/// Fragment shaders may write buffers and storage images.
fragment_stores: bool = false,
maintenance5: bool = false,
host_image_copy: bool = false,

// Shader resources and commands.
descriptor_heap: bool = false,
device_address_commands: bool = false,
unified_image_layouts: bool = false,
device_generated_commands: bool = false,
/// A pass may mix inline commands and secondary command buffers.
maintenance7: bool = false,
pipeline_binary: bool = false,

// Geometry and rays.
mesh_shader: bool = false,
acceleration_structure: bool = false,
ray_query: bool = false,

// Diagnostics.
memory_budget: bool = false,
calibrated_timestamps: bool = false,
device_fault: bool = false,
/// Object names and command labels reach the driver and the tools: see `debug.zig`. `Instance.Options` turns it on.
debug_utils: bool = false,

// Presentation. `Device` turns all of these off when it has no surface.
swapchain: bool = false,
/// Present fences: with them `Swapchain` never waits for the GPU when the window changes.
swapchain_maintenance1: bool = false,
present_id2: bool = false,
present_wait2: bool = false,
present_timing: bool = false,
fifo_latest_ready: bool = false,

/// Something zvkpu cannot run without, and the error `Device.init` returns when it is absent.
pub const Requirement = struct {
    /// For the log. A Vulkan feature, an extension, or a short description.
    name: []const u8,
    err: Error,

    pub const Error = error{
        /// The adapter does not support Vulkan 1.3.
        Vulkan13Unsupported,
        /// The adapter does not support buffer device address.
        BufferDeviceAddressUnsupported,
        /// The adapter lacks one of the descriptor indexing features of the bindless tables.
        DescriptorIndexingUnsupported,
        /// The adapter lacks another feature of the modern tier. Its name is in the log.
        RequiredFeatureUnsupported,
        /// No queue family both draws and computes.
        GraphicsQueueUnsupported,
        /// The adapter cannot present to the surface.
        PresentUnsupported,
    };
};

/// A core feature zvkpu always enables. `part` is a field of `FeatureChain`.
const Required = struct { part: []const u8, feature: []const u8, err: Requirement.Error };

const indexing = error.DescriptorIndexingUnsupported;
const other = error.RequiredFeatureUnsupported;

const required_features = [_]Required{
    .{ .part = "v12", .feature = "buffer_device_address", .err = error.BufferDeviceAddressUnsupported },

    .{ .part = "v12", .feature = "runtime_descriptor_array", .err = indexing },
    .{ .part = "v12", .feature = "descriptor_binding_partially_bound", .err = indexing },
    .{ .part = "v12", .feature = "shader_sampled_image_array_non_uniform_indexing", .err = indexing },
    .{ .part = "v12", .feature = "descriptor_binding_sampled_image_update_after_bind", .err = indexing },
    .{ .part = "v12", .feature = "descriptor_binding_storage_image_update_after_bind", .err = indexing },
    // Lets the bindless table take new entries while earlier frames that use it still run.
    .{ .part = "v12", .feature = "descriptor_binding_update_unused_while_pending", .err = indexing },
    // The plain form of indexing, with an index that is the same for the whole draw. Non-uniform does not include it.
    .{ .part = "core", .feature = "shader_sampled_image_array_dynamic_indexing", .err = indexing },
    .{ .part = "core", .feature = "shader_storage_image_array_dynamic_indexing", .err = indexing },

    .{ .part = "v13", .feature = "dynamic_rendering", .err = other },
    .{ .part = "v13", .feature = "synchronization_2", .err = other },
    // Shader compilers targeting 1.3 write workgroup sizes in a form that needs it.
    .{ .part = "v13", .feature = "maintenance_4", .err = other },
    .{ .part = "v12", .feature = "timeline_semaphore", .err = other },
    .{ .part = "v12", .feature = "host_query_reset", .err = other },
    .{ .part = "v12", .feature = "scalar_block_layout", .err = other },
    .{ .part = "v12", .feature = "draw_indirect_count", .err = other },
    .{ .part = "core", .feature = "shader_int_64", .err = other },
};

/// An optional core feature. `name` is a field of `Capabilities`, `part` one of `FeatureChain`.
const CoreFeature = struct { name: []const u8, part: []const u8, feature: []const u8 };

const core_features = [_]CoreFeature{
    .{ .name = "sampler_anisotropy", .part = "core", .feature = "sampler_anisotropy" },
    .{ .name = "sampler_filter_minmax", .part = "v12", .feature = "sampler_filter_minmax" },
    .{ .name = "multi_draw_indirect", .part = "core", .feature = "multi_draw_indirect" },
    .{ .name = "draw_indirect_first_instance", .part = "core", .feature = "draw_indirect_first_instance" },
    .{ .name = "independent_blend", .part = "core", .feature = "independent_blend" },
    .{ .name = "fill_mode_non_solid", .part = "core", .feature = "fill_mode_non_solid" },
    .{ .name = "shader_draw_parameters", .part = "v11", .feature = "shader_draw_parameters" },
    .{ .name = "fragment_stores", .part = "core", .feature = "fragment_stores_and_atomics" },
    .{ .name = "maintenance5", .part = "v14", .feature = "maintenance_5" },
    .{ .name = "host_image_copy", .part = "v14", .feature = "host_image_copy" },
};

/// An optional extension.
const Extension = struct {
    /// A field of `Capabilities`, and of `FeatureChain` when `features` is not empty.
    name: []const u8,
    /// Enabled together. All of them must be listed.
    extensions: []const [:0]const u8,
    /// The bools of its feature struct that must be true. They are also the ones enabled.
    features: []const []const u8 = &.{},
    /// Other fields of `Capabilities` it depends on. Their rows come first.
    needs: []const []const u8 = &.{},
    /// A field of `Instance.Enabled` it depends on.
    needs_instance: ?[]const u8 = null,
};

/// The dependencies come from the `depends` attributes of vk.xml.
const extensions = [_]Extension{
    .{
        .name = "descriptor_heap",
        .extensions = &.{extension.ext_descriptor_heap.name},
        .features = &.{"descriptor_heap"},
        .needs = &.{"maintenance5"},
    },
    .{
        .name = "device_address_commands",
        .extensions = &.{extension.khr_device_address_commands.name},
        .features = &.{"device_address_commands"},
    },
    .{
        .name = "unified_image_layouts",
        .extensions = &.{extension.khr_unified_image_layouts.name},
        .features = &.{"unified_image_layouts"},
    },
    .{
        .name = "device_generated_commands",
        .extensions = &.{extension.ext_device_generated_commands.name},
        .features = &.{"device_generated_commands"},
    },
    .{
        .name = "maintenance7",
        .extensions = &.{extension.khr_maintenance_7.name},
        .features = &.{"maintenance_7"},
    },
    .{
        .name = "pipeline_binary",
        .extensions = &.{extension.khr_pipeline_binary.name},
        .features = &.{"pipeline_binaries"},
        .needs = &.{"maintenance5"},
    },
    .{
        .name = "mesh_shader",
        .extensions = &.{extension.ext_mesh_shader.name},
        .features = &.{ "mesh_shader", "task_shader" },
    },
    .{
        .name = "acceleration_structure",
        .extensions = &.{ extension.khr_acceleration_structure.name, extension.khr_deferred_host_operations.name },
        .features = &.{"acceleration_structure"},
    },
    .{
        .name = "ray_query",
        .extensions = &.{extension.khr_ray_query.name},
        .features = &.{"ray_query"},
        .needs = &.{"acceleration_structure"},
    },
    .{ .name = "memory_budget", .extensions = &.{extension.ext_memory_budget.name} },
    .{ .name = "calibrated_timestamps", .extensions = &.{extension.khr_calibrated_timestamps.name} },
    .{
        .name = "device_fault",
        .extensions = &.{extension.khr_device_fault.name},
        .features = &.{"device_fault"},
    },
    // It belongs to the instance, so there is no device extension to enable.
    .{ .name = "debug_utils", .extensions = &.{}, .needs_instance = "debug_utils" },
    .{ .name = "swapchain", .extensions = &.{extension.khr_swapchain.name} },
    .{
        .name = "swapchain_maintenance1",
        .extensions = &.{extension.khr_swapchain_maintenance_1.name},
        .features = &.{"swapchain_maintenance_1"},
        .needs = &.{"swapchain"},
        .needs_instance = "surface_maintenance1",
    },
    .{
        .name = "present_id2",
        .extensions = &.{extension.khr_present_id_2.name},
        .features = &.{"present_id_2"},
        .needs = &.{"swapchain"},
        .needs_instance = "surface_capabilities2",
    },
    .{
        .name = "present_wait2",
        .extensions = &.{extension.khr_present_wait_2.name},
        .features = &.{"present_wait_2"},
        .needs = &.{"present_id2"},
    },
    .{
        .name = "present_timing",
        .extensions = &.{extension.ext_present_timing.name},
        .features = &.{"present_timing"},
        .needs = &.{ "present_id2", "calibrated_timestamps" },
    },
    .{
        .name = "fifo_latest_ready",
        .extensions = &.{extension.khr_present_mode_fifo_latest_ready.name},
        .features = &.{"present_mode_fifo_latest_ready"},
        .needs = &.{"swapchain"},
    },
};

/// What might work, judging only by the version and the extension names. `confirmedBy` settles it.
pub fn candidates(
    version: vk.Version,
    instance_enabled: Instance.Enabled,
    listed: []const vk.ExtensionProperties,
) Capabilities {
    var self: Capabilities = .{ .vulkan14 = version.toU32() >= vk.API_VERSION_1_4.toU32() };
    inline for (core_features) |row| @field(self, row.name) = true;
    inline for (extensions) |row| {
        const instance_ready = if (row.needs_instance) |field| @field(instance_enabled, field) else true;
        @field(self, row.name) = instance_ready and for (row.extensions) |name| {
            if (!isListed(listed, name)) break false;
        } else true;
    }
    self.dropUnmet();
    return self;
}

/// Keeps only the candidates whose feature bools the driver reported as true.
pub fn confirmedBy(self: Capabilities, supported: *const FeatureChain) Capabilities {
    var result = self;
    inline for (core_features) |row| {
        if (!supported.has(row.part, row.feature)) @field(result, row.name) = false;
    }
    inline for (extensions) |row| {
        inline for (row.features) |feature| {
            if (!supported.has(row.name, feature)) @field(result, row.name) = false;
        }
    }
    result.dropUnmet();
    return result;
}

/// Keeps only what `supported` has too, and drops whatever depended on the rest.
pub fn limitedTo(self: Capabilities, supported: Capabilities) Capabilities {
    var result = self;
    inline for (comptime std.meta.fieldNames(Capabilities)) |name| {
        if (!@field(supported, name)) @field(result, name) = false;
    }
    result.dropUnmet();
    return result;
}

/// Every shader stage the device has enabled. A stage may only be named when its feature is on.
pub fn shaderStages(self: Capabilities) vk.ShaderStageFlags {
    return .{
        .vertex = true,
        .fragment = true,
        .compute = true,
        .task_ext = self.mesh_shader,
        .mesh_ext = self.mesh_shader,
    };
}

/// Adds the names of the extensions to enable.
pub fn appendExtensions(
    self: Capabilities,
    allocator: std.mem.Allocator,
    names: *std.ArrayList([*:0]const u8),
) std.mem.Allocator.Error!void {
    inline for (extensions) |row| {
        if (@field(self, row.name)) for (row.extensions) |name| try names.append(allocator, name);
    }
}

/// Writes the names of the capabilities that are on, separated by spaces: `log.info("{f}", .{capabilities})`.
pub fn format(self: Capabilities, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var separator: []const u8 = "";
    inline for (comptime std.meta.fieldNames(Capabilities)) |name| {
        if (@field(self, name)) {
            try writer.print("{s}{s}", .{ separator, name });
            separator = " ";
        }
    }
    if (separator.len == 0) try writer.writeAll("none");
}

/// Whether the driver's extension list has `name`.
pub fn isListed(listed: []const vk.ExtensionProperties, name: []const u8) bool {
    for (listed) |*properties| {
        if (std.mem.eql(u8, std.mem.sliceTo(&properties.extension_name, 0), name)) return true;
    }
    return false;
}

/// Turns off everything whose dependencies are off. One pass is enough because dependencies come first.
fn dropUnmet(self: *Capabilities) void {
    inline for (core_features) |row| {
        if (comptime std.mem.eql(u8, row.part, "v14")) {
            if (!self.vulkan14) @field(self, row.name) = false;
        }
    }
    inline for (extensions) |row| {
        inline for (row.needs) |need| {
            if (!@field(self, need)) @field(self, row.name) = false;
        }
    }
}

/// Every feature struct zvkpu knows, for both directions: asking the driver and creating the device.
///
/// `link` makes the structs point at each other. Do not copy or move the chain while Vulkan is using it.
pub const FeatureChain = struct {
    core: vk.PhysicalDeviceFeatures2 = .{ .features = .{} },
    v11: vk.PhysicalDeviceVulkan11Features = .{},
    v12: vk.PhysicalDeviceVulkan12Features = .{},
    v13: vk.PhysicalDeviceVulkan13Features = .{},
    v14: vk.PhysicalDeviceVulkan14Features = .{},

    descriptor_heap: vk.PhysicalDeviceDescriptorHeapFeaturesEXT = .{},
    device_address_commands: vk.PhysicalDeviceDeviceAddressCommandsFeaturesKHR = .{},
    unified_image_layouts: vk.PhysicalDeviceUnifiedImageLayoutsFeaturesKHR = .{},
    device_generated_commands: vk.PhysicalDeviceDeviceGeneratedCommandsFeaturesEXT = .{},
    maintenance7: vk.PhysicalDeviceMaintenance7FeaturesKHR = .{},
    pipeline_binary: vk.PhysicalDevicePipelineBinaryFeaturesKHR = .{},
    mesh_shader: vk.PhysicalDeviceMeshShaderFeaturesEXT = .{},
    acceleration_structure: vk.PhysicalDeviceAccelerationStructureFeaturesKHR = .{},
    ray_query: vk.PhysicalDeviceRayQueryFeaturesKHR = .{},
    device_fault: vk.PhysicalDeviceFaultFeaturesKHR = .{},
    swapchain_maintenance1: vk.PhysicalDeviceSwapchainMaintenance1FeaturesKHR = .{},
    present_id2: vk.PhysicalDevicePresentId2FeaturesKHR = .{},
    present_wait2: vk.PhysicalDevicePresentWait2FeaturesKHR = .{},
    present_timing: vk.PhysicalDevicePresentTimingFeaturesEXT = .{},
    fifo_latest_ready: vk.PhysicalDevicePresentModeFifoLatestReadyFeaturesKHR = .{},

    /// A chain that asks for the required features and everything in `capabilities`, and nothing else.
    pub fn enabling(capabilities: Capabilities) FeatureChain {
        var self: FeatureChain = .{};
        inline for (required_features) |row| self.enable(row.part, row.feature);
        inline for (core_features) |row| {
            if (@field(capabilities, row.name)) self.enable(row.part, row.feature);
        }
        inline for (extensions) |row| {
            if (@field(capabilities, row.name)) inline for (row.features) |feature| self.enable(row.name, feature);
        }
        return self;
    }

    /// Connects the structs the device knows, followed by `tail`, and returns the first one. A struct the device does
    /// not know must stay out of the chain, so `capabilities` decides.
    pub fn link(self: *FeatureChain, capabilities: Capabilities, tail: ?*anyopaque) *vk.PhysicalDeviceFeatures2 {
        var next = tail;
        inline for (extensions) |row| {
            if (row.features.len > 0 and @field(capabilities, row.name)) push(&next, &@field(self, row.name));
        }
        if (capabilities.vulkan14) push(&next, &self.v14);
        push(&next, &self.v13);
        push(&next, &self.v12);
        push(&next, &self.v11);
        push(&next, &self.core);
        return &self.core;
    }

    /// The first requirement the driver did not report, or null when it has them all.
    pub fn missing(self: *const FeatureChain) ?Requirement {
        inline for (required_features) |row| {
            if (!self.has(row.part, row.feature)) return .{ .name = row.feature, .err = row.err };
        }
        return null;
    }

    fn has(self: *const FeatureChain, comptime part: []const u8, comptime feature: []const u8) bool {
        // The 1.0 features sit one level deeper than all the others.
        const bools = if (comptime std.mem.eql(u8, part, "core")) &self.core.features else &@field(self, part);
        return @field(bools, feature) == .true;
    }

    fn enable(self: *FeatureChain, comptime part: []const u8, comptime feature: []const u8) void {
        const bools = if (comptime std.mem.eql(u8, part, "core")) &self.core.features else &@field(self, part);
        @field(bools, feature) = .true;
    }
};

/// Puts `node`, any Vulkan struct with a `p_next`, at the front of a chain.
pub fn push(chain: *?*anyopaque, node: anytype) void {
    node.p_next = chain.*;
    chain.* = node;
}

test "format lists the capabilities that are on" {
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("none", try std.fmt.bufPrint(&buffer, "{f}", .{Capabilities{}}));
    const some: Capabilities = .{ .mesh_shader = true, .ray_query = true };
    try std.testing.expectEqualStrings("mesh_shader ray_query", try std.fmt.bufPrint(&buffer, "{f}", .{some}));
}
