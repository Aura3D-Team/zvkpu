//! The app's window as plain handles, and the Vulkan surface for it. `wgpu.Surface` takes the same handles. zvkpu opens
//! no window: the app has GLFW, SDL or its own code for that.
//!
//! What zvkpu needs from the app's window library, and where it goes:
//!
//! | Need | Where |
//! |---|---|
//! | the instance extensions for the window | `requiredExtensions(window)`, into `Instance.Options.required_extensions` |
//! | `vkGetInstanceProcAddr` (optional) | `Loader.initFromProcAddr`; otherwise `Loader.init` opens the system loader |
//! | the surface | `create(instance, window)`, into `Device.Options.surface` and `Swapchain.init` |
//! | the size in pixels, not in points | `Swapchain.Options.extent`, then `Swapchain.resize` |
//! | a lost window (Android) | destroy the surface, then `create` and `Swapchain.replaceSurface` when it is back |
//!
//! GLFW, for one window on X11 (Wayland: `glfwGetWaylandDisplay`, `glfwGetWaylandWindow`; Windows: `glfwGetWin32Window`
//! and `GetModuleHandleW(null)`):
//!
//! ```zig
//! const window: zvkpu.surface.NativeWindow = .{ .xlib = .{
//!     .display = c.glfwGetX11Display().?,
//!     .window = c.glfwGetX11Window(glfw_window),
//! } };
//! var width: c_int = 0;
//! var height: c_int = 0;
//! c.glfwGetFramebufferSize(glfw_window, &width, &height); // pixels, as the swapchain wants
//! ```
//!
//! SDL3 gives the same handles through window properties (`SDL_PROP_WINDOW_X11_DISPLAY_POINTER`,
//! `SDL_PROP_WINDOW_X11_WINDOW_NUMBER`, `SDL_PROP_WINDOW_WAYLAND_DISPLAY_POINTER`,
//! `SDL_PROP_WINDOW_WAYLAND_SURFACE_POINTER`, `SDL_PROP_WINDOW_WIN32_HWND_POINTER`,
//! `SDL_PROP_WINDOW_WIN32_INSTANCE_POINTER`, `SDL_PROP_WINDOW_ANDROID_WINDOW_POINTER`), and the size in pixels through
//! `SDL_GetWindowSizeInPixels`.
//!
//! An app that uses only Vulkan may let the window library make the surface instead: pass the extensions of
//! `glfwGetRequiredInstanceExtensions` or `SDL_Vulkan_GetInstanceExtensions` to the instance, and the `vk.SurfaceKHR` of
//! `glfwCreateWindowSurface` or `SDL_Vulkan_CreateSurface` to the device and the swapchain. Handles are the better
//! route: WebGPU takes them too.
//!
//! Headless: with no window at all, skip the surface. `Device.Options.surface` stays `.null` and everything renders
//! into images (`memory.Image`) read back with `CommandBuffer.copyRegionToBuffer`. To test the swapchain without a
//! window, `createHeadless` makes a surface that presents nowhere.

const builtin = @import("builtin");
const vk = @import("vulkan");
const Instance = @import("Instance.zig");

/// What the system calls the window.
pub const NativeWindow = union(enum) {
    wayland: struct { display: *anyopaque, surface: *anyopaque },
    xlib: struct { display: *anyopaque, window: c_ulong },
    xcb: struct { connection: *anyopaque, window: u32 },
    win32: struct { hinstance: *anyopaque, hwnd: *anyopaque },
    /// An `ANativeWindow`. Android takes it away in the background.
    android: *anyopaque,
    /// A `CAMetalLayer`.
    metal_layer: *anyopaque,
    /// The CSS selector of a page's canvas, such as `#canvas`. For WebGPU, and only on the web.
    canvas: if (builtin.os.tag == .emscripten) []const u8 else noreturn,
};

pub const Error = vk.InstanceWrapper.CreateWaylandSurfaceKHRError ||
    vk.InstanceWrapper.CreateXlibSurfaceKHRError ||
    vk.InstanceWrapper.CreateXcbSurfaceKHRError ||
    vk.InstanceWrapper.CreateWin32SurfaceKHRError ||
    vk.InstanceWrapper.CreateAndroidSurfaceKHRError ||
    vk.InstanceWrapper.CreateMetalSurfaceEXTError;

/// What `createHeadless` needs: for `Instance.Options.required_extensions`. Lavapipe and most desktop drivers have it.
pub const headless_extensions = [2][*:0]const u8{
    vk.instance_extensions.khr_surface.name,
    vk.instance_extensions.ext_headless_surface.name,
};

/// What `create` needs: for `Instance.Options.required_extensions`.
pub fn requiredExtensions(window: NativeWindow) [2][*:0]const u8 {
    const extensions = vk.instance_extensions;
    return .{
        extensions.khr_surface.name,
        switch (window) {
            .wayland => extensions.khr_wayland_surface.name,
            .xlib => extensions.khr_xlib_surface.name,
            .xcb => extensions.khr_xcb_surface.name,
            .win32 => extensions.khr_win_32_surface.name,
            .android => extensions.khr_android_surface.name,
            .metal_layer => extensions.ext_metal_surface.name,
            .canvas => unreachable, // the web has no Vulkan
        },
    };
}

/// The caller destroys it with `vkDestroySurfaceKHR`, after the swapchain and before the window.
pub fn create(instance: *const Instance, window: NativeWindow) Error!vk.SurfaceKHR {
    const vki = instance.proxy();
    return switch (window) {
        .wayland => |w| vki.createWaylandSurfaceKHR(&.{
            .display = @ptrCast(w.display),
            .surface = @ptrCast(w.surface),
        }, null),
        .xlib => |w| vki.createXlibSurfaceKHR(&.{ .dpy = @ptrCast(w.display), .window = w.window }, null),
        .xcb => |w| vki.createXcbSurfaceKHR(&.{ .connection = @ptrCast(w.connection), .window = w.window }, null),
        .win32 => |w| vki.createWin32SurfaceKHR(&.{
            .hinstance = @ptrCast(w.hinstance),
            .hwnd = @ptrCast(w.hwnd),
        }, null),
        .android => |w| vki.createAndroidSurfaceKHR(&.{ .window = @ptrCast(w) }, null),
        .metal_layer => |layer| vki.createMetalSurfaceEXT(&.{ .p_layer = @ptrCast(layer) }, null),
        .canvas => unreachable, // the web has no Vulkan
    };
}

/// A surface with no window behind it: the swapchain works, and presents go nowhere. For tests and CI. The instance
/// needs `headless_extensions`. The caller destroys it with `vkDestroySurfaceKHR`.
pub fn createHeadless(instance: *const Instance) vk.InstanceWrapper.CreateHeadlessSurfaceEXTError!vk.SurfaceKHR {
    return instance.proxy().createHeadlessSurfaceEXT(&.{}, null);
}
