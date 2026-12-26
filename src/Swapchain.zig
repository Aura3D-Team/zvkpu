//! The images on screen. Takes a `vk.SurfaceKHR` from the app and never creates a window.
//!
//! A frame is `acquire`, one submission, then `present`:
//!
//! ```zig
//! const frame = try swapchain.acquire() orelse return; // no size: skip the frame
//! // record: transition .present -> .color_attachment, draw, then .color_attachment -> .present
//! _ = try queue.submit(.{ .commands = &.{cmd}, .wait_for = &.{frame.acquired}, .signal = &.{frame.rendered} });
//! try swapchain.present(frame);
//! ```
//!
//! Every binary semaphore belongs to one image of one swapchain, so the app keeps none of its own.
//!
//! With VK_KHR_swapchain_maintenance1 present fences, resizing never waits for the GPU. Without them (many phones),
//! replacing a swapchain waits for the queue once. `waitShown` blocks until an earlier frame is on screen, for low
//! latency.

const Swapchain = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const Queue = @import("Queue.zig");

const log = std.log.scoped(.zvkpu_swapchain);

/// How long a wait for a present stays silent before it logs.
const patience_ns = 5 * std.time.ns_per_s;

/// The swapchain in use. Its handle is null while there is nothing to show: no size yet, or a replaced surface.
current: Generation,
/// Replaced swapchains whose presents are not done yet.
retired: std.ArrayList(Generation),
/// Fixed by the latest build.
format: vk.SurfaceFormatKHR,
extent: vk.Extent2D,
present_mode: vk.PresentModeKHR,
/// The present mode the surface was last found to lack, so that rebuilding does not repeat the warning.
refused_mode: ?vk.PresentModeKHR,
/// The surface's rotation at the latest build. The images are not pre-rotated: the compositor turns them.
transform: vk.SurfaceTransformFlagsKHR,
/// What the app asked for. The next build follows it.
options: Options,
surface: vk.SurfaceKHR,
/// The semaphore the next acquire signals. See `take`.
spare: vk.Semaphore,
/// Build again before the next acquire.
stale: bool,
/// The index of the image acquired and not yet presented.
held: ?u32,
/// Whether presents signal a fence. Without them, a replaced swapchain is freed after waiting for the queue.
has_fences: bool,
/// Whether the device can wait for presents. The surface has its own say: see `Generation.can_wait`.
can_wait: bool,
/// The number of the latest present. The first is 1.
last_present: u64,
device: vk.DeviceProxy,
instance: vk.InstanceProxy,
physical_device: vk.PhysicalDevice,
queue: *Queue,
allocator: std.mem.Allocator,

/// What `init` aims for. The surface decides what is possible.
pub const Options = struct {
    /// The window's size in pixels. 0x0 means minimized: `acquire` returns null. The surface decides the size where it
    /// can; this one is used where it leaves the size to the app (Wayland).
    extent: vk.Extent2D,
    /// When the surface lacks it: mailbox instead of immediate, which also never waits for the display, as Wayland
    /// compositors often have only that. Else FIFO, which every surface has.
    present_mode: vk.PresentModeKHR = .fifo_khr,
    /// In order of preference. The surface's first format when it has none of them. Must outlive the swapchain.
    formats: []const vk.SurfaceFormatKHR = &.{
        .{ .format = .b8g8r8a8_srgb, .color_space = .srgb_nonlinear_khr },
        .{ .format = .r8g8b8a8_srgb, .color_space = .srgb_nonlinear_khr },
    },
    usage: vk.ImageUsageFlags = .{ .color_attachment = true },
    /// Blends the window with what is behind it, with premultiplied alpha.
    transparent: bool = false,
};

/// One swapchain and what belongs to its images.
pub const Generation = struct {
    handle: vk.SwapchainKHR,
    images: []Image,
    /// The number of its first present.
    first_present: u64,
    /// Whether `waitShown` can wait for its presents.
    can_wait: bool,

    const empty: Generation = .{ .handle = .null, .images = &.{}, .first_present = 0, .can_wait = false };
};

