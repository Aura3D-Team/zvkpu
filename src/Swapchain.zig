//! The images on screen. Takes a `vk.SurfaceKHR` from the app and never creates a window.
//!
//! Holds: the swapchain, its images and views, one "render finished" semaphore per image, and a list of old
//! swapchains waiting to be destroyed.
//!
//! Frame flow
//! 1. `acquire(semaphore)`: `vkAcquireNextImage2KHR`. The semaphore comes from the frame in flight.
//! 2. Render, with the image going UNDEFINED -> attachment -> PRESENT_SRC.
//! 3. `present`: waits on the semaphore that belongs to that image.
//!
//! Watch out
//! - Index "render finished" semaphores by image, not by frame. The queue fence says nothing about when the display
//!   engine stops using the semaphore. This is the most common swapchain bug.
//! - `error.OutOfDateKHR` means recreate now. `suboptimal_khr` means finish the frame, then recreate.
//! - Pass `old_swapchain` when recreating. Destroy the old one only when its presents are done. With
//!   VK_KHR_swapchain_maintenance1 a present fence tells you exactly when. `vkDeviceWaitIdle` does not cover it.
//! - A minimized window has extent 0x0. Skip rendering and do not create a swapchain.
//! - On Wayland the surface reports extent 0xFFFFFFFF: the size comes from the app, so take it as a parameter.
//! - On Android, handle `preTransform`, or the compositor rotates every frame for you at a cost.
//!
//! Present modes
//! - `fifo`: always available, no tearing. The default.
//! - `fifo_latest_ready_khr`: still vsynced, but shows the newest ready frame. Best default when the device has it.
//! - `mailbox`: low latency without tearing, and it burns power.
//!
//! Frame pacing, optional: VK_KHR_present_wait2 limits latency, VK_EXT_present_timing schedules and measures frames.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkSwapChainManager/`, `VkSurfaceManager/` and `VkFrameSync/` (one
//!   binary semaphore per image, as above).
//! - 0.13 fixed three window bugs that apply here: a resize could rebuild the swapchain while a frame was being
//!   recorded; a failed rebuild threw out of the frame loop instead of recreating the surface; and a minimized window
//!   asked for a 0x0 swapchain (VUID-VkSwapchainCreateInfoKHR-imageExtent-01689). Rebuild only between frames, and
//!   treat "no size" as "skip the frame".
//! - Present modes on real drivers: the NVIDIA driver on Wayland offers no IMMEDIATE, so "uncapped" falls back to
//!   MAILBOX. Order the fallbacks and log the one chosen.
//!
//! Tools
//! - std: `std.math.clamp` fits the app's size into the surface's min and max extent.
//!
//! Links
//! - Window system integration: https://docs.vulkan.org/spec/latest/chapters/VK_KHR_surface/wsi.html
//! - Semaphore reuse: https://docs.vulkan.org/guide/latest/swapchain_semaphore_reuse.html
//! - swapchain_maintenance1: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_swapchain_maintenance1.html
//! - Latest-ready mode: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_present_mode_fifo_latest_ready.html
//! - Present timing: https://www.khronos.org/blog/vk-ext-present-timing-the-journey-to-state-of-the-art-frame-pacing-in-vulkan
