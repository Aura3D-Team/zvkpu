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
//! Tools
//! - std: `std.math.divCeil` for the workgroup count.
//!
//! Links
//! - Compute: https://docs.vulkan.org/spec/latest/chapters/dispatch.html
//! - Compute tutorial: https://docs.vulkan.org/tutorial/latest/11_Compute_Shader.html
//! - Subgroups: https://docs.vulkan.org/guide/latest/subgroups.html