/// One image of the window, and what tells when it is free again.
pub const Image = struct {
    handle: vk.Image,
    view: vk.ImageView,
    /// Signaled by the acquire that last returned this image.
    acquired: vk.Semaphore,
    /// Signaled when drawing into it ends. Its present waits for it.
    rendered: vk.Semaphore,
    /// Signaled when its last present is done with the image and both semaphores. `.null` without present fences.
    presented: vk.Fence,
    /// A present that signals `presented` was queued. Without one, nothing ever will.
    is_queued: bool,
};

/// An acquired image. Hand it back to `present`.
pub const Frame = struct {
    index: u32,
    image: vk.Image,
    view: vk.ImageView,
    /// Wait for it in the submission that draws into `image`. Its stage is the one `sync.ImageUse.present` starts at.
    acquired: Queue.SemaphoreUse,
    /// Signal it from that same submission.
    rendered: Queue.SemaphoreUse,
};

/// `error.SurfaceLostKHR` from `acquire` or `present`: make a new surface and call `replaceSurface`.
pub const Error = error{
    /// The queue cannot present to the surface, or the device was created without one.
    PresentUnsupported,
    /// The surface cannot make images with `Options.usage`.
    UsageUnsupported,
    /// The surface cannot blend with what is behind it.
    TransparencyUnsupported,
} || std.mem.Allocator.Error ||
    vk.InstanceWrapper.GetPhysicalDeviceSurfaceSupportKHRError ||
    vk.InstanceWrapper.GetPhysicalDeviceSurfaceCapabilitiesKHRError ||
    vk.InstanceWrapper.GetPhysicalDeviceSurfaceCapabilities2KHRError ||
    vk.InstanceWrapper.GetPhysicalDeviceSurfaceFormatsKHRError ||
    vk.InstanceWrapper.GetPhysicalDeviceSurfacePresentModesKHRError ||
    vk.DeviceWrapper.CreateSwapchainKHRError ||
    vk.DeviceWrapper.GetSwapchainImagesKHRError ||
    vk.DeviceWrapper.CreateImageViewError ||
    vk.DeviceWrapper.CreateSemaphoreError ||
    vk.DeviceWrapper.CreateFenceError ||
    vk.DeviceWrapper.WaitForFencesError ||
    vk.DeviceWrapper.ResetFencesError ||
    vk.DeviceWrapper.GetFenceStatusError ||
    vk.DeviceWrapper.AcquireNextImage2KHRError ||
    vk.DeviceWrapper.QueuePresentKHRError ||
    vk.DeviceWrapper.QueueWaitIdleError ||
    vk.DeviceWrapper.WaitForPresent2KHRError;

/// Builds the swapchain, unless the window has no size yet. `queue` presents and must be able to reach `surface`:
/// `device.queues.graphics` can, when the device was created with this surface. The device, the queue and the surface
/// must outlive the result. The caller calls `deinit`.
pub fn init(
    allocator: std.mem.Allocator,
    device: *const Device,
    queue: *Queue,
    surface: vk.SurfaceKHR,
    options: Options,
) Error!Swapchain {
    if (!device.capabilities.swapchain) return error.PresentUnsupported;
    const vkd = device.proxy();
    var self: Swapchain = .{
        .current = .empty,
        .retired = .empty,
        .format = .{ .format = .undefined, .color_space = .srgb_nonlinear_khr },
        .extent = .{ .width = 0, .height = 0 },
        .present_mode = .fifo_khr,
        .refused_mode = null,
        .transform = .{},
        .options = options,
        .surface = surface,
        .spare = try vkd.createSemaphore(&.{}, null),
        .stale = true,
        .held = null,
        .has_fences = device.capabilities.swapchain_maintenance1,
        .can_wait = device.capabilities.present_wait2,
        .last_present = 0,
        .device = vkd,
        .instance = device.instance,
        .physical_device = device.physical_device,
        .queue = queue,
        .allocator = allocator,
    };
    errdefer self.deinit();
    try self.checkSupport(surface);
    try self.build();
    return self;
}

/// Waits for every present, then destroys all swapchains. Destroy it before the surface and the device.
pub fn deinit(self: *Swapchain) void {
    self.destroyAll();
    self.device.destroySemaphore(self.spare, null);
    self.retired.deinit(self.allocator);
    self.* = undefined;
}

