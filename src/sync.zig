//! Barriers and semaphores, small on purpose.
//!
//! The idea: do not track every resource. Say "wait for this stage before that stage" with one global memory barrier.
//! Drivers mostly merge fine-grained barriers into the same cache flushes anyway.
//!
//! Helpers to write
//! - `barrier(cmd, before, after)`: one `VkMemoryBarrier2` through `vkCmdPipelineBarrier2`.
//! - Named presets, so call sites read like sentences: `compute_to_compute`, `compute_to_indirect`,
//!   `color_to_fragment`, `transfer_to_all`, `heap_write_to_shaders`.
//! - `transition(cmd, image, layout)`: one `VkImageMemoryBarrier2`. Needed for UNDEFINED -> GENERAL, for
//!   presenting, and for every layout change when `unified_image_layouts` is missing.
//! - Small wrappers for binary semaphore, timeline semaphore and fence.
//!
//! How to think about one barrier
//! 1. Which stage wrote, and with what access? That is the source.
//! 2. Which stage reads next, and with what access? That is the destination.
//! 3. If nothing wrote before (read after read), you need no barrier.
//!
//! Watch out
//! - `ALL_COMMANDS` + `MEMORY_READ | MEMORY_WRITE` on both sides is always correct and slow. Use it to find out whether a
//!   bug is a barrier bug, then narrow it.
//! - Indirect arguments are read in the `DRAW_INDIRECT` stage, which runs before the vertex shader.
//! - Keep `undefined` as the old layout only when you do not need the contents.
//! - Use only the synchronization2 versions. Do not mix in the old stage flags.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkBarrier/`: `recordMemoryBarrier(cmd, from, to)` with named scopes
//!   (`kBufferUses`, `kCopyWrites`, `kVertexReads`): the coarse global barriers described above, already.
//! - Write-after-read needs only an execution dependency (no access flags on the source), as in `copyToVertices`:
//!   `{kVertexReads.stages, NONE}` -> copy.
//!
//! Tools
//! - vulkan-zig: flags are packed structs: `.{ .compute_shader = true }`. Combine two with `.merge(...)`.
//! - Synchronization validation is the real tool here. Keep it on while you write this file.
//!
//! Links
//! - Guide: https://docs.vulkan.org/guide/latest/synchronization.html
//! - synchronization2: https://docs.vulkan.org/guide/latest/extensions/VK_KHR_synchronization2.html
//! - Ready-made examples: https://docs.vulkan.org/guide/latest/synchronization_examples.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/synchronization.html
//! - Image layouts: https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_unified_image_layouts.html
