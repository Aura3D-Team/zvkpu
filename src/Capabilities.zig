//! What an adapter can do, as a plain struct of bools and limits. The single place that turns a pile of
//! extension names into answers the rest of the code can ask.
//!
//! Required (the modern tier; `Device.init` fails by name without them)
//! - Vulkan 1.3, which already implies dynamic rendering and synchronization2.
//! - `bufferDeviceAddress`, `timelineSemaphore`, `scalarBlockLayout`, `drawIndirectCount`, `shaderInt64`.
//! - Descriptor indexing: `runtimeDescriptorArray`, `descriptorBindingPartiallyBound`,
//!   `shaderSampledImageArrayNonUniformIndexing`, and update-after-bind for sampled and storage images.
//!
//! Optional, one bool each, with what it replaces
//! - `descriptor_heap`: VK_EXT_descriptor_heap. Falls back to one big descriptor-indexing set.
//! - `device_address_commands`: VK_KHR_device_address_commands. Copies, indirect draws and index buffers take a GPU
//!   address. Falls back to `VkBuffer` + offset.
//! - `unified_image_layouts`: VK_KHR_unified_image_layouts. Falls back to real layout transitions.
//! - `mesh_shader`, `ray_query`, `ray_tracing_pipeline`, `device_generated_commands`.
//! - `swapchain_maintenance1`, `present_wait2`, `present_timing`, `fifo_latest_ready`.
//! - `host_image_copy`, `memory_budget`, `calibrated_timestamps`, `device_fault`, `pipeline_binary`.
//!
//! Watch out
//! - An extension being listed does not mean its feature bool is true. Check both.
//! - Keep this file free of policy. zender turns it into its comptime capability list.
//! - VK_KHR_descriptor_heap was announced as the follow-up to the EXT version. It is not in the pinned 1.4.370
//!   registry. When a newer registry has it, only this file and `descriptor/Heap.zig` should change.
//!
//! Tools
//! - std: `inline for` over `std.meta.fieldNames(Capabilities)` prints every bool without a hand-written list.
//!
//! Links
//! - Feature requirements: https://docs.vulkan.org/spec/latest/chapters/features.html
//! - Roadmap milestones: https://docs.vulkan.org/spec/latest/appendices/roadmap.html
//! - Profiles: https://github.com/KhronosGroup/Vulkan-Profiles
//! - Coverage per feature: https://vulkan.gpuinfo.org/listfeaturescore13.php
