//! Re-exports `rt/`, so callers write `zvkpu.rt.AccelerationStructure`.

pub const AccelerationStructure = @import("rt/AccelerationStructure.zig");
