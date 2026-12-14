//! Names, labels and messages: makes validation output and RenderDoc captures readable.
//!
//! Helpers to write
//! - `messengerCreateInfo()`: used by `Instance` twice, in the create chain and for the real messenger.
//! - The callback: maps severity to `std.log` (`error_ext` -> `err`, `warning_ext` -> `warn`, others -> `debug`).
//!   Always return `VK_FALSE`.
//! - `setName(device, handle, name)`: names any object. Take the handle as `anytype` and find its object type at
//!   comptime.
//! - `beginLabel` / `endLabel`: groups commands in RenderDoc and Nsight.
//! - `reportDeviceLost`: called once, when any call returns `error.DeviceLost`.
//!
//! Today's approach
//! - VK_KHR_device_fault replaces the EXT version. After a lost device, `vkGetDeviceFaultReportsKHR` can say which GPU
//!   address failed. Compare it with your live buffers: with GPU pointers this is the fastest way to find the bug.
//! - VK_EXT_device_address_binding_report tells you which object owned an address.
//! - Make every helper an empty function in release builds, decided at comptime.
//!
//! Watch out
//! - The callback runs inside Vulkan calls and possibly on several threads. Do not call Vulkan from it.
//! - In tests, count the errors and fail the test when there are any.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkDebugger/` (messenger, object names) and `VkDebugMode/` (a counting
//!   allocator for `VkAllocationCallbacks`, behind `AURA_ENABLE_DEBUG_MODE`).
//! - The "count the errors in tests" rule above exists in 0.13 as `gpu::apiErrors()`, an atomic counter that both the
//!   Vulkan messenger and WebGPU's uncaptured-error callback increment.
//!
//! Tools
//! - std: `std.log.scoped(.zvkpu_validation)`, and `std.debug.dumpCurrentStackTrace` on errors, which shows the exact Zig line
//!   that made the bad call.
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