/// Starts a frame: the image to draw into, or null when the window has no size. Builds again first if the window
/// changed. Every frame it returns must go to `present` before the next `acquire`, even one not drawn: then submit a
/// batch with no commands that waits for `acquired` and signals `rendered`.
pub fn acquire(self: *Swapchain) Error!?Frame {
    std.debug.assert(self.held == null);
    try self.collect();

    // Out of date right after a build means the window changed again meanwhile. Try once more, then skip the frame.
    for (0..2) |_| {
        if (self.stale) try self.build();
        if (self.stale) return null;

        const result = self.device.acquireNextImage2KHR(&.{
            .swapchain = self.current.handle,
            .timeout = std.math.maxInt(u64),
            .semaphore = self.spare,
            .device_mask = 1,
        }) catch |err| switch (err) {
            error.OutOfDateKHR => {
                self.stale = true;
                continue;
            },
            else => return err,
        };
        // Suboptimal is left to `present`, which reports it too.
        return self.take(result.image_index);
    }
    return null;
}

/// Ends the frame: shows it once its `rendered` semaphore is signaled. When the window changed, the next `acquire`
/// builds again.
pub fn present(self: *Swapchain, frame: Frame) Error!void {
    std.debug.assert(self.held == frame.index);
    self.held = null;
    const image = &self.current.images[frame.index];

    if (image.is_queued) {
        // The image came back from the presentation engine since its last present, so this rarely waits.
        try self.waitPresented(image);
        try self.device.resetFences(&.{image.presented});
        image.is_queued = false;
    }

    const number = self.last_present + 1;
    var next: ?*const anyopaque = null;
    const fence: vk.SwapchainPresentFenceInfoKHR = .{ .swapchain_count = 1, .p_fences = @ptrCast(&image.presented) };
    if (self.has_fences) next = &fence;
    const id: vk.PresentId2KHR = .{ .p_next = next, .swapchain_count = 1, .p_present_ids = @ptrCast(&number) };
    if (self.current.can_wait) next = &id;

    const result = self.queue.present(&.{
        .p_next = next,
        .wait_semaphore_count = 1,
        .p_wait_semaphores = @ptrCast(&image.rendered),
        .swapchain_count = 1,
        .p_swapchains = @ptrCast(&self.current.handle),
        .p_image_indices = @ptrCast(&frame.index),
    }) catch |err| switch (err) {
        // Both refuse the image but still queue the present, so its fence still signals.
        error.OutOfDateKHR, error.SurfaceLostKHR => {
            image.is_queued = self.has_fences;
            self.last_present = number;
            self.stale = true;
            return if (err == error.OutOfDateKHR) {} else err;
        },
        // Nothing was queued: the image stays acquired, and its semaphore signaled. Only a new swapchain gets rid of
        // both, once the drawing is done.
        else => {
            self.stale = true;
            self.queue.waitIdle() catch {}; // `err` says more
            return err;
        },
    };
    image.is_queued = self.has_fences;
    self.last_present = number;
    if (result == .suboptimal_khr) try self.checkSurface();
}

/// Waits until present `number`, such as `last_present`, is on screen, or `timeout_ns` passed: then it returns false.
/// Waiting for `last_present` at the start of a frame, before reading the input, keeps at most one frame queued. True
/// at once where the system cannot tell, and for a swapchain that was replaced since.
pub fn waitShown(self: *const Swapchain, number: u64, timeout_ns: u64) Error!bool {
    std.debug.assert(number <= self.last_present);
    if (!self.current.can_wait or number < self.current.first_present) return true;
    const result = self.device.waitForPresent2KHR(self.current.handle, &.{
        .present_id = number,
        .timeout = timeout_ns,
    }) catch |err| switch (err) {
        // Never to be shown. The next `acquire` deals with the cause.
        error.OutOfDateKHR => return true,
        else => return err,
    };
    return result != .timeout;
}

/// The window's new size in pixels. Cheap, and free when the size did not change: call it on every window event, or
/// every frame. The swapchain is built again at the next `acquire`, between frames.
pub fn resize(self: *Swapchain, extent: vk.Extent2D) void {
    if (std.meta.eql(extent, self.options.extent)) return;
    self.options.extent = extent;
    self.stale = true;
}

/// Takes effect at the next `acquire`.
pub fn setPresentMode(self: *Swapchain, mode: vk.PresentModeKHR) void {
    if (mode == self.options.present_mode) return;
    self.options.present_mode = mode;
    self.stale = true;
}

