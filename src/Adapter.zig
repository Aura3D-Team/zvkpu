//! One `VkPhysicalDevice` and everything it reports about itself, plus `pick`, which compares several.
//!
//! Links
//! - Devices: https://docs.vulkan.org/spec/latest/chapters/devsandqueues.html
//! - Feature chains: https://docs.vulkan.org/guide/latest/enabling_features.html
//! - Using pNext: https://docs.vulkan.org/guide/latest/pnext_and_stype.html
//! - What real GPUs report: https://vulkan.gpuinfo.org

const Adapter = @This();

const std = @import("std");
const vk = @import("vulkan");
const Instance = @import("Instance.zig");
const Capabilities = @import("Capabilities.zig");

const log = std.log.scoped(.zvkpu_adapter);

handle: vk.PhysicalDevice,
/// The instance it came from, to ask it more questions.
instance: vk.InstanceProxy,
properties: Properties,
memory: vk.PhysicalDeviceMemoryProperties,
/// Indexed by queue family.
queue_families: []const vk.QueueFamilyProperties,
extensions: []const vk.ExtensionProperties,
/// The optional features it has. `Device` enables these unless told otherwise.
capabilities: Capabilities,
/// The first thing the modern tier needs and this adapter lacks. Null when it qualifies. Ask `missingFor` instead when
/// there is a surface.
missing: ?Capabilities.Requirement,

/// The raw property structs, with every `p_next` null. Below Vulkan 1.3 only `core` is filled, the rest is zero.
pub const Properties = struct {
    core: vk.PhysicalDeviceProperties,
    v11: vk.PhysicalDeviceVulkan11Properties,
    v12: vk.PhysicalDeviceVulkan12Properties,
    v13: vk.PhysicalDeviceVulkan13Properties,
    // Each is null when the capability of the same name is off.
    descriptor_heap: ?vk.PhysicalDeviceDescriptorHeapPropertiesEXT,
    mesh_shader: ?vk.PhysicalDeviceMeshShaderPropertiesEXT,
    acceleration_structure: ?vk.PhysicalDeviceAccelerationStructurePropertiesKHR,
    ray_tracing_pipeline: ?vk.PhysicalDeviceRayTracingPipelinePropertiesKHR,

    /// The highest sample count that color and depth attachments support together.
    pub fn maxSampleCount(self: *const Properties) vk.SampleCountFlags {
        const limits = &self.core.limits;
        const common = limits.framebuffer_color_sample_counts.intersect(limits.framebuffer_depth_sample_counts).toInt();
        return if (common == 0) .{ .@"1" = true } else .fromInt(std.math.floorPowerOfTwo(u32, common));
    }
};

/// The families to create queues from. All different.
pub const QueueFamilies = struct {
    /// Draws, computes, copies, and presents when there is a surface.
    graphics: u32,
    /// Computes but does not draw, so it runs next to the graphics queue.
    compute: ?u32,
    /// Only copies. On discrete GPUs this is the hardware built for uploads.
    transfer: ?u32,
};

/// Which GPU to choose among those that qualify.
pub const Preference = union(enum) {
    /// Discrete, then integrated, then virtual. CPU drivers last.
    discrete,
    /// Integrated first, to save power.
    integrated,
    /// The first one the system lists that is not a CPU driver.
    any,
    /// Only this position in the list.
    index: usize,
    /// Only adapters with this text in their name, ignoring case.
    name: []const u8,
};

pub const PickOptions = struct {
    preference: Preference = .discrete,
    /// When set, adapters that cannot present to it are passed over.
    surface: vk.SurfaceKHR = .null,
};

pub const Error = std.mem.Allocator.Error ||
    vk.InstanceWrapper.EnumeratePhysicalDevicesError ||
    vk.InstanceWrapper.EnumerateDeviceExtensionPropertiesError;

/// `error.NoSuitableAdapter` comes with one log line per adapter that says what it lacks.
pub const PickError = error{NoSuitableAdapter} || SurfaceError;

pub const SurfaceError = vk.InstanceWrapper.GetPhysicalDeviceSurfaceSupportKHRError;

