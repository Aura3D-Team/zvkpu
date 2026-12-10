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
//! Tools
//! - std: `std.ArrayList(vk.CommandBuffer)` plus a "next free" index. Resetting is `next = 0`.
//!
//! Links
//! - Command buffers: https://docs.vulkan.org/spec/latest/chapters/cmdbuffers.html
//! - Threading: https://docs.vulkan.org/guide/latest/threading.html
//! - Khronos sample on pool usage: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/performance/command_buffer_usage
