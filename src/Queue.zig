//! Submits work and waits for it. One timeline semaphore per queue is the only clock the CPU needs.
//!
//! Holds: `vk.QueueProxy`, family index, a timeline semaphore, and the last submitted value.
//!
//! Design
//! - `submit` returns the timeline value that will be reached when the work finishes. "Is this frame done?" becomes
//!   one integer comparison, and deferred deletion becomes "free this when the timeline passes N".
//! - Submit with `vkQueueSubmit2`. Each wait and signal names its own pipeline stage.
//! - Wait on the CPU with `vkWaitSemaphores`, poll with `vkGetSemaphoreCounterValue`.
//! - Binary semaphores exist only for the swapchain: acquire and present do not accept timeline ones.
//!
//! Watch out
//! - A `VkQueue` is externally synchronized: two threads may not submit to it at once. Use a mutex here, or
//!   VK_KHR_internally_synchronized_queues when the device has it.
//! - Batch. One submit with several command buffers costs much less than several submits.
//! - Wait with a timeout and log when it expires. An infinite wait hides a GPU hang.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkQueueManager/` picks the family; `VkTimelineQueue/` is the clock.
//!   Since 0.13 one timeline semaphore covers frames, uploads and deferred deletion: exactly the design above.
//! - Lesson from 0.13: `updateBuffer()` used to wait for the queue to go idle before writing. Ordering by submission
//!   (record the copy in the next batch, with barriers) gives the same guarantee without the CPU waiting. Reach for a
//!   CPU wait only for readback.
//!
//! Tools
//! - std: `std.Io.Mutex` for the submit lock (`std.Thread.Mutex` no longer exists in 0.17), `std.atomic.Value(u64)` for the
//!   last submitted value.
//!
//! Links
//! - Submission: https://docs.vulkan.org/spec/latest/chapters/cmdbuffers.html
//! - Timeline semaphores: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_timeline_semaphore.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/timeline_semaphore
//! - Internally synchronized queues: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_internally_synchronized_queues.html
