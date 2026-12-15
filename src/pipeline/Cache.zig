//! Saves compiled pipelines between runs, so the second start is fast.
//!
//! Design
//! - Wraps `VkPipelineCache`. `init` takes optional bytes, `serialize` returns bytes. zvkpu does no file I/O: the app
//!   decides where the file lives.
//! - One cache for all pipelines. Creating pipelines from several threads with it is allowed.
//!
//! Watch out
//! - Check the header yourself before passing old bytes in: vendor id, device id and `pipelineCacheUUID`. A driver
//!   update makes old data useless, and corrupted files do reach users.
//! - Write to a temporary file and rename it, so a crash never leaves half a cache. That part is the app's job.
//!
//! Newer and optional: VK_KHR_pipeline_binary gives one key and one blob per pipeline, so the app can ship and
//! manage them one by one. Add it when the single cache becomes a problem.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkPipelineCache/`: one `VkPipelineCache`, saved and loaded by the
//!   engine itself.
//!
//! Tools
//! - std: `std.mem.bytesToValue` reads the header from unaligned bytes. On the app's side, `std.Io.Dir.createFileAtomic` does
//!   the temporary file and rename.
//! - vulkan-zig: `getPipelineCacheDataAlloc` returns `[]void` on the pinned commit, so `serialize` calls the plain
//!   version.
//!
//! Links
//! - Pipeline cache: https://docs.vulkan.org/spec/latest/chapters/pipelines.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/performance/pipeline_cache
//! - Pipeline binaries: https://docs.vulkan.org/features/latest/features/proposals/VK_KHR_pipeline_binary.html

const Cache = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("../Device.zig");

const log = std.log.scoped(.zvkpu_pipeline);

handle: vk.PipelineCache,

/// `saved` is what `serialize` returned in an earlier run, or null. Bytes from another GPU or driver are ignored, and
/// the cache starts empty. The caller calls `deinit`.
pub fn init(device: *const Device, saved: ?[]const u8) vk.DeviceWrapper.CreatePipelineCacheError!Cache {
    const usable = if (saved) |bytes| isFrom(device, bytes) else false;
    if (saved != null and !usable)
        log.info("the saved pipeline cache does not match this GPU and driver: starting empty", .{});
    return .{ .handle = try device.proxy().createPipelineCache(&.{
        .initial_data_size = if (usable) saved.?.len else 0,
        .p_initial_data = if (usable) saved.?.ptr else null,
    }, null) };
}

/// Pipelines made with it keep working.
pub fn deinit(self: *Cache, device: *const Device) void {
    device.proxy().destroyPipelineCache(self.handle, null);
    self.* = undefined;
}

/// The bytes to save for the next run. The caller frees them with `allocator`.
pub fn serialize(
    self: *const Cache,
    allocator: std.mem.Allocator,
    device: *const Device,
) (std.mem.Allocator.Error || vk.DeviceWrapper.GetPipelineCacheDataError)![]u8 {
    const vkd = device.proxy();
    while (true) {
        var size: usize = 0;
        _ = try vkd.getPipelineCacheData(self.handle, &size, null);
        const bytes = try allocator.alloc(u8, size);
        errdefer allocator.free(bytes);
        // Another thread may have added a pipeline since the size was asked. Then it no longer fits: ask again.
        if (try vkd.getPipelineCacheData(self.handle, &size, bytes.ptr) == .incomplete) {
            allocator.free(bytes);
            continue;
        }
        return if (size == bytes.len) bytes else allocator.realloc(bytes, size);
    }
}

fn isFrom(device: *const Device, bytes: []const u8) bool {
    const Header = vk.PipelineCacheHeaderVersionOne;
    if (bytes.len < @sizeOf(Header)) return false;
    const properties = &device.properties.core;
    const uuid = bytes[@offsetOf(Header, "pipeline_cache_uuid")..][0..vk.UUID_SIZE];
    // The header is little-endian on every machine.
    return readField(bytes, "header_size") >= @sizeOf(Header) and
        readField(bytes, "header_version") == @backingInt(vk.PipelineCacheHeaderVersion.one) and
        readField(bytes, "vendor_id") == properties.vendor_id and
        readField(bytes, "device_id") == properties.device_id and
        std.mem.eql(u8, uuid, &properties.pipeline_cache_uuid);
}

fn readField(bytes: []const u8, comptime field: []const u8) u32 {
    return std.mem.readInt(u32, bytes[@offsetOf(vk.PipelineCacheHeaderVersionOne, field)..][0..4], .little);
}
