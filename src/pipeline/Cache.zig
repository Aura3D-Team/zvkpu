//! Saves compiled pipelines between runs, so the second start is fast.
//!
//! Design
//! - Wraps `VkPipelineCache`. `init` takes optional bytes, `serialize` returns bytes. zvkpu does no file I/O: the app
//!   decides where the file lives.
//! - One cache for all pipelines. Creating pipelines from several threads with it is allowed.
//!
//! Watch out
//! - Check the header yourself before passing old bytes in: vendor id, device id and `pipelineCacheUUID`. A driver
//!   update makes old data useless, and corrupted files do reach users.
//! - Write to a temporary file and rename it, so a crash never leaves half a cache. That part is the app's job.
//!
//! Newer and optional: VK_KHR_pipeline_binary gives one key and one blob per pipeline, so the app can ship and
//! manage them one by one. Add it when the single cache becomes a problem.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkPipelineCache/`: one `VkPipelineCache`, saved and loaded by the
//!   engine itself. The header checks described above are what to add to it.
//!
//! Tools
//! - std: `std.mem.bytesToValue` reads the header from unaligned bytes. On the app's side, `std.Io.Dir.createFileAtomic` does
//!   the temporary file and rename.
//! - vulkan-zig: `getPipelineCacheDataAlloc`.
//!
//! Links
//! - Pipeline cache: https://docs.vulkan.org/spec/latest/chapters/pipelines.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/performance/pipeline_cache
//! - Pipeline binaries: https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_pipeline_binary.html
