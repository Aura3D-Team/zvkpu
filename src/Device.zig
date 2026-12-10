//! The `VkDevice`: the logical device every other file creates things from.
//!
//! Holds: the handle, a `vk.DeviceWrapper` in stable memory, the `Capabilities` that were enabled, and the queues.
//!
//! Build it in this order
//! 1. Check the required list in `Capabilities`. Return `error.Vulkan13Unsupported`,
//!    `error.BufferDeviceAddressUnsupported` or `error.DescriptorIndexingUnsupported`.
//! 2. Pick queue families: one graphics + compute + present family, then a compute-only and a transfer-only family
//!    if they exist.
//! 3. Build the feature chain with `PhysicalDeviceVulkan12Features`, `...13Features`, and `...14Features` on 1.4.
//!    Enable only what you use, never the whole struct the adapter returned.
//! 4. `vkCreateDevice`, then `vk.DeviceWrapper.load`, then fetch the queues.
//!
//! Watch out
//! - Never mix `PhysicalDeviceVulkan12Features` with the small struct of a feature it already contains, such as
//!   `PhysicalDeviceBufferDeviceAddressFeatures`. The specification forbids it.
//! - Load through `vkGetDeviceProcAddr`, not the instance version. It skips the loader's extra jump on each call.
//! - `deinit` waits for the device to be idle first. That wait does not cover presentation. See `Swapchain`.
//!
//! Tools
//! - std: `std.ArrayList([*:0]const u8)` for the extension names that end up enabled.
//!
//! Links
//! - Device creation: https://docs.vulkan.org/spec/latest/chapters/devsandqueues.html
//! - Enabling features: https://docs.vulkan.org/guide/latest/enabling_features.html
//! - Queues: https://docs.vulkan.org/guide/latest/queues.html
