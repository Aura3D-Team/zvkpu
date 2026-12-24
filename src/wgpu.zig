//! WebGPU through wgpu-native, on Metal, D3D12 or Vulkan: for the machines the Vulkan side of zvkpu cannot run on. And
//! through the browser's own, on the web.
//! Re-exports `wgpu/`, so callers write `zvkpu.wgpu.Device`.

const core = @import("wgpu/core.zig");

/// The C API, as webgpu.h and wgpu.h declare it. Use this one, so your types are the same as zvkpu's.
pub const c = core.c;
pub const Error = core.Error;
pub const release = core.release;
pub const text = core.text;
pub const slice = core.slice;
pub const is_web = core.is_web;
pub const rest = core.rest;
pub const whole_size = core.whole_size;

pub const Device = @import("wgpu/Device.zig");
pub const Surface = @import("wgpu/Surface.zig");
pub const Mipmaps = @import("wgpu/Mipmaps.zig");
pub const Profiler = @import("wgpu/Profiler.zig");
