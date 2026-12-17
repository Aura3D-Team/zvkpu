//! Names, labels and messages: makes validation output and RenderDoc captures readable.
//!
//! ```zig
//! debug.setName(vkd, pipeline.handle, "shadow pipeline", .{});
//! debug.beginLabel(cb.cmd, "shadows");
//! defer debug.endLabel(cb.cmd);
//! ```
//!
//! Without `Capabilities.debug_utils`, as in release builds, names and labels do nothing, so call them unconditionally.
//! For a crash on the GPU, see `Device.logFaults`.
//!
//! Links
//! - Debug utils: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_debug_utils.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/debug_utils
//! - RenderDoc: https://renderdoc.org/docs/index.html

const std = @import("std");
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

/// Names a Vulkan object: `setName(vkd, image.handle, "texture {d}", .{index})`. Every `memory.Buffer` of a block shares
/// one `VkBuffer`, so a name on `buffer.handle` names the whole block.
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

pub fn endLabel(cmd: vk.CommandBufferProxy) void {
    if (cmd.wrapper.dispatch.vkCmdEndDebugUtilsLabelEXT == null) return;
    cmd.endDebugUtilsLabelEXT();
}

/// Marks a single point between two commands.
pub fn insertLabel(cmd: vk.CommandBufferProxy, name: [:0]const u8) void {
    if (cmd.wrapper.dispatch.vkCmdInsertDebugUtilsLabelEXT == null) return;
    cmd.insertDebugUtilsLabelEXT(&.{ .p_label_name = name, .color = @splat(0) });
}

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
