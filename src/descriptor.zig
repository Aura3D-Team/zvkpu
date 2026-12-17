//! Re-exports `descriptor/`, so callers write `zvkpu.descriptor.Heap`.

pub const Heap = @import("descriptor/Heap.zig");
pub const Pools = @import("descriptor/Pools.zig");
