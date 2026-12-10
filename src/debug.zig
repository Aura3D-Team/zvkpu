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
//! Tools
//! - std: `std.log.scoped(.zvkpu_validation)`, and `std.debug.dumpCurrentStackTrace` on errors, which shows the exact Zig line
//!   that made the bad call.
//!
//! Links
//! - Debug utils: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_debug_utils.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/debug_utils
//! - Device fault: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_device_fault.html
//! - RenderDoc: https://renderdoc.org/docs/index.html
