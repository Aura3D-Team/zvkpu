//! SPIR-V bytes, an entry point name and a stage. zvkpu never compiles shaders and never reads files.
//!
//! - The caller passes the bytes, usually from `@embedFile`. The length must be a multiple of 4 and the first word
//!   `0x07230203`, or `init` returns an error.
//! - `VkShaderModule` is optional: with Vulkan 1.4 or maintenance5 the bytes are chained into the pipeline stage
//!   instead. A module is created only as the 1.3 fallback.
//!
//! Watch out
//! - `@embedFile` has alignment 1 but Vulkan reads `u32` words: `const spv align(4) = @embedFile("a.spv").*;`.
//! - Run `spirv-val` on the output. Drivers crash on invalid SPIR-V instead of reporting it.

const Shader = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("Device.zig");

const spirv_magic = 0x07230203;

/// SPIR-V words. Not owned: they must live until the pipeline is created.
words: []const u32,
/// Exactly one stage.
stage: vk.ShaderStageFlags,
entry: [*:0]const u8 = "main",
/// Values for the shader's specialization constants. Those not listed keep their default.
constants: []const Constant = &.{},

/// One 32-bit specialization constant.
pub const Constant = extern struct {
    id: u32,
    bits: u32,

    /// `value` is an `i32`, `u32`, `f32` or `bool`.
    pub fn init(id: u32, value: anytype) Constant {
        return .{ .id = id, .bits = switch (@TypeOf(value)) {
            bool => @intFromBool(value),
            i32, u32, f32 => @bitCast(value),
            else => |T| @compileError("not a 32-bit specialization constant: " ++ @typeName(T)),
        } };
    }
};

/// Checks that `bytes` look like SPIR-V for this machine. It does not validate them: that is the job of `spirv-val`.
pub fn init(stage: vk.ShaderStageFlags, bytes: []align(4) const u8) error{InvalidSpirv}!Shader {
    if (bytes.len == 0 or bytes.len % 4 != 0) return error.InvalidSpirv;
    const words = std.mem.bytesAsSlice(u32, bytes);
    if (words[0] != spirv_magic) return error.InvalidSpirv;
    return .{ .words = words, .stage = stage };
}

/// What `vkCreate...Pipelines` takes, for several shaders. The pipeline files use it. Not needed to create pipelines.
pub const Stages = struct {
    infos: []vk.PipelineShaderStageCreateInfo,
    device: vk.DeviceProxy,

    /// Everything that Vulkan reads is allocated from `arena`. Call `deinit` once the pipeline exists.
    pub fn init(
        arena: std.mem.Allocator,
        device: *const Device,
        shaders: []const Shader,
    ) (std.mem.Allocator.Error || vk.DeviceWrapper.CreateShaderModuleError)!Stages {
        var self: Stages = .{
            .infos = try arena.alloc(vk.PipelineShaderStageCreateInfo, shaders.len),
            .device = device.proxy(),
        };
        const modules = try arena.alloc(vk.ShaderModuleCreateInfo, shaders.len);

        for (self.infos, modules, shaders, 0..) |*info, *module, shader, i| {
            errdefer (Stages{ .infos = self.infos[0..i], .device = self.device }).deinit();
            module.* = .{ .code_size = shader.words.len * @sizeOf(u32), .p_code = shader.words.ptr };
            info.* = .{
                .stage = shader.stage,
                .p_name = shader.entry,
                .p_specialization_info = if (shader.constants.len > 0)
                    try specialization(arena, shader.constants)
                else
                    null,
            };
            // With maintenance5 the code goes straight into the pipeline, and no module object exists.
            if (device.capabilities.maintenance5)
                info.p_next = module
            else
                info.module = try self.device.createShaderModule(module, null);
        }
        return self;
    }

    pub fn deinit(self: *const Stages) void {
        for (self.infos) |info| self.device.destroyShaderModule(info.module, null);
    }

    fn specialization(
        arena: std.mem.Allocator,
        constants: []const Constant,
    ) std.mem.Allocator.Error!*const vk.SpecializationInfo {
        const entries = try arena.alloc(vk.SpecializationMapEntry, constants.len);
        for (entries, constants, 0..) |*entry, constant, i| entry.* = .{
            .constant_id = constant.id,
            .offset = @intCast(i * @sizeOf(Constant) + @offsetOf(Constant, "bits")),
            .size = @sizeOf(u32),
        };
        const info = try arena.create(vk.SpecializationInfo);
        info.* = .{
            .map_entry_count = @intCast(entries.len),
            .p_map_entries = entries.ptr,
            .data_size = constants.len * @sizeOf(Constant),
            .p_data = constants.ptr,
        };
        return info;
    }
};
