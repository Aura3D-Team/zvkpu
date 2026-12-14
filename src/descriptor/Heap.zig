//! One global table of textures and one of samplers. Shaders pick an entry by a plain `u32` index.
//!
//! Public idea: `add(image_view_info) -> index`, `remove(index)`, `bind(command_buffer)` once per command buffer.
//! Both paths below share that interface, so the caller never knows which one is active.
//!
//! Path 1: VK_EXT_descriptor_heap (preferred)
//! 1. Read `descriptorSize` and `descriptorAlignment` values from `PhysicalDeviceDescriptorHeapPropertiesEXT`.
//! 2. Create a buffer with usage DESCRIPTOR_HEAP + SHADER_DEVICE_ADDRESS. Its size is
//!    `count * stride + minResourceHeapReservedRange`. The driver owns the reserved range: never write there.
//! 3. Write descriptors with `vkWriteResourceDescriptorsEXT` and `vkWriteSamplerDescriptorsEXT`. They are plain
//!    bytes in your memory. There is no pool, no set and no layout.
//! 4. `vkCmdBindResourceHeapEXT` and `vkCmdBindSamplerHeapEXT` once. Rebinding is expensive.
//! - For `ResourceDescriptorHeap[i]` style shaders, use one stride for everything:
//!   `max(imageDescriptorSize, bufferDescriptorSize)`.
//! - Start with a host-visible heap. On a discrete GPU, later copy it into DEVICE_LOCAL memory for faster reads.
//! - After the GPU writes a heap, use the access flags `resource_heap_read_ext` / `sampler_heap_read_ext` in the
//!   barrier.
//!
//! Path 2: descriptor indexing (fallback, core since 1.2)
//! - One `VkDescriptorSet` with large arrays: sampled images, storage images, samplers. Flags: PARTIALLY_BOUND and
//!   UPDATE_AFTER_BIND. Bind it once and index with `nonuniformEXT` / `NonUniformResourceIndex`.
//!
//! Watch out
//! - Do not free an index until the GPU finished the frames that may use it. Queue it with the timeline value.
//! - Keep index 0 as a visible "missing texture". Bugs then show up as magenta instead of a lost device.
//! - Skip VK_EXT_descriptor_buffer. The registry marks it as deprecated by VK_EXT_descriptor_heap.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkDescriptors/` (`VkBindlessTable`): path 2 above, already. One set
//!   with `PARTIALLY_BOUND | UPDATE_AFTER_BIND`, `kBindlessTextures` slots, indexed from a push constant.
//! - Slot 1 holds a white texture, and every texture that is missing, invalid or past the table falls back to it
//!   (`GpuRenderer::_colour`). That kept bad handles from becoming device losses. Magenta, as suggested above, is
//!   better for spotting them.
//! - Bug fixed in 0.13: when a material's map was replaced by white, its "has normal map" flag stayed set, and the
//!   shader read white as a normal. Clear the flag wherever a fallback is substituted.
//!
//! Tools
//! - std: `std.bit_set.Dynamic` as the free list (`toggleFirstSet` takes the first free index), `std.Deque` for indices waiting
//!   for the GPU to finish.
//! - NoGraphicsAPI (MIT, C++) uses this same extension with address commands and root pointers. Read it next to the
//!   specification. https://github.com/sebbbi/NoGraphicsAPI
//! - zig-nographicsapi (MIT): the Zig 0.17 port of it. The closest existing code to zvkpu.
//!   https://github.com/traeak/zig-nographicsapi
//!
//! Links
//! - Guide: https://docs.vulkan.org/guide/latest/descriptor_heap.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/descriptorheaps.html
//! - Proposal: https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_descriptor_heap.html
//! - Walkthrough, SIGGRAPH 2026: https://www.khronos.org/assets/uploads/developers/presentations/Vulkan_BOF_-_SIGGRAPH_Jul26.pdf
//! - Fallback: https://docs.vulkan.org/guide/latest/extensions/VK_EXT_descriptor_indexing.html
