//! Recording helpers on top of `vk.CommandBufferProxy`. Thin: the proxy stays public.
//!
//! Groups of helpers
//! - Rendering: `beginRendering` / `endRendering` (dynamic rendering). Load and store operations are set here. Use
//!   DONT_CARE whenever you overwrite or never read. On mobile this saves real memory traffic.
//! - Root data: `pushRoot(address)`. Picks `vkCmdPushDataEXT` or `vkCmdPushConstants`, as `pipeline/Layout.zig` says.
//! - Draws: `drawIndexed`, `drawIndexedIndirectCount`, `drawMeshTasksIndirectCount`.
//! - Compute: `dispatch`, `dispatchIndirect`.
//! - Copies: buffer to buffer, buffer to image.
//! - Barriers: forwarded to `sync.zig`.
//!
//! Today's approach
//! - GPU-driven: the CPU records one `...IndirectCount` call per pipeline. A compute pass writes the draws and the count.
//! - With VK_KHR_device_address_commands, the `...Indirect2KHR`, `vkCmdCopyMemoryKHR` and `vkCmdBindIndexBuffer3KHR`
//!   versions take GPU addresses. Pass a `Buffer` to the helper and let it choose.
//! - Use the `2` versions of everything else: `vkCmdCopyBuffer2`, `vkCmdBlitImage2`, `vkCmdPipelineBarrier2`.
//!
//! Later and optional: VK_EXT_device_generated_commands lets the GPU also switch pipelines and push root data. Try it
//! only after indirect count works.
//!
//! Tools
//! - vulkan-zig: `vk.CommandBufferProxy` drops the `cmd` prefix: `cmd.beginRendering(...)`.
//!
//! Links
//! - Dynamic rendering: https://docs.vulkan.org/spec/latest/chapters/renderpass.html
//! - Indirect drawing: https://docs.vulkan.org/spec/latest/chapters/drawing.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/performance/multi_draw_indirect
//! - Address commands: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_device_address_commands.html
//! - Device generated commands: https://docs.vulkan.org/features/latest/features/proposals/VK_EXT_device_generated_commands.html
