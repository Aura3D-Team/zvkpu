//! The `VkDevice`: the logical device every other file creates things from.
//!
//! Holds the handle, a `vk.DeviceWrapper` in stable memory, the enabled `Capabilities`, the queues, and a copy of the
//! adapter's properties, so the adapter list can be freed.

const Device = @This();

const std = @import("std");
const vk = @import("vulkan");
const Adapter = @import("Adapter.zig");
const Capabilities = @import("Capabilities.zig");

const log = std.log.scoped(.zvkpu_device);

handle: vk.Device,
/// On the heap so its address never changes: proxies point to it, and `Device` itself may be moved.
wrapper: *vk.DeviceWrapper,
/// The adapter it was created on.
physical_device: vk.PhysicalDevice,
/// For questions about the adapter, such as format support.
instance: vk.InstanceProxy,
/// What was enabled, not what the adapter could do. Check it before calling a function of an optional extension.
capabilities: Capabilities,
properties: Adapter.Properties,
memory: vk.PhysicalDeviceMemoryProperties,
queues: Queues,
/// Given at `init`, for the device's own memory in the driver: see `memory.DriverAllocator`.
allocation_callbacks: ?*const vk.AllocationCallbacks,
allocator: std.mem.Allocator,

/// One queue per family. The optional ones are null when the adapter has no such family: use `graphics`, which can do
/// the same work.
pub const Queues = struct {
    graphics: FamilyQueue,
    compute: ?FamilyQueue,
    transfer: ?FamilyQueue,
};

/// A queue and the family it belongs to. `Queue.init` turns it into something that submits work.
pub const FamilyQueue = struct {
    handle: vk.Queue,
    /// Command pools need it.
    family: u32,
    /// How many bits of a timestamp are valid. Zero means the queue cannot write timestamps.
    timestamp_bits: u32,
};

/// What `init` asks of the device, beyond the features that every device here must have.
pub const Options = struct {
    /// The window's surface, when there is one. The graphics queue is then able to present to it.
    surface: vk.SurfaceKHR = .null,
    /// The optional features to enable. Null enables all the adapter has. To try a fallback path, copy
    /// `adapter.capabilities` and turn something off. What the adapter lacks is ignored.
    capabilities: ?Capabilities = null,
    /// Extensions zvkpu does not know and the app cannot run without.
    required_extensions: []const [*:0]const u8 = &.{},
    /// Feature structs for `required_extensions`, put at the end of the chain. Do not repeat one that is in
    /// `Capabilities.FeatureChain`.
    next: ?*anyopaque = null,
    /// The driver's CPU allocations for the device, to count them: `memory.DriverAllocator.callbacks`. Must outlive
    /// the device.
    allocation_callbacks: ?*const vk.AllocationCallbacks = null,
};

/// `error.ExtensionNotPresent` means a required extension is missing. Its name is in the log.
pub const Error = Capabilities.Requirement.Error ||
    std.mem.Allocator.Error ||
    Adapter.SurfaceError ||
    vk.InstanceWrapper.CreateDeviceError;

/// Creates the device. The instance must outlive it, `adapter` does not have to. The caller owns the result and calls
/// `deinit`.
pub fn init(allocator: std.mem.Allocator, adapter: *const Adapter, options: Options) Error!Device {
    if (try adapter.missingFor(options.surface)) |missing| {
        log.warn("{s} has no {s}", .{ adapter.name(), missing.name });
        return missing.err;
    }
    // `missingFor` just checked that the families exist.
    const families = (try adapter.queueFamilies(options.surface)).?;

    var wanted = options.capabilities orelse adapter.capabilities;
    if (options.surface == .null) wanted.swapchain = false;
    const capabilities = wanted.limitedTo(adapter.capabilities);

    // Vulkan copies everything it needs during `vkCreateDevice`, so the lists die with this function.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var extensions: std.ArrayList([*:0]const u8) = .empty;
    try capabilities.appendExtensions(arena, &extensions);
    try appendRequired(arena, adapter, options.required_extensions, &extensions);

    const priority: f32 = 1.0;
    var queue_infos: [3]vk.DeviceQueueCreateInfo = undefined;
    var queue_count: u32 = 0;
    for ([_]?u32{ families.graphics, families.compute, families.transfer }) |maybe_family| {
        const family = maybe_family orelse continue;
        queue_infos[queue_count] = .{
            .queue_family_index = family,
            .queue_count = 1,
            .p_queue_priorities = @ptrCast(&priority),
        };
        queue_count += 1;
    }

    var features: Capabilities.FeatureChain = .enabling(capabilities);

    // Allocated before the device exists, so that nothing after `createDevice` can fail and leak the device.
    const wrapper = try allocator.create(vk.DeviceWrapper);
    errdefer allocator.destroy(wrapper);

    const handle = try adapter.instance.createDevice(adapter.handle, &.{
        .p_next = features.link(capabilities, options.next),
        .queue_create_info_count = queue_count,
        .p_queue_create_infos = &queue_infos,
        .enabled_extension_count = @intCast(extensions.items.len),
        .pp_enabled_extension_names = extensions.items.ptr,
    }, options.allocation_callbacks);
    // Every instance has `vkGetDeviceProcAddr`.
    wrapper.* = .load(handle, adapter.instance.wrapper.dispatch.vkGetDeviceProcAddr.?);
    // `debug.zig` only has these pointers to see whether names and labels are on, and some loaders return them anyway.
    if (!capabilities.debug_utils) {
        wrapper.dispatch.vkSetDebugUtilsObjectNameEXT = null;
        wrapper.dispatch.vkCmdBeginDebugUtilsLabelEXT = null;
        wrapper.dispatch.vkCmdEndDebugUtilsLabelEXT = null;
        wrapper.dispatch.vkCmdInsertDebugUtilsLabelEXT = null;
    }

    const version = adapter.version();
    log.info("created on {s} ({t}, Vulkan {d}.{d}) with {d} extensions", .{
        adapter.name(), adapter.properties.core.device_type, version.major, version.minor, extensions.items.len,
    });
    log.info("capabilities: {f}", .{capabilities});

    const vkd: vk.DeviceProxy = .init(handle, wrapper);
    return .{
        .handle = handle,
        .wrapper = wrapper,
        .physical_device = adapter.handle,
        .instance = adapter.instance,
        .capabilities = capabilities,
        .properties = adapter.properties,
        .memory = adapter.memory,
        .queues = .{
            .graphics = getQueue(vkd, adapter, families.graphics),
            .compute = if (families.compute) |family| getQueue(vkd, adapter, family) else null,
            .transfer = if (families.transfer) |family| getQueue(vkd, adapter, family) else null,
        },
        .allocation_callbacks = options.allocation_callbacks,
        .allocator = allocator,
    };
}

