//! The public face of zvkpu. Consumers write `const zvkpu = @import("zvkpu");` and see only what is listed here.
//!
//! - `pub const vk = @import("vulkan");`: zender and the examples must use the same `vk` types as zvkpu.
//! - One re-export per public file, and no logic.
//!
//! Zig only compiles what something uses, so the `refAll` test below keeps every declaration compiling.

const std = @import("std");

/// Of this package, as its `build.zig.zon` says.
pub const version = @import("build_options").zvkpu_version;

/// The Vulkan bindings. Use these, so your `vk` types are the same as zvkpu's.
pub const vk = @import("vulkan");

pub const Loader = @import("Loader.zig");
pub const Instance = @import("Instance.zig");
pub const Adapter = @import("Adapter.zig");
pub const Capabilities = @import("Capabilities.zig");
pub const Device = @import("Device.zig");
pub const Queue = @import("Queue.zig");
pub const Serial = @import("Serial.zig");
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
/// CPU time per phase of a frame: `PhaseTimer(MyPhases)`.
pub const PhaseTimer = @import("phase_timer.zig").PhaseTimer;
pub const Metrics = @import("Metrics.zig");
pub const stats = @import("stats.zig");
pub const TrackingAllocator = @import("TrackingAllocator.zig");
pub const debug = @import("debug.zig");
pub const surface = @import("surface.zig");

/// WebGPU, through wgpu-native.
pub const wgpu = @import("wgpu.zig");

test {
    // Zig compiles only what is used. This makes every declaration count as used, so the tests check them all.
    refAll(@This());
}

fn refAll(comptime T: type) void {
    inline for (comptime std.meta.declarations(T)) |name| {
        // The bindings are generated and large. They are checked where zvkpu uses them.
        if (comptime (std.mem.eql(u8, name, "vk") or std.mem.eql(u8, name, "c"))) continue;
        const Decl = @TypeOf(@field(T, name));
        const is_namespace = Decl == type and @typeInfo(@field(T, name)) == .@"struct";
        if (is_namespace) refAll(@field(T, name)) else _ = &@field(T, name);
    }
}
