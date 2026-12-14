//! A `VkImage`, its memory, and its format, extent and mip count.
//!
//! Design
//! - With `unified_image_layouts`, an image goes UNDEFINED -> GENERAL once and stays there. Only swapchain images
//!   still change, to PRESENT_SRC. That removes layout tracking, the most error-prone part of old Vulkan code.
//! - Without it, transition to the real layouts through `sync.zig`. Keep the current layout in this struct so the
//!   fallback stays in one place.
//! - With the descriptor heap you need no `VkImageView` to sample: the descriptor is written straight from a
//!   `VkImageViewCreateInfo`. Attachments still need a view.
//! - Uploads: `vkCmdCopyBufferToImage2` from an upload buffer is the general path. With `host_image_copy` the CPU
//!   writes the image directly, with no staging buffer and no queue.
//!
//! Watch out
//! - Check the format with `vkGetPhysicalDeviceFormatProperties2` before using it for storage or blending.
//! - Use `D32_SFLOAT` with reversed Z. Avoid combined depth-stencil unless you use stencil.
//! - Transient attachments (MSAA color, depth you never read) should be `TRANSIENT_ATTACHMENT` with lazily allocated
//!   memory on mobile. They then cost no RAM.
//! - sRGB textures use an `_SRGB` format. Normal and roughness maps use `_UNORM`.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkTextureStore/` (sampled textures, mips, readback) and
//!   `VkWindowAttachments/` (MSAA colour and depth). 0.13 tracks layouts by hand; unified image layouts would delete
//!   most of that code.
//! - Textures are uploaded through the staging batch (`VkUploadQueue`), which is submitted with the next frame, so a
//!   texture created between frames costs no wait.
//!
//! Tools
//! - std: `std.math.log2_int(u32, @max(width, height)) + 1` is the full mip count.
//!
//! Links
//! - Images: https://docs.vulkan.org/spec/latest/chapters/resources.html
//! - Unified layouts: https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_unified_image_layouts.html
//! - Announcement, with the exceptions: https://www.khronos.org/blog/so-long-image-layouts-simplifying-vulkan-synchronisation
//! - Host image copy: https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_host_image_copy.html
//! - Formats: https://docs.vulkan.org/guide/latest/formats.html