/// Lists every adapter, also those that do not qualify: see `missing`. There is no `deinit`: everything is allocated
/// from `arena` and dies with it. `instance` must outlive the adapters.
pub fn enumerate(arena: std.mem.Allocator, instance: *const Instance) Error![]Adapter {
    const vki = instance.proxy();
    const handles = try vki.enumeratePhysicalDevicesAlloc(arena);
    const adapters = try arena.alloc(Adapter, handles.len);
    for (adapters, handles) |*adapter, handle| adapter.* = try query(arena, vki, instance.enabled, handle);
    return adapters;
}

/// The best adapter for `options`. The result points into `adapters`.
pub fn pick(adapters: []const Adapter, options: PickOptions) PickError!*const Adapter {
    var best: ?*const Adapter = null;
    for (adapters, 0..) |*adapter, index| {
        const wanted = switch (options.preference) {
            .discrete, .integrated, .any => true,
            .index => |only| index == only,
            .name => |text| std.ascii.findIgnoreCase(adapter.name(), text) != null,
        };
        if (!wanted) {
            log.debug("skipped {s}: not the one asked for", .{adapter.name()});
            continue;
        }
        if (try adapter.missingFor(options.surface)) |missing| {
            log.info("skipped {s}: no {s}", .{ adapter.name(), missing.name });
            continue;
        }
        // Equal adapters keep the system's order, which the user may have set in their desktop.
        if (best == null or adapter.isBetter(best.?, options.preference)) best = adapter;
    }
    return best orelse {
        log.warn("none of the {d} adapters is suitable", .{adapters.len});
        return error.NoSuitableAdapter;
    };
}

pub fn name(self: *const Adapter) []const u8 {
    return std.mem.sliceTo(&self.properties.core.device_name, 0);
}

/// The Vulkan version of the device, which may differ from the instance's.
pub fn version(self: *const Adapter) vk.Version {
    return @bitCast(self.properties.core.api_version);
}

pub fn hasExtension(self: *const Adapter, extension: []const u8) bool {
    return Capabilities.isListed(self.extensions, extension);
}

/// The size of its largest device-local heap, in bytes. Integrated GPUs report a part of the system's memory.
pub fn localMemory(self: *const Adapter) vk.DeviceSize {
    var largest: vk.DeviceSize = 0;
    for (self.memory.memory_heaps[0..self.memory.memory_heap_count]) |heap| {
        if (heap.flags.device_local) largest = @max(largest, heap.size);
    }
    return largest;
}

/// What stops `Device.init` from working on this adapter, or null. `surface` may be `.null`.
pub fn missingFor(self: *const Adapter, surface: vk.SurfaceKHR) SurfaceError!?Capabilities.Requirement {
    if (self.missing) |missing| return missing;
    // `Swapchain` needs its present fences. The capability depends on `swapchain`, so it covers both.
    if (surface != .null and !self.capabilities.swapchain_maintenance1)
        return .{ .name = vk.device_extensions.khr_swapchain_maintenance_1.name, .err = error.PresentUnsupported };
    if (try self.queueFamilies(surface) == null) return if (surface == .null)
        .{ .name = "queue family that draws and computes", .err = error.GraphicsQueueUnsupported }
    else
        .{ .name = "queue family that draws, computes and presents to this surface", .err = error.PresentUnsupported };
    return null;
}

/// Chooses the queue families, or null when none can be the graphics one. `surface` may be `.null`.
pub fn queueFamilies(self: *const Adapter, surface: vk.SurfaceKHR) SurfaceError!?QueueFamilies {
    var graphics: ?u32 = null;
    var compute: ?u32 = null;
    var transfer: ?u32 = null;
    for (self.queue_families, 0..) |family, i| {
        const index: u32 = @intCast(i);
        const flags = family.queue_flags;
        if (family.queue_count == 0) continue;

        if (flags.graphics) {
            if (graphics == null and flags.compute and try self.canPresent(index, surface)) graphics = index;
        } else if (flags.compute) {
            if (compute == null) compute = index;
        } else if (flags.transfer) {
            // Video and optical flow families copy too, but they are not the copy hardware.
            const special = flags.video_decode_khr or flags.video_encode_khr or flags.optical_flow_nv;
            if (transfer == null and !special) transfer = index;
        }
    }
    return .{ .graphics = graphics orelse return null, .compute = compute, .transfer = transfer };
}

