//! Optional: ray tracing pipeline and its shader binding table (VK_KHR_ray_tracing_pipeline).
//!
//! Do ray queries first. They work inside any compute or fragment shader, need only `rt/AccelerationStructure.zig`,
//! and are enough for shadows, ambient occlusion and simple reflections. This file pays off when hits need many
//! different materials, as in path tracing.
//!
//! Build it in this order
//! 1. Shader groups: ray generation, miss, and hit (closest hit, any hit, intersection).
//! 2. `vkCreateRayTracingPipelinesKHR`. Keep the recursion depth at 1 and loop in the ray generation shader.
//! 3. The shader binding table: a buffer with the group handles. Its records can carry root pointers too.
//! 4. `vkCmdTraceRaysKHR`, or `vkCmdTraceRaysIndirect2KHR` when the GPU sets the size.
//!
//! Today's extras, each optional
//! - VK_EXT_ray_tracing_invocation_reorder: sorts rays by material before shading. Good for path tracing.
//! - VK_KHR_opacity_micromap: skips most any-hit calls on leaves and fences. Requires
//!   VK_KHR_device_address_commands.
//!
//! Watch out
//! - Three alignments apply to the table: `shaderGroupHandleSize`, `shaderGroupHandleAlignment` and
//!   `shaderGroupBaseAlignment`. Most first-time crashes come from mixing them up.
//!
//! In Aura3D (C++ 0.13)
//! - Nothing in Aura3D. New ground.
//!
//! Tools
//! - std: `std.mem.alignForward` for the three table alignments.
//! - Nsight Graphics shows the binding table contents. Free, not open source, Nvidia only.
//!
//! Links
//! - Guide: https://docs.vulkan.org/guide/latest/extensions/ray_tracing.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/raytracing.html
//! - Khronos tutorial: https://docs.vulkan.org/tutorial/latest/courses/18_Ray_tracing/00_Overview.html
//! - Invocation reorder: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_ray_tracing_invocation_reorder.html
//! - Opacity micromaps: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_opacity_micromap.html
