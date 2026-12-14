//! A range of GPU memory with a pointer you can hand to a shader.
//!
//! Holds: `handle` and `offset` (the block's VkBuffer), `size`, `address` (GPU pointer), and `mapped`, an optional
//! CPU slice for upload and readback memory.
//!
//! Design
//! - The GPU address is the main way to use a buffer. Shaders receive a `u64` and read through it. No descriptor,
//!   no binding.
//! - Keep `handle` + `offset` as well. Without VK_KHR_device_address_commands, copies and indirect draws still need
//!   a `VkBuffer`.
//! - Usage flags: since the address is the interface, use one generous set for all buffers (storage, indirect,
//!   index, transfer, shader device address). Add the acceleration structure and descriptor heap bits only where
//!   needed.
//! - Offer a typed view, for example `slice(comptime T: type) []T`, for mapped memory. Use `extern struct` for data
//!   shared with shaders, so Zig keeps the field order.
//!
//! Watch out
//! - Mapped upload memory is often write-combined: writing is fast, reading is extremely slow. Never read it back,
//!   and note that `+=` reads.
//! - A GPU pointer has no bounds check. Debug builds should catch bad ones with GPU-assisted validation.
//! - Shader-side alignment matters: with scalar layout a `float4` needs 4 bytes, with std430 it needs 16.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/src/Renderer/Vulkan/VulkanResources.cpp`: `createBuffer` makes a device-local buffer, zeroes it with
//!   `vkCmdFillBuffer` (sized up to whole words), copies the initial bytes over it, and adds barriers. `readBuffer`
//!   copies into a temporary host-cached buffer, then waits. Both used to be one mapped host buffer: simple, but every
//!   GPU access crossed the bus.
//! - Out of memory must come back as an error, not a crash: 0.13 turns a failed allocation into an invalid handle plus
//!   a log line (`_created()`). Here that is simply `error.OutOfDeviceMemory` from `init`.
//! - C++ has three buffer kinds (vertex, index, storage). One kind with a GPU address, as above, is the better design.
//!
//! Tools
//! - std: `std.mem.bytesAsSlice` turns mapped bytes into `[]T`, `std.mem.asBytes` goes the other way.
//!
//! Links
//! - Buffer device address: https://docs.vulkan.org/guide/latest/buffer_device_address.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/buffer_device_address
//! - Address-based commands: https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_device_address_commands.html
//! - Shader memory layouts: https://docs.vulkan.org/guide/latest/shader_memory_layout.html
