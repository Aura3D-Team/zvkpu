//! Names, labels and messages: makes validation output and RenderDoc captures readable.
//!
//! Links
//! - Debug utils: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_debug_utils.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/debug_utils
//! - Device fault: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_device_fault.html
//! - RenderDoc: https://renderdoc.org/docs/index.html

const std = @import("std");
const vk = @import("vulkan");

const validation_log = std.log.scoped(.zvkpu_validation);

/// The messenger settings. `Instance` uses them twice: in the create chain and for the real messenger.
pub fn messengerCreateInfo() vk.DebugUtilsMessengerCreateInfoEXT {
    return .{
        // Info and verbose are left out: the loader sends dozens of them for every instance.
        .message_severity = .{ .warning_ext = true, .error_ext = true },
        .message_type = .{ .general_ext = true, .validation_ext = true, .performance_ext = true },
        .pfn_user_callback = onMessage,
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
