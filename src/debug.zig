//! Names, labels and messages: makes validation output and RenderDoc captures readable.
//!
//! ```zig
//! debug.setName(vkd, pipeline.handle, "shadow pipeline", .{});
//! debug.beginLabel(cb.cmd, "shadows");
//! defer debug.endLabel(cb.cmd);
//! ```
//!
//! Without `Capabilities.debug_utils`, names and labels do nothing, so call them unconditionally.
//! For a crash on the GPU, see `Device.logFaults`. To capture frames from inside the app, see `RenderDoc`.

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");

const validation_log = std.log.scoped(.zvkpu_validation);

/// Longer names are cut.
const max_name = 128;

/// The messenger settings. `Instance` uses them twice: in the create chain and for the real messenger.
pub fn messengerCreateInfo() vk.DebugUtilsMessengerCreateInfoEXT {
    return .{
        // Info and verbose are left out: the loader sends dozens of them for every instance.
        .message_severity = .{ .warning_ext = true, .error_ext = true },
        .message_type = .{ .general_ext = true, .validation_ext = true, .performance_ext = true },
        .pfn_user_callback = onMessage,
    };
}

/// Names a Vulkan object: `setName(vkd, image.handle, "texture {d}", .{index})`. Every `memory.Buffer` of a block
/// shares one `VkBuffer`, so a name on `buffer.handle` names the whole block.
pub fn setName(device: vk.DeviceProxy, handle: anytype, comptime fmt: []const u8, args: anytype) void {
    if (device.wrapper.dispatch.vkSetDebugUtilsObjectNameEXT == null) return;
    var buffer: [max_name:0]u8 = undefined;
    const name = std.fmt.bufPrint(&buffer, fmt, args) catch &buffer;
    buffer[name.len] = 0;
    // A missing name is no reason to fail.
    device.setDebugUtilsObjectNameEXT(&.{
        .object_type = comptime objectType(@TypeOf(handle)),
        .object_handle = @intCast(@backingInt(handle)),
        .p_object_name = &buffer,
    }) catch {};
}

/// Starts a named group of commands. Every label needs its `endLabel`, in the same command buffer.
pub fn beginLabel(cmd: vk.CommandBufferProxy, name: [:0]const u8) void {
    if (cmd.wrapper.dispatch.vkCmdBeginDebugUtilsLabelEXT == null) return;
    cmd.beginDebugUtilsLabelEXT(&.{ .p_label_name = name, .color = @splat(0) });
}

/// Closes the label that `beginLabel` opened last.
pub fn endLabel(cmd: vk.CommandBufferProxy) void {
    if (cmd.wrapper.dispatch.vkCmdEndDebugUtilsLabelEXT == null) return;
    cmd.endDebugUtilsLabelEXT();
}

/// Marks a single point between two commands.
pub fn insertLabel(cmd: vk.CommandBufferProxy, name: [:0]const u8) void {
    if (cmd.wrapper.dispatch.vkCmdInsertDebugUtilsLabelEXT == null) return;
    cmd.insertDebugUtilsLabelEXT(&.{ .p_label_name = name, .color = @splat(0) });
}

