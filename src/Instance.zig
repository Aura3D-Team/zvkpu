//! The `VkInstance`: the app's connection to Vulkan, plus its `vk.InstanceWrapper`.
//!
//! Holds: instance handle, `InstanceWrapper`, the debug messenger (debug builds), and which instance extensions
//! were enabled.
//!
//! Build it in this order
//! 1. `vkEnumerateInstanceVersion`. Below 1.3 return a named error.
//! 2. Enumerate layers and extensions, then intersect them with what you want. Never request a missing one.
//! 3. Extensions: whatever the caller asks for (window system surfaces), plus `VK_EXT_debug_utils` in debug builds.
//!    Add `VK_KHR_get_surface_capabilities2` and `VK_KHR_surface_maintenance1` when present and the caller asked for
//!    `VK_KHR_surface`, which both depend on. `Swapchain` uses them.
//! 4. `apiVersion` is the highest version you will use: ask for 1.4 and still accept 1.3 devices.
//! 5. Load `InstanceWrapper`, then create the messenger.
//!
//! Today's approach
//! - Configure validation from code with `VK_EXT_layer_settings`. It replaces the deprecated
//!   `VK_EXT_validation_features` and `VK_EXT_validation_flags`. The extension belongs to the layer, so enumerate
//!   it with the layer's name.
//! - Turn on synchronization validation (`validate_sync`) from the first day. Coarse barriers are easy to get wrong, and once all
//!   images stay in GENERAL layout, the old layout errors no longer warn you.
//! - Turn on GPU-assisted validation (`gpuav_enable`) when working on descriptor heaps and GPU pointers. The CPU cannot see a bad
//!   index or address. It is slow, so make it an option.
//! - The `legacy_detection` setting warns when you call an API that has a modern replacement. Useful while learning
//!   from older tutorials.
//! - Chain the messenger create info into `InstanceCreateInfo.p_next` too. Otherwise messages from
//!   `vkCreateInstance` and `vkDestroyInstance` are lost.
//!
//! Extension names come from the bindings: `vk.instance_extensions.ext_debug_utils.name`. Device ones are in
//! `vk.device_extensions`.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkInstanceManager/` and `VkDebugger/`. The window library (libwma)
//!   supplies the surface extensions; validation is the `renderer.vulkan.validation` setting.
//! - `VkDebugger` counts every ERROR message into `gpu::apiErrors()`. `tests/test_gpu_backends.cpp` fails when the
//!   count rises. Do the same here from the start: a validation error should fail a test, not scroll past.
//!
//! Tools
//! - std: `std.heap.ArenaAllocator` for the temporary layer and extension lists, `std.mem.span` + `std.mem.eql` to compare
//!   their C names.
//! - vulkan-zig: `enumerateInstanceExtensionPropertiesAlloc` does Vulkan's "ask for the count, then ask again" for you.
//!
//! Links
//! - Instances: https://docs.vulkan.org/spec/latest/chapters/initialization.html
//! - Layer settings: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_layer_settings.html
//! - Validation layers: https://github.com/KhronosGroup/Vulkan-ValidationLayers/tree/main/docs
//! - Synchronization validation: https://github.com/KhronosGroup/Vulkan-ValidationLayers/blob/main/docs/syncval_usage.md
//! - GPU-assisted validation: https://github.com/KhronosGroup/Vulkan-ValidationLayers/blob/main/docs/gpu_validation.md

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
allocator: std.mem.Allocator,

pub const Validation = enum {
    off,
    /// Core checks and synchronization validation.
    on,
    /// Adds checks that run on the GPU, for bad addresses and descriptor indices. Slow.
    gpu_assisted,

    pub const default: Validation = if (builtin.mode == .debug) .on else .off;
};

pub const Options = struct {
    app_name: [:0]const u8 = "zvkpu app",
    app_version: vk.Version = vk.makeApiVersion(0, 0, 0, 0),
    engine_name: [:0]const u8 = "zvkpu",
    engine_version: vk.Version = vk.makeApiVersion(0, 0, 0, 0),
    /// Extensions the app cannot run without, such as the surface ones GLFW or SDL list.
    required_extensions: []const [*:0]const u8 = &.{},
    /// A wish, not a requirement: without the layer, `init` warns and continues.
    validation: Validation = .default,
};