/// After `error.SurfaceLostKHR`: waits for the presents to the old surface, destroys its swapchains, and builds for
/// `surface` at the next `acquire`. Destroy the old surface after this returns.
pub fn replaceSurface(self: *Swapchain, surface: vk.SurfaceKHR) Error!void {
    std.debug.assert(self.held == null);
    try self.checkSupport(surface);
    self.destroyAll();
    self.surface = surface;
    self.stale = true;
}

/// Hands out image `index` and moves the semaphore the acquire signaled into it. The image's previous semaphore
/// becomes the spare: getting the image back proves its last present ran, and that present waited for the submission
/// that waited for this semaphore. One spare is therefore enough, whatever the number of frames in flight.
fn take(self: *Swapchain, index: u32) Frame {
    const image = &self.current.images[index];
    std.mem.swap(vk.Semaphore, &self.spare, &image.acquired);
    self.held = index;
    return .{
        .index = index,
        .image = image.handle,
        .view = image.view,
        .acquired = .{ .semaphore = image.acquired, .stages = .{ .color_attachment_output = true } },
        .rendered = .{ .semaphore = image.rendered },
    };
}

/// Builds a swapchain for the current options, replacing the one in use. Leaves `stale` set when the window has no
/// size, so the frame is skipped.
fn build(self: *Swapchain) Error!void {
    std.debug.assert(self.held == null);

    var modes: [16]vk.PresentModeKHR = undefined;
    var mode_count: u32 = modes.len;
    _ = try self.instance.getPhysicalDeviceSurfacePresentModesKHR(
        self.physical_device,
        self.surface,
        &mode_count,
        &modes,
    );
    const mode = choosePresentMode(modes[0..mode_count], self.options.present_mode);
    if (mode != self.options.present_mode and self.refused_mode != self.options.present_mode) {
        log.warn("present mode {any} is not supported: using {any}", .{ self.options.present_mode, mode });
        self.refused_mode = self.options.present_mode;
    }

    const support = try self.querySupport(mode);
    const capabilities = &support.capabilities;

    const extent = chooseExtent(capabilities, self.options.extent);
    if (extent.width == 0 or extent.height == 0) return;

    var formats: [64]vk.SurfaceFormatKHR = undefined;
    var format_count: u32 = formats.len;
    _ = try self.instance.getPhysicalDeviceSurfaceFormatsKHR(
        self.physical_device,
        self.surface,
        &format_count,
        &formats,
    );
    if (format_count == 0) return error.PresentUnsupported;
    const format = chooseFormat(formats[0..format_count], self.options.formats) orelse other: {
        if (formats[0].format != self.format.format)
            log.warn("none of the wanted formats is supported: using {any}", .{formats[0].format});
        break :other formats[0];
    };

    if (!capabilities.supported_usage_flags.contains(self.options.usage)) return error.UsageUnsupported;
    const alpha = try chooseAlpha(capabilities.supported_composite_alpha, self.options.transparent);

    // One image on screen and one to draw into. Mailbox takes two more: Aura3D measured acquire waiting for the
    // compositor otherwise, and the frame rate stopped improving after two.
    var count = capabilities.min_image_count + @as(u32, if (mode == .mailbox_khr) 3 else 1);
    if (capabilities.max_image_count > 0) count = @min(count, capabilities.max_image_count);

    // Room in the list before the call, so the old swapchain can always be kept.
    try self.retired.ensureUnusedCapacity(self.allocator, 1);
    const old = self.current;
    const created = self.device.createSwapchainKHR(&.{
        .flags = .{ .present_id_2_khr = support.can_wait, .present_wait_2_khr = support.can_wait },
        .surface = self.surface,
        .min_image_count = count,
        .image_format = format.format,
        .image_color_space = format.color_space,
        .image_extent = extent,
        .image_array_layers = 1,
        .image_usage = self.options.usage,
        .image_sharing_mode = .exclusive,
        .pre_transform = if (capabilities.supported_transforms.identity_khr)
            .{ .identity_khr = true }
        else
            capabilities.current_transform,
        .composite_alpha = alpha,
        .present_mode = mode,
        .clipped = .true,
        .old_swapchain = old.handle,
    }, null);
    // The old swapchain is retired by the call even when it fails. Its presents may still run.
    if (old.handle != .null) self.retired.appendAssumeCapacity(old);
    self.current = .empty;
    if (!self.has_fences) try self.freeRetired();

    const handle = try created;
    errdefer self.device.destroySwapchainKHR(handle, null);
    // Before `current` changes: a handle in it is destroyed again by `deinit`.
    const images = try self.createImages(handle, format.format);
    self.current = .{
        .handle = handle,
        .images = images,
        .first_present = self.last_present + 1,
        .can_wait = support.can_wait,
    };

    self.format = format;
    self.extent = extent;
    self.present_mode = mode;
    self.transform = capabilities.current_transform;
    self.stale = false;
    log.debug("{d}x{d}, {d} images, {any}, {any}", .{
        extent.width, extent.height, self.current.images.len, mode, format.format,
    });
}

