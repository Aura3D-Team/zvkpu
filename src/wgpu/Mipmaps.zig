//! Fills the mip levels of a texture from its first one: WebGPU has no blit, so each level is drawn from the one above.

const Mipmaps = @This();

const std = @import("std");
const core = @import("core.zig");
const c = core.c;
const Device = @import("Device.zig");

device: *const Device,
/// One per format that needed it, made on any thread.
pipelines: std.AutoHashMapUnmanaged(c.WGPUTextureFormat, c.WGPURenderPipeline),
sampler: c.WGPUSampler,
module: c.WGPUShaderModule,
mutex: std.Io.Mutex,
allocator: std.mem.Allocator,
io: std.Io,

/// `device` must be open and outlive this. The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, io: std.Io, device: *const Device) core.Error!Mipmaps {
    const sampler = try device.create("Sampler", &.{
        .addressModeU = c.WGPUAddressMode_ClampToEdge,
        .addressModeV = c.WGPUAddressMode_ClampToEdge,
        .addressModeW = c.WGPUAddressMode_ClampToEdge,
        .magFilter = c.WGPUFilterMode_Linear,
        .minFilter = c.WGPUFilterMode_Linear,
        .maxAnisotropy = 1,
    });
    errdefer core.release(sampler);
    return .{
        .device = device,
        .pipelines = .empty,
        .sampler = sampler,
        .module = try device.createShader(@embedFile("../shaders/mips.wgsl")),
        .mutex = .init,
        .allocator = allocator,
        .io = io,
    };
}

pub fn deinit(self: *Mipmaps) void {
    var pipelines = self.pipelines.valueIterator();
    while (pipelines.next()) |pipeline| core.release(pipeline.*);
    self.pipelines.deinit(self.allocator);
    core.release(self.module);
    core.release(self.sampler);
    self.* = undefined;
}

/// Records every level but the first, of every layer. The texture must be flat, sampled and a render attachment.
/// `error.Unsupported` for formats that cannot be filtered.
pub fn generate(
    self: *Mipmaps,
    encoder: c.WGPUCommandEncoder,
    texture: c.WGPUTexture,
) (core.Error || error{Unsupported})!void {
    if (c.wgpuTextureGetDimension(texture) != c.WGPUTextureDimension_2D) return error.Unsupported;
    const pipeline = try self.pipelineFor(c.wgpuTextureGetFormat(texture));
    const layout = c.wgpuRenderPipelineGetBindGroupLayout(pipeline, 0);
    defer core.release(layout);
    for (0..c.wgpuTextureGetDepthOrArrayLayers(texture)) |layer| {
        var source = view(texture, 0, layer);
        defer core.release(source);
        for (1..c.wgpuTextureGetMipLevelCount(texture)) |mip| {
            const target = view(texture, mip, layer);
            const group = c.wgpuDeviceCreateBindGroup(self.device.handle, &.{
                .layout = layout,
                .entryCount = 2,
                .entries = &[_]c.WGPUBindGroupEntry{
                    .{ .binding = 0, .textureView = source },
                    .{ .binding = 1, .sampler = self.sampler },
                },
            });
            defer core.release(group);
            const pass = c.wgpuCommandEncoderBeginRenderPass(encoder, &.{
                .colorAttachmentCount = 1,
                .colorAttachments = &.{
                    .view = target,
                    .depthSlice = core.rest,
                    .loadOp = c.WGPULoadOp_Clear,
                    .storeOp = c.WGPUStoreOp_Store,
                },
            });
            defer core.release(pass);
            c.wgpuRenderPassEncoderSetPipeline(pass, pipeline);
            c.wgpuRenderPassEncoderSetBindGroup(pass, 0, group, 0, null);
            c.wgpuRenderPassEncoderDraw(pass, 3, 1, 0, 0);
            c.wgpuRenderPassEncoderEnd(pass);
            core.release(source);
            source = target;
        }
    }
}

fn view(texture: c.WGPUTexture, mip: usize, layer: usize) c.WGPUTextureView {
    return c.wgpuTextureCreateView(texture, &.{
        .dimension = c.WGPUTextureViewDimension_2D,
        .baseMipLevel = @intCast(mip),
        .mipLevelCount = 1,
        .baseArrayLayer = @intCast(layer),
        .arrayLayerCount = 1,
    });
}

fn pipelineFor(self: *Mipmaps, format: c.WGPUTextureFormat) (core.Error || error{Unsupported})!c.WGPURenderPipeline {
    const is_filterable = switch (format) {
        c.WGPUTextureFormat_R32Float,
        c.WGPUTextureFormat_RG32Float,
        c.WGPUTextureFormat_RGBA32Float,
        => self.device.has(c.WGPUFeatureName_Float32Filterable),
        c.WGPUTextureFormat_R32Uint, c.WGPUTextureFormat_Depth32Float => false,
        else => true,
    };
    if (!is_filterable) return error.Unsupported;

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    if (self.pipelines.get(format)) |pipeline| return pipeline;
    try self.pipelines.ensureUnusedCapacity(self.allocator, 1);
    const pipeline = try self.device.create("RenderPipeline", &.{
        .label = core.text("mips"),
        .vertex = .{ .module = self.module, .entryPoint = core.text("vs_main") },
        .primitive = .{ .topology = c.WGPUPrimitiveTopology_TriangleList },
        .multisample = .{ .count = 1, .mask = core.rest },
        .fragment = &.{
            .module = self.module,
            .entryPoint = core.text("fs_main"),
            .targetCount = 1,
            .targets = &.{ .format = format, .writeMask = c.WGPUColorWriteMask_All },
        },
    });
    self.pipelines.putAssumeCapacity(format, pipeline);
    return pipeline;
}
