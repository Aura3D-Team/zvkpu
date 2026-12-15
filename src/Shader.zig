//! SPIR-V bytes, an entry point name and a stage. zvkpu never compiles shaders and never reads files.
//!
//! Design
//! - The caller passes the bytes, usually from `@embedFile`. Check that the length is a multiple of 4 and that the
//!   first word is `0x07230203`. Return an error otherwise.
//! - `VkShaderModule` is optional now. With Vulkan 1.4 or maintenance5, chain `ShaderModuleCreateInfo` into the
//!   pipeline's shader stage and skip the object. Create a module only as the 1.3 fallback.
//!
//! Writing shaders today
//! - Slang is the Khronos-hosted language with real pointers (`MyStruct*`), generics and modules. It fits the
//!   "one root pointer" style well.
//! - Example: `slangc cull.slang -target spirv -entry main -stage compute -o cull.spv`
//! - For the descriptor heap path add `-capability spvDescriptorHeapEXT`. For `ResourceDescriptorHeap[i]` with one
//!   stride add `-spirv-unified-descriptor-heap-stride`.
//! - Compile both variants (heap and descriptor indexing) when you support both paths.
//!
//! Watch out
//! - `@embedFile` returns bytes with alignment 1, but Vulkan reads `u32` words. Force the alignment:
//!   `const spv align(4) = @embedFile("cull.spv").*;`, then `Shader.init(.{ .compute = true }, &spv)`.
//! - Run `spirv-val` on the output. Drivers crash on invalid SPIR-V instead of reporting it.
//! - VK_EXT_shader_object removes pipelines completely, and a KHR version is in progress. Driver coverage is still
//!   uneven, so pipelines stay the main path here. Revisit this when the KHR version ships.
//!
//! In Aura3D (C++ 0.13)
//! - Aura3D writes every shader once, in WGSL (`engine/shaders/*.wgsl`). WebGPU takes it as it is; for Vulkan, naga
//!   31.0.1 compiles it to SPIR-V at build time and `cmake/Shaders.cmake` embeds the result as a header.
//! - If you move to Slang, keep that property: one source, compiled for both tiers (`-target spirv` and `-target
//!   wgsl`), so the two backends cannot drift apart.
//! - naga turns every `texture_depth_2d` into a shadow sampler. Expect differences like that from any translator, and
//!   test each target.
//!
//! Tools
//! - `slangc` as a build step is enough: `b.addSystemCommand` + `addOutputFileArg`, and `@embedFile` takes the result.
//! - zslang (Zig 0.17): packages the Slang compiler with Zig bindings. Use it when you want hot reload, or no tool to
//!   install. Its authors call it work in progress. https://github.com/zig-gamedev/zslang
//! - `spirv-val` and `spirv-dis` (package `spirv-tools`).
//!
//! Links
//! - Slang user guide: https://docs.shader-slang.org/en/latest/external/slang/docs/user-guide/index.html
//! - Slang and SPIR-V: https://docs.shader-slang.org/en/latest/external/slang/docs/user-guide/a2-01-spirv-target-specific.html
//! - maintenance5: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_maintenance5.html
//! - Shader objects: https://docs.vulkan.org/refpages/latest/refpages/source/VK_EXT_shader_object.html
//! - SPIR-V tools: https://github.com/KhronosGroup/SPIRV-Tools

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

    pub fn deinit(self: Stages) void {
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