/// Waits for the GPU, then destroys the device. Everything created from it must be destroyed first.
pub fn deinit(self: *Device) void {
    // A lost device also ends up here, and it still has to be destroyed.
    self.waitIdle() catch |err| log.warn("the device did not become idle: {t}", .{err});
    self.wrapper.destroyDevice(self.handle, self.allocation_callbacks);
    self.allocator.destroy(self.wrapper);
    self.* = undefined;
}

/// The handle and its functions together: `device.proxy().createBuffer(...)`. Valid until `deinit`.
pub fn proxy(self: *const Device) vk.DeviceProxy {
    return .init(self.handle, self.wrapper);
}

/// Waits until every queue has finished. For shutdown and rebuilds, never once per frame. No other thread may submit
/// meanwhile.
pub fn waitIdle(self: *const Device) vk.DeviceWrapper.DeviceWaitIdleError!void {
    return self.wrapper.deviceWaitIdle(self.handle);
}

/// Logs what the driver knows about a crash, such as the bad address a shader read. Call it once after
/// `error.DeviceLost`, before `deinit`. Says so when the driver cannot tell: see `Capabilities.device_fault`.
pub fn logFaults(self: *const Device) void {
    if (!self.capabilities.device_fault) return log.warn("no fault report: the driver lacks VK_KHR_device_fault", .{});

    var reports: [8]vk.DeviceFaultInfoKHR = @splat(std.mem.zeroInit(vk.DeviceFaultInfoKHR, .{}));
    var count: u32 = reports.len;
    // A driver may still be collecting them right after the loss.
    const result = self.wrapper.getDeviceFaultReportsKHR(self.handle, std.time.ns_per_s, &count, &reports) catch |err|
        return log.warn("no fault report: {t}", .{err});
    if (result == .timeout or count == 0) return log.warn("the driver reports no fault", .{});

    for (reports[0..count]) |*report| {
        log.err("GPU fault: {s}", .{std.mem.sliceTo(&report.description, 0)});
        logAddress("memory", &report.fault_address_info);
        logAddress("instruction", &report.instruction_address_info);
        const vendor = &report.vendor_info;
        if (report.flags.flag_vendor_khr) log.err("  vendor: {s}, code 0x{x}, data 0x{x}", .{
            std.mem.sliceTo(&vendor.description, 0), vendor.vendor_fault_code, vendor.vendor_fault_data,
        });
    }
}

fn logAddress(what: []const u8, info: *const vk.DeviceFaultAddressInfoKHR) void {
    if (info.address_type == .none_khr) return;
    // The address is exact only down to the precision, a power of two.
    const precision = @max(1, info.address_precision);
    const first = info.reported_address & ~(precision - 1);
    log.err("  {s}: {any} at 0x{x} to 0x{x}", .{ what, info.address_type, first, first + precision - 1 });
}

fn getQueue(vkd: vk.DeviceProxy, adapter: *const Adapter, family: u32) FamilyQueue {
    return .{
        .handle = vkd.getDeviceQueue(family, 0),
        .family = family,
        .timestamp_bits = adapter.queue_families[family].timestamp_valid_bits,
    };
}

/// Adds the app's extensions, each once. Logs all the missing ones before failing, so the user fixes them in one go.
fn appendRequired(
    arena: std.mem.Allocator,
    adapter: *const Adapter,
    required: []const [*:0]const u8,
    extensions: *std.ArrayList([*:0]const u8),
) error{ OutOfMemory, ExtensionNotPresent }!void {
    var missing = false;
    next: for (required) |name| {
        for (extensions.items) |added| {
            if (std.mem.orderZ(u8, added, name) == .eq) continue :next;
        }
        if (adapter.hasExtension(std.mem.span(name))) {
            try extensions.append(arena, name);
        } else {
            log.warn("required device extension {s} is missing on {s}", .{ name, adapter.name() });
            missing = true;
        }
    }
    if (missing) return error.ExtensionNotPresent;
}
