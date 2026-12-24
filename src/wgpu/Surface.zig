//! The window as something to draw into: what `Swapchain` is for Vulkan. Make it before `Device.open`, and call
//! `configure` after.

const Surface = @This();

const std = @import("std");
const core = @import("core.zig");
const c = core.c;
const Device = @import("Device.zig");
const NativeWindow = @import("../surface.zig").NativeWindow;

handle: c.WGPUSurface,
device: *Device,
options: Options,
/// The one of `Options.formats` in use. Undefined until `configure`.
format: c.WGPUTextureFormat,
/// It must be configured again before the next image.
is_stale: bool,
/// The image acquired and not yet presented.
frame: ?Frame,

/// What `configure` aims for.
pub const Options = struct {
    /// The window's size in pixels. 0 while it is minimized: `acquire` returns null.
    width: u32,
    height: u32,
    /// When the surface lacks it: mailbox instead of immediate, else FIFO, which every surface has.
    present_mode: c.WGPUPresentMode = c.WGPUPresentMode_Fifo,
    /// In order of preference.
    formats: []const c.WGPUTextureFormat = &.{ c.WGPUTextureFormat_BGRA8UnormSrgb, c.WGPUTextureFormat_RGBA8UnormSrgb },
    /// Blends the window with what is behind it, with premultiplied alpha, where the system can.
    transparent: bool = false,
};

/// An acquired image. The surface owns both.
pub const Frame = struct { texture: c.WGPUTexture, view: c.WGPUTextureView };

pub const Error = core.Error || error{ DeviceLost, SurfaceLost };

/// `device` must outlive the surface and not move. The caller calls `deinit`.
pub fn init(device: *Device, window: NativeWindow) error{SurfaceLost}!Surface {
    const handle = if (core.is_web) create(device, c.WGPUEmscriptenSurfaceSourceCanvasHTMLSelector{
        .chain = .{ .sType = c.WGPUSType_EmscriptenSurfaceSourceCanvasHTMLSelector },
        .selector = core.text(window.canvas),
    }) else switch (window) {
        .canvas => unreachable, // only the web has a value for it
        .wayland => |w| create(device, c.WGPUSurfaceSourceWaylandSurface{
            .chain = .{ .sType = c.WGPUSType_SurfaceSourceWaylandSurface },
            .display = w.display,
            .surface = w.surface,
        }),
        .xlib => |w| create(device, c.WGPUSurfaceSourceXlibWindow{
            .chain = .{ .sType = c.WGPUSType_SurfaceSourceXlibWindow },
            .display = w.display,
            .window = w.window,
        }),
        .xcb => |w| create(device, c.WGPUSurfaceSourceXCBWindow{
            .chain = .{ .sType = c.WGPUSType_SurfaceSourceXCBWindow },
            .connection = w.connection,
            .window = w.window,
        }),
        .win32 => |w| create(device, c.WGPUSurfaceSourceWindowsHWND{
            .chain = .{ .sType = c.WGPUSType_SurfaceSourceWindowsHWND },
            .hinstance = w.hinstance,
            .hwnd = w.hwnd,
        }),
        .android => |w| create(device, c.WGPUSurfaceSourceAndroidNativeWindow{
            .chain = .{ .sType = c.WGPUSType_SurfaceSourceAndroidNativeWindow },
            .window = w,
        }),
        .metal_layer => |layer| create(device, c.WGPUSurfaceSourceMetalLayer{
            .chain = .{ .sType = c.WGPUSType_SurfaceSourceMetalLayer },
            .layer = layer,
        }),
    };
    return .{
        .handle = handle orelse return error.SurfaceLost,
        .device = device,
        .options = undefined,
        .format = c.WGPUTextureFormat_Undefined,
        .is_stale = true,
        .frame = null,
    };
}

fn create(device: *const Device, source: anytype) c.WGPUSurface {
    var chained = source;
    return c.wgpuInstanceCreateSurface(device.instance, &.{ .nextInChain = &chained.chain });
}

/// The GPU must be idle.
pub fn deinit(self: *Surface) void {
    self.dropFrame();
    core.release(self.handle);
    self.* = undefined;
}

/// Once the device is open: picks the format. Call it again to change the options.
pub fn configure(self: *Surface, options: Options) error{SurfaceFormatUnsupported}!void {
    const offered = self.capabilities();
    defer c.wgpuSurfaceCapabilitiesFreeMembers(offered);
    self.format = for (options.formats) |format| {
        // A browser copies every frame that is not in the format it lists first.
        const count = if (core.is_web) 1 else offered.formatCount;
        if (contains(offered.formats, count, storedAs(format))) break format;
    } else return error.SurfaceFormatUnsupported;
    self.options = options;
    self.is_stale = true;
}