const Support = struct { capabilities: vk.SurfaceCapabilitiesKHR, can_wait: bool };

/// What the surface can do in `mode`: each mode may need a different number of images.
fn querySupport(self: *const Swapchain, mode: vk.PresentModeKHR) Error!Support {
    // Without present fences the instance may lack the newer query too.
    if (!self.has_fences) return .{
        .capabilities = try self.instance.getPhysicalDeviceSurfaceCapabilitiesKHR(self.physical_device, self.surface),
        .can_wait = false,
    };

    var id: vk.SurfaceCapabilitiesPresentId2KHR = .{ .present_id_2_supported = .false };
    var wait: vk.SurfaceCapabilitiesPresentWait2KHR = .{ .p_next = &id, .present_wait_2_supported = .false };
    var result: vk.SurfaceCapabilities2KHR = .{
        .p_next = if (self.can_wait) &wait else null,
        .surface_capabilities = undefined,
    };
    var mode_info: vk.SurfacePresentModeKHR = .{ .present_mode = mode };
    try self.instance.getPhysicalDeviceSurfaceCapabilities2KHR(
        self.physical_device,
        &.{ .p_next = &mode_info, .surface = self.surface },
        &result,
    );
    return .{
        .capabilities = result.surface_capabilities,
        .can_wait = id.present_id_2_supported == .true and wait.present_wait_2_supported == .true,
    };
}

/// Suboptimal is permanent on some surfaces, such as Android's with the identity transform. Building again only when
/// the surface really changed keeps those from rebuilding every frame.
fn checkSurface(self: *Swapchain) Error!void {
    const capabilities = try self.instance.getPhysicalDeviceSurfaceCapabilitiesKHR(self.physical_device, self.surface);
    if (!std.meta.eql(chooseExtent(&capabilities, self.options.extent), self.extent) or
        capabilities.current_transform.toInt() != self.transform.toInt()) self.stale = true;
}

fn checkSupport(self: *const Swapchain, surface: vk.SurfaceKHR) Error!void {
    const supported = try self.instance.getPhysicalDeviceSurfaceSupportKHR(
        self.physical_device,
        self.queue.family,
        surface,
    );
    if (supported != .true) return error.PresentUnsupported;
}

fn createImages(self: *Swapchain, handle: vk.SwapchainKHR, format: vk.Format) Error![]Image {
    var count: u32 = 0;
    _ = try self.device.getSwapchainImagesKHR(handle, &count, null);
    const handles = try self.allocator.alloc(vk.Image, count);
    defer self.allocator.free(handles);
    // The count of a swapchain never changes, so this call fills them all.
    _ = try self.device.getSwapchainImagesKHR(handle, &count, handles.ptr);

    const images = try self.allocator.alloc(Image, count);
    var made: usize = 0;
    errdefer {
        for (images[0..made]) |*image| self.destroyImage(image);
        self.allocator.free(images);
    }
    for (images, handles) |*image, image_handle| {
        image.* = try self.createImage(image_handle, format);
        made += 1;
    }
    return images;
}

