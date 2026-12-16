//! The public face of zvkpu. Consumers write `const zvkpu = @import("zvkpu");` and see only what is listed here.
//!
//! What belongs here
//! - `pub const vk = @import("vulkan");`. zender and the examples must use the same `vk` types as zvkpu.
//! - One re-export per public file, for example `pub const Device = @import("Device.zig");`.
//!
//! Zig only compiles what something uses, so a function that `main.zig` never reaches may hide compile errors.
//!
//! What does not belong here: logic. Add each re-export when its file has real code.
//!
//! Links
//! - Map of the project: docs/LAYOUT.md
//! - Vulkan documentation home: https://docs.vulkan.org
//! - Zig language reference: https://ziglang.org/documentation/0.17.0/

/// The Vulkan bindings. Use these, so your `vk` types are the same as zvkpu's.
pub const vk = @import("vulkan");

pub const Loader = @import("Loader.zig");
pub const Instance = @import("Instance.zig");
pub const Adapter = @import("Adapter.zig");
pub const Capabilities = @import("Capabilities.zig");
pub const Device = @import("Device.zig");
pub const Queue = @import("Queue.zig");
pub const sync = @import("sync.zig");
pub const CommandPool = @import("CommandPool.zig");
pub const CommandBuffer = @import("CommandBuffer.zig");
pub const Swapchain = @import("Swapchain.zig");
pub const memory = @import("memory.zig");
pub const descriptor = @import("descriptor.zig");
pub const Shader = @import("Shader.zig");
pub const pipeline = @import("pipeline.zig");
pub const rt = @import("rt.zig");
pub const Profiler = @import("Profiler.zig");
pub const debug = @import("debug.zig");

test {
    // Zig compiles only what is used. This makes every declaration count as used, so the tests check them all.
    refAll(@This());
}

fn refAll(comptime T: type) void {
    const std = @import("std");
    inline for (comptime std.meta.declarations(T)) |name| {
        // The bindings are generated and large. They are checked where zvkpu uses them.
        if (comptime std.mem.eql(u8, name, "vk")) continue;
        const Decl = @TypeOf(@field(T, name));
        if (Decl == type and @typeInfo(@field(T, name)) == .@"struct") refAll(@field(T, name)) else _ = &@field(T, name);
    }
}
