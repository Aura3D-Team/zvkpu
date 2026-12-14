//! SPIR-V bytes, an entry point name and a stage. zvkpu never compiles shaders and never reads files.
//!
//! Design
//! - The caller passes the bytes, usually from `@embedFile`. Check that the length is a multiple of 4 and that the
//!   first word is `0x07230203`. Return an error otherwise.
//! - `VkShaderModule` is optional now. With Vulkan 1.4 or maintenance5, chain `ShaderModuleCreateInfo` into the
//!   pipeline's shader stage and skip the object. Create a module only as the 1.3 fallback.
//!
//! Writing shaders today
//! - Slang is the Khronos-hosted language with real pointers (`MyStruct*`), generics and modules. It fits the
//!   "one root pointer" style well.
//! - Example: `slangc cull.slang -target spirv -entry main -stage compute -o cull.spv`
//! - For the descriptor heap path add `-capability spvDescriptorHeapEXT`. For `ResourceDescriptorHeap[i]` with one
//!   stride add `-spirv-unified-descriptor-heap-stride`.
//! - Compile both variants (heap and descriptor indexing) when you support both paths.
//!
//! Watch out
//! - `@embedFile` returns bytes with alignment 1, but Vulkan reads `u32` words. Force the alignment:
//!   `const spv align(4) = @embedFile("cull.spv").*;`
//! - Run `spirv-val` on the output. Drivers crash on invalid SPIR-V instead of reporting it.
//! - VK_EXT_shader_object removes pipelines completely, and a KHR version is in progress. Driver coverage is still
//!   uneven, so pipelines stay the main path here. Revisit this when the KHR version ships.
//!
//! In Aura3D (C++ 0.13)
//! - Aura3D writes every shader once, in WGSL (`engine/shaders/*.wgsl`). WebGPU takes it as it is; for Vulkan, naga
//!   31.0.1 compiles it to SPIR-V at build time and `cmake/Shaders.cmake` embeds the result as a header.
//! - If you move to Slang, keep that property: one source, compiled for both tiers (`-target spirv` and `-target
//!   wgsl`), so the two backends cannot drift apart.
//! - naga turns every `texture_depth_2d` into a shadow sampler. Expect differences like that from any translator, and
//!   test each target.
//!
//! Tools
//! - `slangc` as a build step is enough: `b.addSystemCommand` + `addOutputFileArg`, and `@embedFile` takes the result.
//! - zslang (Zig 0.17): packages the Slang compiler with Zig bindings. Use it when you want hot reload, or no tool to
//!   install. Its authors call it work in progress. https://github.com/zig-gamedev/zslang
//! - `spirv-val` and `spirv-dis` (package `spirv-tools`).
//!
//! Links
//! - Slang user guide: https://docs.shader-slang.org/en/latest/external/slang/docs/user-guide/index.html
//! - Slang and SPIR-V: https://docs.shader-slang.org/en/latest/external/slang/docs/user-guide/a2-01-spirv-target-specific.html
//! - maintenance5: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_maintenance5.html
//! - Shader objects: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_shader_object.html
//! - SPIR-V tools: https://github.com/KhronosGroup/SPIRV-Tools
