//! Memory for command buffers: one pool per thread and per frame in flight.
//!
//! Design
//! - At frame start, once the GPU finished that frame, reset the whole pool with `vkResetCommandPool`. It is much
//!   cheaper than freeing or resetting buffers one by one.
//! - Create it with the TRANSIENT flag. Begin buffers with ONE_TIME_SUBMIT. Record fresh every frame.
//! - Keep the allocated buffers and hand them out again after the reset.
//!
//! Watch out
//! - A pool and all its buffers belong to one thread at a time. Sharing one is a data race with no error message.
//! - A pool is tied to one queue family. The compute queue needs its own.
//! - Avoid secondary command buffers. Dynamic rendering can split a pass across primary buffers with the
//!   SUSPENDING / RESUMING flags.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkCommandManager/`: one pool per thread and per frame in flight, found
//!   through a `thread_local` cache so worker threads do not meet on a mutex, and reset as a group at the start of the
//!   frame.
//! - On secondary command buffers, 0.13 learned this: SUSPENDING / RESUMING must be declared when each part of the pass
//!   begins, so a pass cannot switch to them halfway. 0.13 instead records inline, and when worker threads recorded
//!   draws it executes their secondary buffers in place, which VK_KHR_maintenance7 allows
//!   (`VK_RENDERING_CONTENTS_INLINE_BIT_KHR`). Without maintenance7 everything goes into secondaries.
//!
//! Tools
//! - std: `std.ArrayList(vk.CommandBuffer)` plus a "next free" index. Resetting is `next = 0`.
//!
//! Links
//! - Command buffers: https://docs.vulkan.org/spec/latest/chapters/cmdbuffers.html
//! - Threading: https://docs.vulkan.org/guide/latest/threading.html
//! - Khronos sample on pool usage: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/performance/command_buffer_usage
