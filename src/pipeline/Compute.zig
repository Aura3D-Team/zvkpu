//! Compute pipeline: one shader, no fixed-function state. The best first pipeline to write.
//!
//! Design
//! - Same `Layout` rules as graphics: push one root pointer, reach everything from it.
//! - Expose specialization constants. They let one SPIR-V file serve several workgroup sizes or quality levels.
//! - Offer direct and indirect dispatch. Indirect is how the GPU decides its own amount of work.
//!
//! Watch out
//! - `dispatch` counts workgroups, not threads: `groups = (items + local_size - 1) / local_size`.
//! - Check the result against `maxComputeWorkGroupCount`.
//! - Subgroup size differs per vendor (from 4 to 128). Do not hardcode it. Core 1.3 has subgroup size control when an
//!   algorithm really needs a fixed one.
//! - Two dispatches where the second reads the first need a barrier, even in the same command buffer.
//!
//! In Aura3D (C++ 0.13)
//! - `VulkanBackend::dispatch` in `engine/src/Renderer/Vulkan/VulkanDraw.cpp`: a barrier before (earlier copies,
//!   kernels and draws of the same buffers) and after (to every later use) each dispatch. Correct and coarse, as
//!   `sync.zig` recommends.
//! - Kernels receive their buffers as storage-buffer descriptor sets, cached per buffer list. With root pointers that
//!   cache disappears.
//!
//! Tools
//! - std: `std.math.divCeil` for the workgroup count.
//!
//! Links
//! - Compute: https://docs.vulkan.org/spec/latest/chapters/dispatch.html
//! - Compute tutorial: https://docs.vulkan.org/tutorial/latest/11_Compute_Shader.html
//! - Subgroups: https://docs.vulkan.org/guide/latest/subgroups.html
