//! One `VkPhysicalDevice` and everything it reports about itself. Read-only data, no decisions.
//!
//! Holds: the handle, properties, features, memory properties, queue families, and its extension list.
//!
//! Build it in this order
//! 1. Enumerate the physical devices into a caller-provided allocator.
//! 2. One `vkGetPhysicalDeviceProperties2` call with a `p_next` chain: 1.1, 1.2, 1.3 and 1.4 properties, plus the
//!    structs of each extension the device lists (mesh shader, descriptor heap, acceleration structure).
//! 3. The same with `vkGetPhysicalDeviceFeatures2`.
//! 4. Queue families with `vkGetPhysicalDeviceQueueFamilyProperties2`.
//!
//! Watch out
//! - Only chain an extension's struct when the device lists that extension.
//! - Chain the `Vulkan14*` structs only when the device version is 1.4 or newer.
//! - The chain holds pointers into itself. Build it in its final place. Do not return it by value with the
//!   pointers still set.
//! - Do not pick "the first GPU". Laptops list the integrated one first, and Lavapipe (a CPU driver) may be listed
//!   too. Prefer `discrete_gpu`, and let the caller override by index or name.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkDeviceManager/` mixes this file, `Capabilities` and `Device`. Its
//!   `missingRequirement()` rejects a GPU with a reason, and the reasons are joined into the error when no GPU
//!   qualifies.
//! - Bug fixed in 0.13: the queue family was chosen without asking whether it can present to the window's surface. On a
//!   laptop with two GPUs one may not reach the screen. Check present support per family while comparing adapters, and
//!   pass over an adapter that cannot present instead of failing.
//! - Scoring: discrete first, unless the `renderer.vulkan.gpu` setting says `integrated` or `any`; CPU drivers last.
//!
//! Tools
//! - vulkan-zig: `enumeratePhysicalDevicesAlloc`, `enumerateDeviceExtensionPropertiesAlloc`,
//!   `getPhysicalDeviceQueueFamilyProperties2Alloc`.
//! - `vulkaninfo` (package `vulkan-tools`) prints the same data. Use it to check your output.
//!
//! Links
//! - Devices: https://docs.vulkan.org/spec/latest/chapters/devsandqueues.html
//! - Feature chains: https://docs.vulkan.org/guide/latest/enabling_features.html
//! - Using pNext: https://docs.vulkan.org/guide/latest/pnext_and_stype.html
//! - What real GPUs report: https://vulkan.gpuinfo.org
