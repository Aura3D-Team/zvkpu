//! Opens the Vulkan loader at runtime and gives everyone else `vkGetInstanceProcAddr`.
//!
//! Holds: the dynamic library handle and one `vk.BaseWrapper`.
//!
//! Nothing links against Vulkan. `init` opens the system's library on Linux, Android and Windows, and everything else is
//! looked up through the one function it exports for that. `initFromProcAddr` takes that function from the caller
//! instead: GLFW and SDL already loaded one, and tests can pass a fake.
//!
//! Watch out
//! - `std.DynLib` needs libc on Linux. Without it Zig uses its own ELF loader, which fails on libvulkan with a
//!   misleading `error.FileNotFound`. Set `.link_libc = true` on the module in build.zig (checked on Zig 0.17.1).
//! - `std.DynLib` has no Windows implementation in 0.17, so `WindowsLibrary` below fills in for it there.
//! - `load` never fails on a missing function. It stores `null`, and calling it later crashes. Check the version
//!   or the extension before you call.
//! - Keep this struct in stable memory: the proxies keep a pointer to their wrapper.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkLoader/`: the engine's own loader. `VkSymbols.inc` lists every entry
//!   point as an X-macro, compiled with `VK_NO_PROTOTYPES`. A function missing from that list (`vkCmdFillBuffer` was)
//!   is a compile error, not a crash.
//! - Linux and Android both open libvulkan at run time (`AURA_VULKAN_DYNAMIC_LOADER`). On Android this is required: the
//!   NDK's `libvulkan` stub does not export the 1.3 entry points (`vkCmdBeginRendering`...), so linking them fails.
//!   vulkan-zig's wrappers load everything through `vkGetInstanceProcAddr`, which avoids the problem.
//! - A machine with no loader falls through to the next backend (WebGPU, then software) instead of failing to start.
//!   Keep `error.VulkanLoaderNotFound` distinct so zender can do the same.
//!
//! Links
//! - Loader interface: https://github.com/KhronosGroup/Vulkan-Loader/blob/main/docs/LoaderApplicationInterface.md
//! - Function pointers: https://docs.vulkan.org/spec/latest/chapters/initialization.html
//! - vulkan-zig wrappers: https://github.com/Snektron/vulkan-zig#initializing-wrappers

const Loader = @This();

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");

/// Null when the caller supplied `vkGetInstanceProcAddr`: then the library is theirs to close.
library: ?Library,
/// `Instance` needs it to load its own wrapper.
get_instance_proc_addr: vk.PfnGetInstanceProcAddr,
/// The functions that work before an instance exists.
base: vk.BaseWrapper,

const is_windows = builtin.os.tag == .windows;
const Library = if (is_windows) WindowsLibrary else std.DynLib;

/// Where to look, in order. The unversioned name exists on Android, and on Linux with the development package.
const library_names: []const [:0]const u8 = if (is_windows)
    &.{"vulkan-1.dll"}
else if (builtin.abi.isAndroid())
    &.{"libvulkan.so"}
else
    &.{ "libvulkan.so.1", "libvulkan.so" };

pub const Error = error{
    /// No Vulkan loader is installed on this machine.
    VulkanLoaderNotFound,
    /// The library opened, but a function every Vulkan loader must have is missing.
    InvalidVulkanLoader,
};

/// Opens the system's Vulkan loader. Call `deinit` after every `Instance` made from it is gone.
pub fn init() Error!Loader {
    var library = for (library_names) |name| {
        break Library.open(name) catch continue;
    } else return error.VulkanLoaderNotFound;
    errdefer library.close();

    const get_instance_proc_addr = library.lookup(vk.PfnGetInstanceProcAddr, "vkGetInstanceProcAddr") orelse
        return error.InvalidVulkanLoader;

    var loader = try initFromProcAddr(get_instance_proc_addr);
    loader.library = library;
    return loader;
}

/// Uses a `vkGetInstanceProcAddr` the caller already has, for example from GLFW, SDL, or a fake in a test.
pub fn initFromProcAddr(get_instance_proc_addr: vk.PfnGetInstanceProcAddr) Error!Loader {
    const base: vk.BaseWrapper = .load(get_instance_proc_addr);

    // `load` stores null for what it cannot find, and calling null crashes. Check here, once.
    // `vkEnumerateInstanceVersion` is left out on purpose: a Vulkan 1.0 loader does not have it, and `Instance`
    // turns that into a clearer error.
    if (base.dispatch.vkCreateInstance == null or
        base.dispatch.vkEnumerateInstanceLayerProperties == null or
        base.dispatch.vkEnumerateInstanceExtensionProperties == null)
    {
        return error.InvalidVulkanLoader;
    }

    return .{
        .library = null,
        .get_instance_proc_addr = get_instance_proc_addr,
        .base = base,
    };
}

/// Closes the library if `init` opened it. Every Vulkan function pointer is invalid afterwards.
pub fn deinit(self: *Loader) void {
    if (self.library) |*library| library.close();
    self.* = undefined;
}

/// The part of `std.DynLib` that `init` needs, on top of kernel32.
const WindowsLibrary = struct {
    module: windows.HMODULE,

    const windows = std.os.windows;

    extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?windows.HMODULE;
    extern "kernel32" fn GetProcAddress(module: windows.HMODULE, name: [*:0]const u8) callconv(.winapi) ?windows.FARPROC;
    extern "kernel32" fn FreeLibrary(module: windows.HMODULE) callconv(.winapi) c_int;

    fn open(name: [:0]const u8) error{FileNotFound}!WindowsLibrary {
        return .{ .module = LoadLibraryA(name) orelse return error.FileNotFound };
    }

    fn lookup(self: *WindowsLibrary, comptime T: type, name: [:0]const u8) ?T {
        return @ptrCast(@alignCast(GetProcAddress(self.module, name) orelse return null));
    }

    fn close(self: *WindowsLibrary) void {
        _ = FreeLibrary(self.module);
    }
};
