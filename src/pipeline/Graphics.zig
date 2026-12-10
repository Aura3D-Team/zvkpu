//! Vertex + fragment pipeline for dynamic rendering. No `VkRenderPass`, no `VkFramebuffer`.
//!
//! Build it in this order
//! 1. Chain `PipelineRenderingCreateInfo` with the color, depth and stencil formats. It replaces the render pass.
//! 2. Leave the vertex input empty. The vertex shader reads vertices through the root pointer with
//!    `SV_VertexID` / `gl_VertexIndex`. This is called vertex pulling, and one pipeline then fits any vertex format.
//! 3. Make everything core 1.3 allows dynamic: viewport and scissor with count, cull mode, front face, topology,
//!    depth test, depth write and depth compare. Fewer pipelines, fewer compile hitches.
//! 4. Chain `PipelineCreateFlags2CreateInfo` when using the descriptor heap. See `Layout.zig`.
//!
//! Watch out
//! - Formats at creation must match the formats in `vkCmdBeginRendering`.
//! - Vulkan's clip space has Y pointing down and Z from 0 to 1. Flip with a negative viewport height (core 1.1)
//!   instead of editing every projection matrix.
//! - Reversed Z: clear depth to 0 and compare with GREATER. Precision is much better at a distance.
//! - Create pipelines on worker threads at load time, never during a frame. Share one `Cache`.
//!
//! Next step, only when hitches show up in a real app: VK_EXT_graphics_pipeline_library compiles the halves early
//! and links them fast.
//!
//! Tools
//! - std: `std.Io.Group` compiles several pipelines at once and waits for all of them.
//! - RenderDoc: shows each pipeline's state and what every draw produced.
//!
//! Links
//! - Pipelines: https://docs.vulkan.org/spec/latest/chapters/pipelines.html
//! - Dynamic rendering: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_dynamic_rendering.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/dynamic_rendering
//! - Dynamic state: https://docs.vulkan.org/guide/latest/dynamic_state.html
//! - Reversed Z: https://developer.nvidia.com/content/depth-precision-visualized
//! - Pipeline libraries: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_graphics_pipeline_library.html
