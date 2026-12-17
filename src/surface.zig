//! The app's window as plain handles, and the Vulkan surface for it. `wgpu.Surface` takes the same handles. zvkpu opens
//! no window: the app has GLFW, SDL or its own code for that.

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
};

/// What `create` needs: for `Instance.Options.required_extensions`.
pub fn requiredExtensions(window: NativeWindow) [2][*:0]const u8 {
    const extensions = vk.instance_extensions;
    return .{ extensions.khr_surface.name, switch (window) {
        .wayland => extensions.khr_wayland_surface.name,
        .xlib => extensions.khr_xlib_surface.name,
        .xcb => extensions.khr_xcb_surface.name,
        .win32 => extensions.khr_win_32_surface.name,
        .android => extensions.khr_android_surface.name,
        .metal_layer => extensions.ext_metal_surface.name,
    } };
}

/// The caller destroys it, after the swapchain and before the window.
pub fn create(instance: *const Instance, window: NativeWindow) !vk.SurfaceKHR {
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
    };
}