/// What this machine really gave us. Check it before calling a function of an optional extension.
pub const Enabled = struct {
    validation: bool = false,
    /// `VK_EXT_layer_settings`: synchronization and GPU-assisted validation are configured through it.
    layer_settings: bool = false,
    debug_utils: bool = false,
    surface_capabilities2: bool = false,
    surface_maintenance1: bool = false,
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
    }

    if (options.validation != .off) {
        enabled.debug_utils = try extensions.enable(extension.ext_debug_utils.name);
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
    if (enabled.debug_utils) next = &messenger_info;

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
    }, null);
    wrapper.* = .load(handle, loader.get_instance_proc_addr);

    // The messenger in the chain covers only instance creation and destruction. This one covers all the rest.
    const messenger: ?vk.DebugUtilsMessengerEXT = if (enabled.debug_utils)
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
        .allocator = allocator,
    };
}

/// Destroys the instance. Everything created from it must be destroyed first.
pub fn deinit(self: *Instance) void {
    if (self.messenger) |messenger| self.wrapper.destroyDebugUtilsMessengerEXT(self.handle, messenger, null);
    self.wrapper.destroyInstance(self.handle, null);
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

/// A pretend Vulkan, so the tests can choose what the machine supports. No GPU or driver needed.
const FakeVulkan = struct {
    var version: vk.Version = vk.API_VERSION_1_4;
    var layers: []const [:0]const u8 = &.{};
    var extensions: []const [:0]const u8 = &.{};
    var layer_extensions: []const [:0]const u8 = &.{};
    var messenger_result: vk.Result = .success;
    /// Instances and messengers created and not destroyed yet.
    var live_objects: u32 = 0;
    var requested_extensions: u32 = 0;

    /// Resets the machine to an empty Vulkan 1.4 one.
    fn loader() Loader.Error!Loader {
        // These tests cause warnings on purpose.
        std.testing.log_level = .err;
        version = vk.API_VERSION_1_4;
        layers = &.{};
        extensions = &.{};
        layer_extensions = &.{};
        messenger_result = .success;
        live_objects = 0;
        requested_extensions = 0;
        return .initFromProcAddr(getInstanceProcAddr);
    }

    fn getInstanceProcAddr(_: ?vk.Instance, name: [*:0]const u8) callconv(vk.vulkan_call_conv) vk.PfnVoidFunction {
        const functions = .{
            .vkEnumerateInstanceVersion = @as(vk.PfnEnumerateInstanceVersion, enumerateVersion),
            .vkEnumerateInstanceLayerProperties = @as(vk.PfnEnumerateInstanceLayerProperties, enumerateLayers),
            .vkEnumerateInstanceExtensionProperties = @as(
                vk.PfnEnumerateInstanceExtensionProperties,
                enumerateExtensions,
            ),
            .vkCreateInstance = @as(vk.PfnCreateInstance, createInstance),
            .vkDestroyInstance = @as(vk.PfnDestroyInstance, destroyInstance),
            .vkCreateDebugUtilsMessengerEXT = @as(vk.PfnCreateDebugUtilsMessengerEXT, createMessenger),
            .vkDestroyDebugUtilsMessengerEXT = @as(vk.PfnDestroyDebugUtilsMessengerEXT, destroyMessenger),
        };
        inline for (comptime std.meta.fieldNames(@TypeOf(functions))) |field| {
            if (std.mem.eql(u8, std.mem.span(name), field)) return @ptrCast(@field(functions, field));
        }
        return null;
    }

    fn enumerateVersion(out: *u32) callconv(vk.vulkan_call_conv) vk.Result {
        out.* = version.toU32();
        return .success;
    }

    fn enumerateLayers(count: *u32, out: ?[*]vk.LayerProperties) callconv(vk.vulkan_call_conv) vk.Result {
        count.* = @intCast(layers.len);
        const properties = out orelse return .success;
        for (layers, properties) |name, *layer| {
            layer.* = std.mem.zeroes(vk.LayerProperties);
            @memcpy(layer.layer_name[0..name.len], name);
        }
        return .success;
    }

    fn enumerateExtensions(
        layer: ?[*:0]const u8,
        count: *u32,
        out: ?[*]vk.ExtensionProperties,
    ) callconv(vk.vulkan_call_conv) vk.Result {
        const names = if (layer == null) extensions else layer_extensions;
        count.* = @intCast(names.len);
        const properties = out orelse return .success;
        for (names, properties) |name, *item| {
            item.* = std.mem.zeroes(vk.ExtensionProperties);
            @memcpy(item.extension_name[0..name.len], name);
        }
        return .success;
    }

    fn createInstance(
        info: *const vk.InstanceCreateInfo,
        _: ?*const vk.AllocationCallbacks,
        out: *vk.Instance,
    ) callconv(vk.vulkan_call_conv) vk.Result {
        requested_extensions = info.enabled_extension_count;
        live_objects += 1;
        out.* = @ptrFromInt(0x1000);
        return .success;
    }

    fn destroyInstance(_: ?vk.Instance, _: ?*const vk.AllocationCallbacks) callconv(vk.vulkan_call_conv) void {
        live_objects -= 1;
    }

    fn createMessenger(
        _: vk.Instance,
        _: *const vk.DebugUtilsMessengerCreateInfoEXT,
        _: ?*const vk.AllocationCallbacks,
        out: *vk.DebugUtilsMessengerEXT,
    ) callconv(vk.vulkan_call_conv) vk.Result {
        if (messenger_result != .success) return messenger_result;
        live_objects += 1;
        out.* = @fromBackingInt(1);
        return .success;
    }

    fn destroyMessenger(
        _: vk.Instance,
        _: vk.DebugUtilsMessengerEXT,
        _: ?*const vk.AllocationCallbacks,
    ) callconv(vk.vulkan_call_conv) void {
        live_objects -= 1;
    }
};

test "init fails when the loader is older than 1.3" {
    const loader = try FakeVulkan.loader();
    FakeVulkan.version = vk.API_VERSION_1_2;
    try std.testing.expectError(error.Vulkan13Unsupported, init(std.testing.allocator, &loader, .{}));
}

test "init fails when a required extension is missing" {
    const loader = try FakeVulkan.loader();
    try std.testing.expectError(error.ExtensionNotPresent, init(std.testing.allocator, &loader, .{
        .required_extensions = &.{"VK_FAKE_not_here"},
    }));
    try std.testing.expectEqual(0, FakeVulkan.live_objects);
}

test "init continues without validation when nothing optional is installed" {
    const loader = try FakeVulkan.loader();
    var instance = try init(std.testing.allocator, &loader, .{ .validation = .on });
    defer instance.deinit();
    try std.testing.expectEqual(Enabled{}, instance.enabled);
}

test "surface extensions are enabled only for apps that use a surface" {
    const loader = try FakeVulkan.loader();
    FakeVulkan.extensions = &.{
        "VK_KHR_surface",
        "VK_KHR_get_surface_capabilities2",
        "VK_KHR_surface_maintenance1",
    };

    var headless = try init(std.testing.allocator, &loader, .{ .validation = .off });
    defer headless.deinit();
    try std.testing.expectEqual(0, FakeVulkan.requested_extensions);

    // The repeated name must be requested once.
    var windowed = try init(std.testing.allocator, &loader, .{
        .validation = .off,
        .required_extensions = &.{ "VK_KHR_surface", "VK_KHR_surface" },
    });
    defer windowed.deinit();
    try std.testing.expect(windowed.enabled.surface_maintenance1);
    try std.testing.expectEqual(3, FakeVulkan.requested_extensions);
}

test "init survives a messenger that cannot be created" {
    const loader = try FakeVulkan.loader();
    FakeVulkan.extensions = &.{"VK_EXT_debug_utils"};
    FakeVulkan.layers = &.{validation_layer};
    FakeVulkan.layer_extensions = &.{"VK_EXT_layer_settings"};
    FakeVulkan.messenger_result = .error_out_of_host_memory;

    var instance = try init(std.testing.allocator, &loader, .{ .validation = .on });
    defer instance.deinit();
    try std.testing.expectEqual(null, instance.messenger);
    try std.testing.expect(instance.enabled.validation);
}

test "init leaks nothing when any allocation fails" {
    const loader = try FakeVulkan.loader();
    FakeVulkan.extensions = &.{"VK_EXT_debug_utils"};
    FakeVulkan.layers = &.{validation_layer};
    FakeVulkan.layer_extensions = &.{"VK_EXT_layer_settings"};

    const run = struct {
        fn run(allocator: std.mem.Allocator, fake_loader: *const Loader) !void {
            var instance = try init(allocator, fake_loader, .{ .validation = .on });
            instance.deinit();
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{&loader});
    try std.testing.expectEqual(0, FakeVulkan.live_objects);
}
