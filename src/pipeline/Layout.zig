//! What a shader receives per draw: one small block holding a root pointer. This file hides the two ways to send it.
//!
//! The root pointer idea: instead of binding buffers one by one, write all per-draw data into an upload buffer and
//! push its 8-byte GPU address. The shader follows pointers from there. Changing what a draw reads never changes
//! the pipeline.
//!
//! Path 1: descriptor heap
//! - There is no pipeline layout. The pipeline is created with `VK_PIPELINE_CREATE_2_DESCRIPTOR_HEAP_BIT_EXT`, and
//!   its `layout` must be null.
//! - Send the data with `vkCmdPushDataEXT`. `vkCmdPushConstants` does not work with these pipelines, although the
//!   shader still declares a push constant block.
//!
//! Path 2: fallback
//! - One `VkPipelineLayout` for the whole program: the bindless set from `descriptor/Heap.zig` plus one push constant
//!   range visible to all stages. Every pipeline shares it, so switching pipelines never invalidates the bindings.
//!
//! Watch out
//! - Vulkan 1.3 guarantees only 128 bytes of push constants, and 1.4 guarantees 256. Push pointers, not data.
//! - Shader and Zig must agree on the block. Declare it once as an `extern struct` and check `@sizeOf` at comptime.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkPipelines/`: one shared layout. Per-draw data goes through push
//!   constants (transform + texture index for 2D); per-frame and per-instance data through dynamic uniform/storage
//!   descriptor sets, one per arena block (`VulkanBackend::_blockSet`).
//! - That block-set cache is what a root pointer replaces: the shader would receive the block's address plus an offset,
//!   and no set would exist.
//!
//! Tools
//! - std: `comptime { std.debug.assert(@sizeOf(Root) == 8); }` keeps the Zig struct and the shader block equal.
//!
//! Links
//! - Push data and mappings: https://docs.vulkan.org/guide/latest/descriptor_heap.html
//! - Push constants: https://docs.vulkan.org/guide/latest/push_constants.html
//! - The idea behind root pointers: https://www.sebastianaaltonen.com/blog/no-graphics-api
