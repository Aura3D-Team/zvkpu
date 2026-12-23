//! Re-exports `memory/`, so callers write `zvkpu.memory.Buffer`.
//!
//! `Heap` takes big blocks from Vulkan. `Buffer` and `Image` take pieces of those blocks.

pub const Heap = @import("memory/Heap.zig");
pub const Buffer = @import("memory/Buffer.zig");
pub const Image = @import("memory/Image.zig");
/// Counts the driver's own CPU memory, through `VkAllocationCallbacks`.
pub const DriverAllocator = @import("memory/DriverAllocator.zig");
