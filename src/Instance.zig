//! The `VkInstance`: the app's connection to Vulkan, plus its `vk.InstanceWrapper`.
//!
//! Holds the instance handle, the wrapper, the debug messenger (when validation is on) and the enabled instance
//! extensions.

const Instance = @This();

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");
const Loader = @import("Loader.zig");
const debug = @import("debug.zig");

const log = std.log.scoped(.zvkpu_instance);
const extension = vk.instance_extensions;
const validation_layer = "VK_LAYER_KHRONOS_validation";

handle: vk.Instance,
/// On the heap so its address never changes: proxies point to it, and `Instance` itself may be moved.
wrapper: *vk.InstanceWrapper,
/// Null when validation is off or the messenger could not be created.
messenger: ?vk.DebugUtilsMessengerEXT,
enabled: Enabled,
/// Given at `init`, for the instance's own memory in the driver: see `memory.DriverAllocator`.
allocation_callbacks: ?*const vk.AllocationCallbacks,
allocator: std.mem.Allocator,

/// How much the validation layers check. Needs them installed: they come with the Vulkan SDK.
pub const Validation = enum {
    off,
    /// Core checks and synchronization validation.
    on,
    /// Adds checks that run on the GPU, for bad addresses and descriptor indices. Slow.
    gpu_assisted,

    /// On in debug builds.
    pub const default: Validation = if (builtin.mode == .debug) .on else .off;
};

/// What `init` takes. The names only show in tools and driver logs.
pub const Options = struct {
    app_name: [:0]const u8 = "zvkpu",
    app_version: vk.Version = vk.makeApiVersion(0, 0, 0, 0),
    engine_name: [:0]const u8 = "zvkpu",
    engine_version: vk.Version = vk.makeApiVersion(0, 0, 0, 0),
    /// Extensions the app cannot run without, such as the surface ones GLFW or SDL list.
    required_extensions: []const [*:0]const u8 = &.{},
    /// A wish, not a requirement: without the layer, `init` warns and continues.
    validation: Validation = .default,
    /// Object names and command labels, for validation messages and for tools such as RenderDoc: see `debug.zig`.
    /// Always on with validation. Turn it on alone to capture a release build.
    debug_names: bool = builtin.mode == .debug,
    /// The driver's CPU allocations for the instance, to count them: `memory.DriverAllocator.callbacks`. Must outlive
    /// the instance.
    allocation_callbacks: ?*const vk.AllocationCallbacks = null,
};

/// What this machine really gave us. Check it before calling a function of an optional extension.
pub const Enabled = struct {
    validation: bool = false,
    /// `VK_EXT_layer_settings`: synchronization and GPU-assisted validation are configured through it.
    layer_settings: bool = false,
    /// `VK_EXT_debug_utils`: messages, object names and command labels.
    debug_utils: bool = false,
    surface_capabilities2: bool = false,
    surface_maintenance1: bool = false,
    /// `VK_EXT_swapchain_colorspace`: surfaces also list wide-gamut and HDR formats, for `Swapchain.Options.formats`.
    swapchain_colorspace: bool = false,
};

/// `error.ExtensionNotPresent` means a required extension is missing. Its name is in the log.
pub const Error = error{Vulkan13Unsupported} ||
    std.mem.Allocator.Error ||
    vk.BaseWrapper.EnumerateInstanceVersionError ||
    vk.BaseWrapper.EnumerateInstanceLayerPropertiesError ||
    vk.BaseWrapper.EnumerateInstanceExtensionPropertiesError ||
    vk.BaseWrapper.CreateInstanceError;

