//! The `VkInstance`: the app's connection to Vulkan, plus its `vk.InstanceWrapper`.
//!
//! Holds: instance handle, `InstanceWrapper`, the debug messenger (debug builds), and which instance extensions
//! were enabled.
//!
//! Build it in this order
//! 1. `vkEnumerateInstanceVersion`. Below 1.3 return a named error.
//! 2. Enumerate layers and extensions, then intersect them with what you want. Never request a missing one.
//! 3. Extensions: whatever the caller asks for (window system surfaces), plus `VK_EXT_debug_utils` in debug builds.
//!    Add `VK_KHR_get_surface_capabilities2` and `VK_KHR_surface_maintenance1` when present. `Swapchain` uses them.
//! 4. `apiVersion` is the highest version you will use: ask for 1.4 and still accept 1.3 devices.
//! 5. Load `InstanceWrapper`, then create the messenger.
//!
//! Today's approach
//! - Configure validation from code with `VK_EXT_layer_settings`. It replaces the deprecated
//!   `VK_EXT_validation_features` and `VK_EXT_validation_flags`. The extension belongs to the layer, so enumerate
//!   it with the layer's name.
//! - Turn on synchronization validation (`validate_sync`) from the first day. Coarse barriers are easy to get wrong, and once all
//!   images stay in GENERAL layout, the old layout errors no longer warn you.
//! - Turn on GPU-assisted validation (`gpuav_enable`) when working on descriptor heaps and GPU pointers. The CPU cannot see a bad
//!   index or address. It is slow, so make it an option.
//! - The `legacy_detection` setting warns when you call an API that has a modern replacement. Useful while learning
//!   from older tutorials.
//! - Chain the messenger create info into `InstanceCreateInfo.p_next` too. Otherwise messages from
//!   `vkCreateInstance` and `vkDestroyInstance` are lost.
//!
//! Extension names come from the bindings: `vk.instance_extensions.ext_debug_utils.name`. Device ones are in
//! `vk.device_extensions`.
//!
//! Tools
//! - std: `std.heap.ArenaAllocator` for the temporary layer and extension lists, `std.mem.span` + `std.mem.eql` to compare
//!   their C names.
//! - vulkan-zig: `enumerateInstanceExtensionPropertiesAlloc` does Vulkan's "ask for the count, then ask again" for you.
//!
//! Links
//! - Instances: https://docs.vulkan.org/spec/latest/chapters/initialization.html
//! - Layer settings: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_layer_settings.html
//! - Validation layers: https://github.com/KhronosGroup/Vulkan-ValidationLayers/tree/main/docs
//! - Synchronization validation: https://github.com/KhronosGroup/Vulkan-ValidationLayers/blob/main/docs/syncval_usage.md
//! - GPU-assisted validation: https://github.com/KhronosGroup/Vulkan-ValidationLayers/blob/main/docs/gpu_validation.md