/// RenderDoc's in-app API, when the app was started from RenderDoc (or has its layer injected). Bind a key to
/// `triggerCapture`, or wrap work that never presents, such as a compute job, in `startCapture` and `endCapture`. The
/// captures show the names and labels set above.
///
/// ```zig
/// const renderdoc = zvkpu.debug.RenderDoc.load(); // null when RenderDoc is not there
/// if (renderdoc) |rd| if (key_pressed) rd.triggerCapture();
/// ```
///
/// https://renderdoc.org/docs/in_application_api.html
pub const RenderDoc = struct {
    api: *const Api,

    /// `RENDERDOC_API_1_1_2`: the entries before and after the ones zvkpu calls are only placeholders. Their order is
    /// fixed by `renderdoc_app.h`, which only ever appends.
    const Api = extern struct {
        get_api_version: *const fn (major: *c_int, minor: *c_int, patch: *c_int) callconv(.c) void,
        unused_options: [8]?*const anyopaque,
        /// RemoveHooks, UnloadCrashHandler, Set/GetCaptureFilePathTemplate, GetNumCaptures, GetCapture.
        unused_paths: [6]?*const anyopaque,
        trigger_capture: *const fn () callconv(.c) void,
        unused_ui: [3]?*const anyopaque,
        start_frame_capture: *const fn (device: ?*anyopaque, window: ?*anyopaque) callconv(.c) void,
        is_frame_capturing: *const fn () callconv(.c) u32,
        end_frame_capture: *const fn (device: ?*anyopaque, window: ?*anyopaque) callconv(.c) u32,
        trigger_multi_frame_capture: *const fn (frames: u32) callconv(.c) void,

        comptime {
            // Positions in the header, counted in function pointers.
            const size = @sizeOf(usize);
            std.debug.assert(@offsetOf(Api, "trigger_capture") == 15 * size);
            std.debug.assert(@offsetOf(Api, "start_frame_capture") == 19 * size);
            std.debug.assert(@offsetOf(Api, "end_frame_capture") == 21 * size);
            std.debug.assert(@offsetOf(Api, "trigger_multi_frame_capture") == 22 * size);
        }
    };

    const version_1_1_2 = 10102;
    const GetApi = *const fn (version: c_int, out: *?*const Api) callconv(.c) c_int;

    /// The API of a RenderDoc already in the process, or null. Never loads RenderDoc itself: started without it, the
    /// app runs as usual.
    pub fn load() ?RenderDoc {
        const get_api: GetApi = @ptrCast(@alignCast(findLoaded() orelse return null));
        var api: ?*const Api = null;
        if (get_api(version_1_1_2, &api) != 1) return null;
        return .{ .api = api orelse return null };
    }

    /// Captures the next frame that is presented.
    pub fn triggerCapture(self: RenderDoc) void {
        self.api.trigger_capture();
    }

    /// Captures the next `frames` presented frames.
    pub fn triggerFrames(self: RenderDoc, frames: u32) void {
        self.api.trigger_multi_frame_capture(frames);
    }

    /// Starts a capture now, for work between two presents or with none at all. One device and no window: RenderDoc
    /// takes the only ones it knows.
    pub fn startCapture(self: RenderDoc) void {
        self.api.start_frame_capture(null, null);
    }

    /// Ends what `startCapture` began. False when the capture failed.
    pub fn endCapture(self: RenderDoc) bool {
        return self.api.end_frame_capture(null, null) == 1;
    }

    /// Between `startCapture` and `endCapture`, or while RenderDoc captures a frame of its own accord.
    pub fn isCapturing(self: RenderDoc) bool {
        return self.api.is_frame_capturing() == 1;
    }

    fn findLoaded() ?*const anyopaque {
        if (builtin.os.tag == .windows) {
            const module = GetModuleHandleA("renderdoc.dll") orelse return null;
            return GetProcAddress(module, "RENDERDOC_GetAPI");
        }
        if (!builtin.link_libc) return null;
        // On Android RenderDoc arrives as a layer with its own name.
        const name = if (builtin.abi.isAndroid()) "libVkLayer_GLES_RenderDoc.so" else "librenderdoc.so";
        const library = std.c.dlopen(name, .{ .NOW = true, .NOLOAD = true }) orelse return null;
        return std.c.dlsym(library, "RENDERDOC_GetAPI");
    }

    extern "kernel32" fn GetModuleHandleA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
};

fn objectType(comptime Handle: type) vk.ObjectType {
    return switch (Handle) {
        vk.Queue => .queue,
        vk.CommandBuffer => .command_buffer,
        vk.CommandPool => .command_pool,
        vk.Semaphore => .semaphore,
        vk.Fence => .fence,
        vk.QueryPool => .query_pool,
        vk.DeviceMemory => .device_memory,
        vk.Buffer => .buffer,
        vk.Image => .image,
        vk.ImageView => .image_view,
        vk.Sampler => .sampler,
        vk.DescriptorSet => .descriptor_set,
        vk.DescriptorSetLayout => .descriptor_set_layout,
        vk.DescriptorPool => .descriptor_pool,
        vk.ShaderModule => .shader_module,
        vk.PipelineLayout => .pipeline_layout,
        vk.PipelineCache => .pipeline_cache,
        vk.Pipeline => .pipeline,
        vk.SwapchainKHR => .swapchain_khr,
        vk.AccelerationStructureKHR => .acceleration_structure_khr,
        else => @compileError("not a Vulkan object that can be named: " ++ @typeName(Handle)),
    };
}

/// Runs inside Vulkan calls, possibly on several threads. It must not call Vulkan.
fn onMessage(
    severity: vk.DebugUtilsMessageSeverityFlagsEXT,
    _: vk.DebugUtilsMessageTypeFlagsEXT,
    data: ?*const vk.DebugUtilsMessengerCallbackDataEXT,
    _: ?*anyopaque,
) callconv(vk.vulkan_call_conv) vk.Bool32 {
    const message = data orelse return .false;
    const id = message.p_message_id_name orelse "no id";
    const text = message.p_message orelse "";

    // Zig's test runner fails a run that logged an error, so validation errors fail tests with no extra code.
    if (severity.error_ext) {
        validation_log.err("[{s}] {s}", .{ id, text });
    } else if (severity.warning_ext) {
        validation_log.warn("[{s}] {s}", .{ id, text });
    } else {
        validation_log.debug("[{s}] {s}", .{ id, text });
    }

    // True would make the Vulkan call that triggered the message fail. Only layer developers want that.
    return .false;
}

test "RenderDoc is absent unless the app runs under it" {
    try std.testing.expectEqual(null, RenderDoc.load());
}
