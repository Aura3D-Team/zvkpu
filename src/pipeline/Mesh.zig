//! Optional: task + mesh shaders (VK_EXT_mesh_shader). Replaces vertex input and index buffers.
//!
//! Why: the mesh is cut into meshlets (small clusters). A task shader discards whole clusters that are off screen,
//! back-facing or hidden, before any vertex work happens.
//!
//! Design
//! - The pipeline has no vertex input state and no input assembly state. The rest matches `Graphics.zig`.
//! - Meshlet data lives in buffers behind the root pointer.
//! - Draw with `vkCmdDrawMeshTasksIndirectCountEXT`. The GPU culls instances first and writes the draw list itself.
//!
//! Watch out
//! - Use only VK_EXT_mesh_shader. VK_NV_mesh_shader is the old vendor version, with a different shader interface.
//! - 64 vertices and 124 triangles per meshlet is a common starting point. Read the `maxPreferred*` and `prefers*`
//!   properties, because each vendor has its own best size.
//! - Keep the task payload small. It is copied between stages.
//! - Build meshlets offline or at load time. That code belongs to the framework, not here.
//!
//! In Aura3D (C++ 0.13)
//! - Nothing in Aura3D yet. Its scene path draws instanced meshes with frustum culling on the CPU
//!   (`engine/src/Renderer/Gpu/GpuDraw.cpp`); this file is where that culling would move to the GPU.
//!
//! Tools
//! - zmesh (MIT, Zig 0.17): meshoptimizer for Zig. For the framework and tests, not a zvkpu dependency.
//!   https://github.com/zig-gamedev/zmesh
//!
//! Links
//! - Extension: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_mesh_shader.html
//! - Announcement with examples: https://www.khronos.org/blog/mesh-shading-for-vulkan
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/mesh_shading
//! - Building meshlets: https://github.com/zeux/meshoptimizer#mesh-shading
