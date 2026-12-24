//! What every file of `wgpu/` shares.

const std = @import("std");
const builtin = @import("builtin");

pub const c = @import("webgpu");

pub const Error = error{
    OutOfMemory,
    /// WebGPU refused the call. The log says why.
    Rejected,
};

/// In a browser, through emdawnwebgpu instead of wgpu-native. The page cannot stop, so nothing here waits: see `Device`.
pub const is_web = builtin.os.tag == .emscripten;

/// What webgpu.h calls undefined, for counts and for sizes.
pub const rest = std.math.maxInt(u32);
pub const whole_size = std.math.maxInt(u64);

/// Gives back one reference to any WebGPU object, or does nothing for null. The GPU's own use of it counts too, so what
/// submitted work still needs lives on.
pub fn release(object: anytype) void {
    inline for (objects) |name| {
        if (@TypeOf(object) == @field(c, "WGPU" ++ name)) {
            if (object != null) @field(c, "wgpu" ++ name ++ "Release")(object);
            return;
        }
    }
    @compileError("not a WebGPU object: " ++ @typeName(@TypeOf(object)));
}

/// Whether `release` takes a `T`.
pub fn isObject(comptime T: type) bool {
    inline for (objects) |name| if (T == @field(c, "WGPU" ++ name)) return true;
    return false;
}

const objects = .{
    "Adapter",        "BindGroup",          "BindGroupLayout", "Buffer",            "CommandBuffer",
    "CommandEncoder", "ComputePassEncoder", "ComputePipeline", "Device",            "Instance",
    "PipelineLayout", "QuerySet",           "Queue",           "RenderPassEncoder", "RenderPipeline",
    "Sampler",        "ShaderModule",       "Surface",         "Texture",           "TextureView",
};

/// For wgpu, which copies what it keeps.
pub fn text(from: []const u8) c.WGPUStringView {
    return .{ .data = from.ptr, .length = from.len };
}

/// What wgpu says. Empty when it says nothing.
pub fn slice(from: c.WGPUStringView) []const u8 {
    if (from.data == null) return "";
    return if (from.length == std.math.maxInt(usize)) std.mem.span(from.data) else from.data[0..from.length];
}
