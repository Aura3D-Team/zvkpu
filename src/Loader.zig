//! Opens the Vulkan loader at runtime and gives everyone else `vkGetInstanceProcAddr`.
//!
//! Holds: the dynamic library handle and one `vk.BaseWrapper`.
//!
//! Build it in this order
//! 1. Open the library: `libvulkan.so.1` on Linux, `libvulkan.so` on Android, `vulkan-1.dll` on Windows.
//! 2. Look up `vkGetInstanceProcAddr`.
//! 3. `vk.BaseWrapper.load(get_instance_proc_addr)`.
//! 4. Offer a second init that takes a `vkGetInstanceProcAddr` from the caller. GLFW and SDL already loaded one,
//!    and tests can pass a fake.
//!
//! Watch out
//! - `std.DynLib` needs libc on Linux. Without it Zig uses its own ELF loader, which fails on libvulkan with a
//!   misleading `error.FileNotFound`. Set `.link_libc = true` on the module in build.zig (checked on Zig 0.17.1).
//! - `std.DynLib` has no Windows implementation in 0.17. Declare `LoadLibraryW`, `GetProcAddress` and
//!   `FreeLibrary` from kernel32 yourself.
//! - `load` never fails on a missing function. It stores `null`, and calling it later crashes. Check the version
//!   or the extension before you call.
//! - Keep this struct in stable memory: the proxies keep a pointer to their wrapper.
//!
//! Tools
//! - std: `std.DynLib` on Linux and Android.
//!
//! Links
//! - Loader interface: https://github.com/KhronosGroup/Vulkan-Loader/blob/main/docs/LoaderApplicationInterface.md
//! - Function pointers: https://docs.vulkan.org/spec/latest/chapters/initialization.html
//! - vulkan-zig wrappers: https://github.com/Snektron/vulkan-zig#initializing-wrappers
