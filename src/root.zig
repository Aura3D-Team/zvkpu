//! The public face of zvkpu. Consumers write `const zvkpu = @import("zvkpu");` and see only what is listed here.
//!
//! What belongs here
//! - `pub const vk = @import("vulkan");`. zender and the examples must use the same `vk` types as zvkpu.
//! - One re-export per public file, for example `pub const Device = @import("Device.zig");`.
//! - A `test` block with `std.testing.refAllDecls(@This());`, so `zig build test` reaches every file. Zig only
//!   compiles files that something references.
//!
//! What does not belong here: logic. Add each re-export when its file has real code.
//!
//! The functions below are the `zig init` sample. Delete them with the first real re-export.
//!
//! Links
//! - Map of the project: docs/LAYOUT.md
//! - Vulkan documentation home: https://docs.vulkan.org
//! - Zig language reference: https://ziglang.org/documentation/0.17.0/
const std = @import("std");
const Io = std.Io;

/// This is a documentation comment to explain the `printAnotherMessage` function below.
///
/// Accepting an `Io.Writer` instance is a handy way to write reusable code.
pub fn printAnotherMessage(writer: *Io.Writer) Io.Writer.Error!void {
    try writer.print("Run `zig build test` to run the tests.\n", .{});
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}