fn createImage(self: *Swapchain, handle: vk.Image, format: vk.Format) Error!Image {
    const view = try self.device.createImageView(&.{
        .image = handle,
        .view_type = .@"2d",
        .format = format,
        .components = .{ .r = .identity, .g = .identity, .b = .identity, .a = .identity },
        .subresource_range = .{
            .aspect_mask = .{ .color = true },
            .base_mip_level = 0,
            .level_count = 1,
            .base_array_layer = 0,
            .layer_count = 1,
        },
    }, null);
    errdefer self.device.destroyImageView(view, null);
    const acquired = try self.device.createSemaphore(&.{}, null);
    errdefer self.device.destroySemaphore(acquired, null);
    const rendered = try self.device.createSemaphore(&.{}, null);
    errdefer self.device.destroySemaphore(rendered, null);
    const presented: vk.Fence = if (self.has_fences) try self.device.createFence(&.{}, null) else .null;
    return .{
        .handle = handle,
        .view = view,
        .acquired = acquired,
        .rendered = rendered,
        .presented = presented,
        .is_queued = false,
    };
}

/// Destroys the retired swapchains whose presents are all done. Never waits.
fn collect(self: *Swapchain) Error!void {
    var i: usize = 0;
    while (i < self.retired.items.len) {
        if (try self.isPresented(self.retired.items[i])) {
            var generation = self.retired.swapRemove(i);
            self.destroy(&generation);
        } else i += 1;
    }
}

fn isPresented(self: *const Swapchain, generation: Generation) Error!bool {
    for (generation.images) |image| {
        if (image.is_queued and try self.device.getFenceStatus(image.presented) == .not_ready) return false;
    }
    return true;
}

/// Blocks until the last present of `image` is done. Logs every few seconds meanwhile, so a hang shows.
fn waitPresented(self: *const Swapchain, image: *const Image) Error!void {
    if (!image.is_queued) return;
    var waited_s: u64 = 0;
    while (try self.device.waitForFences(&.{image.presented}, .true, patience_ns) == .timeout) {
        waited_s += patience_ns / std.time.ns_per_s;
        log.warn("still waiting for a present after {d} s", .{waited_s});
    }
}

/// Without present fences, an idle queue is the sign that a swapchain is free.
fn freeRetired(self: *Swapchain) Error!void {
    if (self.retired.items.len == 0) return;
    try self.queue.drain();
    for (self.retired.items) |*generation| self.destroy(generation);
    self.retired.clearRetainingCapacity();
}

fn destroyAll(self: *Swapchain) void {
    // Also covers a frame that was drawn and never presented. A lost device ends up here too.
    self.queue.drain() catch |err| log.warn("the queue did not become idle: {t}", .{err});
    for (self.retired.items) |*generation| self.destroy(generation);
    self.retired.clearRetainingCapacity();
    self.destroy(&self.current);
}

/// Waits for its presents, then destroys it.
fn destroy(self: *Swapchain, generation: *Generation) void {
    for (generation.images) |*image| {
        // A lost device also ends up here, and everything still has to be destroyed.
        self.waitPresented(image) catch |err| log.warn("a present did not finish: {t}", .{err});
    }
    for (generation.images) |*image| self.destroyImage(image);
    if (generation.handle != .null) self.device.destroySwapchainKHR(generation.handle, null);
    self.allocator.free(generation.images);
    generation.* = .empty;
}

fn destroyImage(self: *Swapchain, image: *const Image) void {
    self.device.destroyImageView(image.view, null);
    self.device.destroySemaphore(image.acquired, null);
    self.device.destroySemaphore(image.rendered, null);
    self.device.destroyFence(image.presented, null);
}

fn choosePresentMode(available: []const vk.PresentModeKHR, wanted: vk.PresentModeKHR) vk.PresentModeKHR {
    if (std.mem.findScalar(vk.PresentModeKHR, available, wanted) != null) return wanted;
    return if (wanted == .immediate_khr) choosePresentMode(available, .mailbox_khr) else .fifo_khr;
}

test "a missing present mode falls back to the closest one" {
    const wayland = [_]vk.PresentModeKHR{ .fifo_khr, .mailbox_khr };
    try std.testing.expectEqual(.mailbox_khr, choosePresentMode(&wayland, .immediate_khr));
    try std.testing.expectEqual(.fifo_khr, choosePresentMode(wayland[0..1], .immediate_khr));
    try std.testing.expectEqual(.fifo_khr, choosePresentMode(&wayland, .fifo_relaxed_khr));
}