/// Takes effect at the next `acquire`.
pub fn resize(self: *Surface, width: u32, height: u32) void {
    if (self.options.width == width and self.options.height == height) return;
    self.options.width = width;
    self.options.height = height;
    self.is_stale = true;
}

/// The window's next image, or null when there is none to draw into. Valid until `present`.
pub fn acquire(self: *Surface) Error!?Frame {
    self.dropFrame();
    // An outdated surface works again once it is configured.
    for (0..3) |_| {
        if (self.options.width == 0 or self.options.height == 0) return null;
        if (self.is_stale) try self.apply();
        var current: c.WGPUSurfaceTexture = .{};
        c.wgpuSurfaceGetCurrentTexture(self.handle, &current);
        switch (current.status) {
            c.WGPUSurfaceGetCurrentTextureStatus_SuccessOptimal,
            c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal,
            => {
                self.is_stale = current.status == c.WGPUSurfaceGetCurrentTextureStatus_SuccessSuboptimal;
                self.frame = .{ .texture = current.texture, .view = c.wgpuTextureCreateView(current.texture, &.{
                    .format = self.format,
                    .mipLevelCount = 1,
                    .arrayLayerCount = 1,
                }) };
                return self.frame;
            },
            c.WGPUSurfaceGetCurrentTextureStatus_Timeout => return null,
            else => {
                if (!core.is_web and current.status == c.WGPUSurfaceGetCurrentTextureStatus_Occluded) return null;
                core.release(current.texture);
                self.is_stale = true;
            },
        }
        try self.device.checkLost();
    }
    return error.SurfaceLost;
}

/// Shows the image, once what draws into it was submitted. A browser does it by itself.
pub fn present(self: *Surface) error{SurfaceLost}!void {
    defer self.dropFrame();
    if (!core.is_web and c.wgpuSurfacePresent(self.handle) != c.WGPUStatus_Success) return error.SurfaceLost;
}

fn dropFrame(self: *Surface) void {
    const frame = self.frame orelse return;
    core.release(frame.view);
    core.release(frame.texture);
    self.frame = null;
}

fn apply(self: *Surface) core.Error!void {
    const offered = self.capabilities();
    defer c.wgpuSurfaceCapabilitiesFreeMembers(offered);
    const mode: c.WGPUPresentMode = for ([_]c.WGPUPresentMode{ self.options.present_mode, c.WGPUPresentMode_Mailbox }) |mode| {
        // Only immediate falls back to mailbox: the others wait for the display.
        if (mode != self.options.present_mode and self.options.present_mode != c.WGPUPresentMode_Immediate) continue;
        if (contains(offered.presentModes, offered.presentModeCount, mode)) break mode;
    } else c.WGPUPresentMode_Fifo;
    const premultiplied = c.WGPUCompositeAlphaMode_Premultiplied;
    const blends = self.options.transparent and contains(offered.alphaModes, offered.alphaModeCount, premultiplied);
    try self.device.scoped(c.wgpuSurfaceConfigure, .{ self.handle, &.{
        .device = self.device.handle,
        .format = storedAs(self.format),
        .viewFormatCount = @intFromBool(core.is_web),
        .viewFormats = &self.format,
        .usage = c.WGPUTextureUsage_RenderAttachment |
            (offered.usages & (c.WGPUTextureUsage_CopySrc | c.WGPUTextureUsage_CopyDst)),
        .width = self.options.width,
        .height = self.options.height,
        .presentMode = mode,
        .alphaMode = if (blends) premultiplied else c.WGPUCompositeAlphaMode_Auto,
    } });
    self.is_stale = false;
}

/// A canvas has no sRGB formats, but takes such a view of the same bytes.
fn storedAs(format: c.WGPUTextureFormat) c.WGPUTextureFormat {
    return if (!core.is_web) format else switch (format) {
        c.WGPUTextureFormat_BGRA8UnormSrgb => c.WGPUTextureFormat_BGRA8Unorm,
        c.WGPUTextureFormat_RGBA8UnormSrgb => c.WGPUTextureFormat_RGBA8Unorm,
        else => format,
    };
}

/// The caller frees its members.
fn capabilities(self: *const Surface) c.WGPUSurfaceCapabilities {
    var offered: c.WGPUSurfaceCapabilities = .{};
    _ = c.wgpuSurfaceGetCapabilities(self.handle, self.device.adapter, &offered);
    return offered;
}

fn contains(items: anytype, count: usize, wanted: std.meta.Elem(@TypeOf(items))) bool {
    return count > 0 and std.mem.findScalar(@TypeOf(wanted), items[0..count], wanted) != null;
}
