//! Optional: the tree the GPU uses to find what a ray hits (VK_KHR_acceleration_structure).
//!
//! Two levels
//! - Bottom level (BLAS): the triangles of one mesh. Build once, then compact.
//! - Top level (TLAS): instances, each with a transform and a BLAS address. Rebuild it every frame.
//!
//! Build it in this order
//! 1. Describe the geometry with GPU addresses of vertices and indices.
//! 2. `vkGetAccelerationStructureBuildSizesKHR` returns the result size and the scratch size.
//! 3. Allocate both from `memory/Heap.zig`. Align scratch to `minAccelerationStructureScratchOffsetAlignment`.
//! 4. `vkCmdBuildAccelerationStructuresKHR`, with many builds in one call.
//! 5. Barrier: acceleration structure write -> acceleration structure read.
//! 6. Compact: query the compacted size, copy into a smaller buffer, free the original. Often saves about half.
//!
//! Watch out
//! - Build on the GPU only. Khronos is moving the host-side build commands out of the recommended path.
//! - Flags: PREFER_FAST_TRACE + ALLOW_COMPACTION for static meshes, PREFER_FAST_BUILD for the TLAS.
//! - Refit (update) deforming meshes, and fully rebuild them every few seconds. Refitted trees get slower.
//! - Mark opaque geometry OPAQUE, or every hit pays for an any-hit check.
//!
//! Optional: VK_KHR_ray_tracing_position_fetch reads triangle positions straight from the structure.
//!
//! In Aura3D (C++ 0.13)
//! - Nothing in Aura3D. New ground.
//!
//! Tools
//! - std: `extern struct` with a comptime size check for `vk.AccelerationStructureInstanceKHR` data (64 bytes).
//! - RenderDoc and Nsight Graphics can both display the built tree.
//!
//! Links
//! - Guide: https://docs.vulkan.org/guide/latest/extensions/ray_tracing.html
//! - Specification: https://docs.vulkan.org/spec/latest/chapters/accelstructures.html
//! - Build best practices: https://developer.nvidia.com/blog/best-practices-for-using-nvidia-rtx-ray-tracing-updated/
//! - Khronos ray query sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/ray_queries