fn chooseFormat(available: []const vk.SurfaceFormatKHR, wanted: []const vk.SurfaceFormatKHR) ?vk.SurfaceFormatKHR {
    for (wanted) |format| {
        for (available) |offered| {
            if (offered.format == format.format and offered.color_space == format.color_space) return format;
        }
    }
    return null;
}

fn chooseAlpha(supported: vk.CompositeAlphaFlagsKHR, transparent: bool) Error!vk.CompositeAlphaFlagsKHR {
    if (transparent) {
        if (!supported.pre_multiplied_khr) return error.TransparencyUnsupported;
        return .{ .pre_multiplied_khr = true };
    }
    if (supported.opaque_khr) return .{ .opaque_khr = true };
    // Some compositors offer only `inherit`. Take the lowest mode there is.
    const bits = supported.toInt();
    return .fromInt(bits & -%bits);
}

fn chooseExtent(capabilities: *const vk.SurfaceCapabilitiesKHR, window: vk.Extent2D) vk.Extent2D {
    if (window.width == 0 or window.height == 0) return .{ .width = 0, .height = 0 };

    // The surface leaves the size to the app.
    if (capabilities.current_extent.width == std.math.maxInt(u32)) return .{
        .width = std.math.clamp(window.width, capabilities.min_image_extent.width, capabilities.max_image_extent.width),
        .height = std.math.clamp(
            window.height,
            capabilities.min_image_extent.height,
            capabilities.max_image_extent.height,
        ),
    };

    // A display turned a quarter from its panel (a phone in landscape) reports the panel's orientation, while the
    // identity pre-transform reads the image in the window's: built to the panel's, it comes out rotated and
    // stretched. The window says which way round it is.
    var extent = capabilities.current_extent;
    const quarter_turns: vk.SurfaceTransformFlagsKHR = .{
        .rotate_90_khr = true,
        .rotate_270_khr = true,
        .horizontal_mirror_rotate_90_khr = true,
        .horizontal_mirror_rotate_270_khr = true,
    };
    if (capabilities.current_transform.intersect(quarter_turns).toInt() != 0 and
        capabilities.supported_transforms.identity_khr and
        (extent.width >= extent.height) != (window.width >= window.height))
    {
        std.mem.swap(u32, &extent.width, &extent.height);
    }
    return extent;
}

test "extent: a minimized window has no size, even when the surface has one" {
    const capabilities = std.mem.zeroInit(vk.SurfaceCapabilitiesKHR, .{
        .current_extent = .{ .width = 800, .height = 600 },
    });
    try std.testing.expectEqual(
        vk.Extent2D{ .width = 0, .height = 0 },
        chooseExtent(&capabilities, .{ .width = 0, .height = 600 }),
    );
}

test "extent: the window's size is clamped where the surface leaves it open" {
    const capabilities = std.mem.zeroInit(vk.SurfaceCapabilitiesKHR, .{
        .current_extent = .{ .width = std.math.maxInt(u32), .height = std.math.maxInt(u32) },
        .min_image_extent = .{ .width = 1, .height = 1 },
        .max_image_extent = .{ .width = 4096, .height = 4096 },
    });
    try std.testing.expectEqual(
        vk.Extent2D{ .width = 4096, .height = 300 },
        chooseExtent(&capabilities, .{ .width = 5000, .height = 300 }),
    );
}

test "extent: a quarter turn follows the window's orientation" {
    const capabilities = std.mem.zeroInit(vk.SurfaceCapabilitiesKHR, .{
        .current_extent = .{ .width = 1080, .height = 2400 },
        .current_transform = vk.SurfaceTransformFlagsKHR{ .rotate_90_khr = true },
        .supported_transforms = vk.SurfaceTransformFlagsKHR{ .identity_khr = true, .rotate_90_khr = true },
    });
    try std.testing.expectEqual(
        vk.Extent2D{ .width = 2400, .height = 1080 },
        chooseExtent(&capabilities, .{ .width = 2400, .height = 1080 }),
    );
}

test "alpha: inherit when it is all the compositor offers" {
    try std.testing.expectEqual(
        vk.CompositeAlphaFlagsKHR{ .inherit_khr = true },
        try chooseAlpha(.{ .inherit_khr = true }, false),
    );
    try std.testing.expectError(error.TransparencyUnsupported, chooseAlpha(.{ .opaque_khr = true }, true));
}