/// Whether the family can present to `surface`. True when there is no surface, because then nothing is asked of it.
fn canPresent(self: *const Adapter, family: u32, surface: vk.SurfaceKHR) SurfaceError!bool {
    if (surface == .null) return true;
    return try self.instance.getPhysicalDeviceSurfaceSupportKHR(self.handle, family, surface) == .true;
}

fn isBetter(self: *const Adapter, other: *const Adapter, preference: Preference) bool {
    const self_rank = rank(self.properties.core.device_type, preference);
    const other_rank = rank(other.properties.core.device_type, preference);
    if (self_rank != other_rank) return self_rank > other_rank;
    // Memory says something only between two discrete GPUs. Integrated ones report system memory.
    return preference != .any and
        self.properties.core.device_type == .discrete_gpu and
        other.properties.core.device_type == .discrete_gpu and
        self.localMemory() > other.localMemory();
}

fn rank(device_type: vk.PhysicalDeviceType, preference: Preference) u8 {
    if (device_type == .cpu) return 0;
    if (preference == .any) return 1;
    return switch (device_type) {
        .integrated_gpu => if (preference == .integrated) 5 else 3,
        .discrete_gpu => 4,
        .virtual_gpu => 2,
        else => 1,
    };
}

fn query(
    arena: std.mem.Allocator,
    vki: vk.InstanceProxy,
    instance_enabled: Instance.Enabled,
    handle: vk.PhysicalDevice,
) Error!Adapter {
    var self: Adapter = .{
        .handle = handle,
        .instance = vki,
        .properties = .{
            .core = vki.getPhysicalDeviceProperties(handle),
            .v11 = empty(vk.PhysicalDeviceVulkan11Properties),
            .v12 = empty(vk.PhysicalDeviceVulkan12Properties),
            .v13 = empty(vk.PhysicalDeviceVulkan13Properties),
            .descriptor_heap = null,
            .mesh_shader = null,
            .acceleration_structure = null,
            .ray_tracing_pipeline = null,
        },
        .memory = vki.getPhysicalDeviceMemoryProperties(handle),
        .queue_families = try vki.getPhysicalDeviceQueueFamilyPropertiesAlloc(handle, arena),
        .extensions = try vki.enumerateDeviceExtensionPropertiesAlloc(handle, null, arena),
        .capabilities = .{},
        .missing = null,
    };

    // An older device does not know the structs below, and a 1.0 one does not have the functions either.
    if (self.version().toU32() < vk.API_VERSION_1_3.toU32()) {
        self.missing = .{ .name = "Vulkan 1.3", .err = error.Vulkan13Unsupported };
        return self;
    }

    const candidates: Capabilities = .candidates(self.version(), instance_enabled, self.extensions);
    var features: Capabilities.FeatureChain = .{};
    vki.getPhysicalDeviceFeatures2(handle, features.link(candidates, null));
    self.capabilities = candidates.confirmedBy(&features);
    self.missing = features.missing();

    queryProperties(&self);
    return self;
}

/// Fills everything in `properties` except `core`. Needs the final `capabilities`.
fn queryProperties(self: *Adapter) void {
    const properties = &self.properties;
    const core_parts = .{ "v11", "v12", "v13" };
    const extension_parts = .{ "descriptor_heap", "mesh_shader", "acceleration_structure", "ray_tracing_pipeline" };

    var next: ?*anyopaque = null;
    inline for (core_parts) |part| Capabilities.push(&next, &@field(properties, part));
    inline for (extension_parts) |part| {
        if (@field(self.capabilities, part)) {
            const field = &@field(properties, part);
            field.* = empty(@typeInfo(@TypeOf(field.*)).optional.child);
            Capabilities.push(&next, &field.*.?);
        }
    }

    var first: vk.PhysicalDeviceProperties2 = .{ .p_next = next, .properties = properties.core };
    self.instance.getPhysicalDeviceProperties2(self.handle, &first);

    // The caller is about to copy these structs, and the links would still point at this one.
    inline for (core_parts) |part| @field(properties, part).p_next = null;
    inline for (extension_parts) |part| {
        if (@field(properties, part)) |*filled| filled.p_next = null;
    }
}

/// A property struct ready for Vulkan to fill: the right `s_type`, and zero everywhere else.
fn empty(comptime T: type) T {
    return std.mem.zeroInit(T, .{});
}