/// Creates the instance. `loader` must outlive it. The caller owns the result and calls `deinit`.
pub fn init(allocator: std.mem.Allocator, loader: *const Loader, options: Options) Error!Instance {
    try checkVersion(loader);

    // Vulkan copies everything it needs during `vkCreateInstance`, so all the lists die with this function.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var enabled: Enabled = .{};
    var layers: std.ArrayList([*:0]const u8) = .empty;
    var extensions: ExtensionList = .{
        .arena = arena,
        .available = try loader.base.enumerateInstanceExtensionPropertiesAlloc(null, arena),
    };

    try extensions.require(options.required_extensions);

    if (extensions.contains(extension.khr_surface.name)) {
        enabled.surface_capabilities2 = try extensions.enable(extension.khr_get_surface_capabilities_2.name);
        // It depends on the one above.
        if (enabled.surface_capabilities2)
            enabled.surface_maintenance1 = try extensions.enable(extension.khr_surface_maintenance_1.name);
        enabled.swapchain_colorspace = try extensions.enable(extension.ext_swapchain_colorspace.name);
    }

    if (options.validation != .off or options.debug_names)
        enabled.debug_utils = try extensions.enable(extension.ext_debug_utils.name);

    if (options.validation != .off) {
        enabled.validation = hasLayer(try loader.base.enumerateInstanceLayerPropertiesAlloc(arena), validation_layer);

        if (enabled.validation) {
            try layers.append(arena, validation_layer);
            // This extension belongs to the layer, so it is not in the global list.
            const from_layer = try loader.base.enumerateInstanceExtensionPropertiesAlloc(validation_layer, arena);
            if (hasExtension(from_layer, extension.ext_layer_settings.name)) {
                try extensions.names.append(arena, extension.ext_layer_settings.name);
                enabled.layer_settings = true;
            } else {
                log.warn("the validation layer is too old for " ++
                    "VK_EXT_layer_settings: only its default checks run", .{});
            }
        } else {
            log.warn(validation_layer ++ " is not installed: continuing without validation", .{});
        }
    }

    // The create chain: instance info -> layer settings -> messenger. Each link is added only when it was enabled.
    var next: ?*const anyopaque = null;

    const messenger_info = debug.messengerCreateInfo();
    const has_messages = enabled.debug_utils and options.validation != .off;
    if (has_messages) next = &messenger_info;

    const sync: vk.Bool32 = .true;
    const gpu_assisted: vk.Bool32 = .fromBool(options.validation == .gpu_assisted);
    const settings = [_]vk.LayerSettingEXT{
        boolSetting("validate_sync", &sync),
        boolSetting("gpuav_enable", &gpu_assisted),
    };
    const settings_info: vk.LayerSettingsCreateInfoEXT = .{
        .p_next = next,
        .setting_count = settings.len,
        .p_settings = &settings,
    };
    if (enabled.layer_settings) next = &settings_info;

    const app_info: vk.ApplicationInfo = .{
        .p_application_name = options.app_name,
        .application_version = options.app_version.toU32(),
        .p_engine_name = options.engine_name,
        .engine_version = options.engine_version.toU32(),
        // The highest version zvkpu uses. It does not exclude 1.3 devices.
        .api_version = vk.API_VERSION_1_4.toU32(),
    };

    // Allocated before the instance exists, so that nothing after `createInstance` can fail and leak the instance.
    const wrapper = try allocator.create(vk.InstanceWrapper);
    errdefer allocator.destroy(wrapper);

    const handle = try loader.base.createInstance(&.{
        .p_next = next,
        .p_application_info = &app_info,
        .enabled_layer_count = @intCast(layers.items.len),
        .pp_enabled_layer_names = layers.items.ptr,
        .enabled_extension_count = @intCast(extensions.names.items.len),
        .pp_enabled_extension_names = extensions.names.items.ptr,
    }, options.allocation_callbacks);
    wrapper.* = .load(handle, loader.get_instance_proc_addr);

    // The messenger in the chain covers only instance creation and destruction. This one covers all the rest.
    const messenger: ?vk.DebugUtilsMessengerEXT = if (has_messages)
        wrapper.createDebugUtilsMessengerEXT(handle, &messenger_info, null) catch |err| blk: {
            log.warn("no debug messenger ({t}): validation messages will not be logged", .{err});
            break :blk null;
        }
    else
        null;

    return .{
        .handle = handle,
        .wrapper = wrapper,
        .messenger = messenger,
        .enabled = enabled,
        .allocation_callbacks = options.allocation_callbacks,
        .allocator = allocator,
    };
}

/// Destroys the instance. Everything created from it must be destroyed first.
pub fn deinit(self: *Instance) void {
    if (self.messenger) |messenger| self.wrapper.destroyDebugUtilsMessengerEXT(self.handle, messenger, null);
    self.wrapper.destroyInstance(self.handle, self.allocation_callbacks);
    self.allocator.destroy(self.wrapper);
    self.* = undefined;
}

/// The handle and its functions together: `instance.proxy().enumeratePhysicalDevices(...)`. Valid until `deinit`.
pub fn proxy(self: Instance) vk.InstanceProxy {
    return .init(self.handle, self.wrapper);
}

fn checkVersion(loader: *const Loader) Error!void {
    // Vulkan 1.0 does not have this function at all.
    if (loader.base.dispatch.vkEnumerateInstanceVersion == null) return error.Vulkan13Unsupported;

    const version = try loader.base.enumerateInstanceVersion();
    if (version < vk.API_VERSION_1_3.toU32()) return error.Vulkan13Unsupported;
}

fn boolSetting(name: [*:0]const u8, value: *const vk.Bool32) vk.LayerSettingEXT {
    return .{
        .p_layer_name = validation_layer,
        .p_setting_name = name,
        .type = .bool32_ext,
        .value_count = 1,
        .p_values = value,
    };
}

fn hasLayer(available: []const vk.LayerProperties, name: []const u8) bool {
    for (available) |*layer| {
        if (std.mem.eql(u8, std.mem.sliceTo(&layer.layer_name, 0), name)) return true;
    }
    return false;
}

fn hasExtension(available: []const vk.ExtensionProperties, name: []const u8) bool {
    for (available) |*properties| {
        if (std.mem.eql(u8, std.mem.sliceTo(&properties.extension_name, 0), name)) return true;
    }
    return false;
}

/// The extensions to request. Never holds a name twice, or one the machine lacks.
const ExtensionList = struct {
    arena: std.mem.Allocator,
    available: []const vk.ExtensionProperties,
    names: std.ArrayList([*:0]const u8) = .empty,

    fn contains(self: ExtensionList, name: []const u8) bool {
        for (self.names.items) |added| {
            if (std.mem.eql(u8, std.mem.span(added), name)) return true;
        }
        return false;
    }

    /// Adds `name` if the machine has it, and says whether it is in the list now.
    fn enable(self: *ExtensionList, name: [:0]const u8) std.mem.Allocator.Error!bool {
        if (self.contains(name)) return true;
        if (!hasExtension(self.available, name)) return false;
        try self.names.append(self.arena, name);
        return true;
    }

    /// Adds every name. Logs all the missing ones before failing, so the user fixes them in one go.
    fn require(self: *ExtensionList, names: []const [*:0]const u8) error{ OutOfMemory, ExtensionNotPresent }!void {
        var missing = false;
        for (names) |name| {
            if (try self.enable(std.mem.span(name))) continue;
            log.warn("required instance extension {s} is missing", .{name});
            missing = true;
        }
        if (missing) return error.ExtensionNotPresent;
    }
};
