//! Sub-allocator: takes a few large `VkDeviceMemory` blocks and hands out pieces of them.
//!
//! Why it exists: `vkAllocateMemory` is slow and the number of live allocations is limited
//! (`maxMemoryAllocationCount`, only 4096 on many drivers). Thousands of resources must share a few blocks.
//!
//! Design
//! - Three kinds of memory cover almost everything:
//!   - `gpu`: DEVICE_LOCAL. Textures, meshes, render targets.
//!   - `upload`: HOST_VISIBLE + HOST_COHERENT, and also DEVICE_LOCAL when the GPU offers it (resizable BAR).
//!   - `readback`: HOST_VISIBLE + HOST_CACHED. Anything the CPU reads.
//! - Allocate every buffer block with `VK_MEMORY_ALLOCATE_DEVICE_ADDRESS_BIT`, so any piece has a GPU pointer.
//! - Create one `VkBuffer` that covers the whole buffer block. A `Buffer` is then just offset + address.
//! - Keep buffers and optimal-tiling images in separate blocks. Then `bufferImageGranularity` never matters.
//! - Map upload and readback blocks once and keep them mapped.
//!
//! Learn it in two steps
//! 1. A linear (bump) allocator with reset. Enough for uploads and for the first triangle.
//! 2. A general one with free. TLSF has constant-time alloc and free and is about 300 lines.
//!
//! Watch out
//! - Ask `vkGetDeviceBufferMemoryRequirements` and `vkGetDeviceImageMemoryRequirements` (core 1.3). They answer
//!   before you create the object.
//! - Respect `VkMemoryDedicatedRequirements`: some images want their own allocation.
//! - Read `VK_EXT_memory_budget` before growing. Going over budget makes the driver page memory, and frames stutter.
//!
//! Tools
//! - std: `std.mem.Alignment` and `std.mem.alignForward` for offsets, `std.heap.MemoryPool` for the bookkeeping nodes.
//! - OffsetAllocator (MIT, C++): constant-time, and it keeps its bookkeeping outside the memory it manages. That is what GPU
//!   memory needs, because the CPU cannot write headers into it. A better model here than TLSF. It is one short file: read
//!   it and write your own. https://github.com/sebbbi/OffsetAllocator
//! - zig-offset-allocator (MIT): a Zig 0.17.1 port, very new and written with AI help. Good for comparing results with yours.
//!   https://github.com/FarhollowGames/zig-offset-allocator
//!
//! Links
//! - Memory: https://docs.vulkan.org/spec/latest/chapters/memory.html
//! - Choosing memory types: https://docs.vulkan.org/guide/latest/memory_allocation.html
//! - Vulkan Memory Allocator, the reference design: https://gpuopen-librariesandsdks.github.io/VulkanMemoryAllocator/html/
//! - TLSF: http://www.gii.upv.es/tlsf/
//! - Memory budget: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_memory_budget.html
