//! GPU time per named scope, measured with timestamp queries.
//!
//! - One timestamp `VkQueryPool` with a slot per frame in flight. `begin` and `end` each write a timestamp.
//! - Results are read some frames later, without the WAIT flag, so the profiler never stalls the GPU.
//! - Scopes nest, and the depth is stored, so a UI can draw a flame graph. The result is plain data.
//! - With `Capabilities.calibrated_timestamps`, `cpu_start_ns` puts GPU scopes on the CPU's timeline.
//!
//! Watch out
//! - Ticks times `timestampPeriod` is nanoseconds. Mask with the queue family's `timestampValidBits` (zero: none).
//! - Scopes overlap on the GPU, so their sum can exceed the frame.
//! - On tile-based mobile GPUs, timestamps inside a render pass mean little. Measure whole passes.

const Profiler = @This();

const std = @import("std");
const builtin = @import("builtin");
const vk = @import("vulkan");
const Device = @import("Device.zig");

const log = std.log.scoped(.zvkpu_profiler);

device: vk.DeviceProxy,
/// `.null` when the queue has no timestamps. Every call then does nothing.
pool: vk.QueryPool,
ns_per_tick: f64,
/// The bits of a timestamp that count.
tick_mask: u64,
scopes_per_frame: u32,
/// `scopes_per_frame` for each frame slot, one slot after the other.
records: []Record,
/// How many records of each slot are in use.
used: []u32,
/// Memory for the results that `beginFrame` returns.
results: []Result,
/// Raw query results: for each query, the ticks and whether they are there.
ticks: [][2]u64,
slot: u32,
/// How many scopes are open now.
depth: u32,
/// When the results of the latest `beginFrame` started, on the CPU clock: add it to `Result.start_ns`. In nanoseconds,
/// as `std.Io.Clock.awake` counts them on Linux and Android. Null without results, or where the GPU cannot tell.
cpu_start_ns: ?u64,
/// Whether the device can read the GPU's and the CPU's clock together.
is_calibrated: bool,
/// Scopes lost so far: too many in one frame, or not finished when they were read.
dropped: u64,
allocator: std.mem.Allocator,

/// How much room to reserve for queries.
pub const Options = struct {
    /// Frames in flight.
    frames: u32 = 2,
    max_scopes: u32 = 128,
};

/// An open scope. Give it to `end`.
pub const Scope = enum(u32) { none = std.math.maxInt(u32), _ };

/// One finished scope, in the order they began. A scope's children follow it, with a higher `depth`.
pub const Result = struct {
    name: []const u8,
    depth: u32,
    /// Since the start of the frame's earliest scope.
    start_ns: u64,
    duration_ns: u64,
};

const Record = struct { name: []const u8, depth: u32, is_closed: bool };

/// `source` is the queue whose command buffers will be measured. `device` must outlive the profiler. The caller calls
/// `deinit`.
pub fn init(
    allocator: std.mem.Allocator,
    device: *const Device,
    source: Device.FamilyQueue,
    options: Options,
) (std.mem.Allocator.Error || vk.DeviceWrapper.CreateQueryPoolError)!Profiler {
    const vkd = device.proxy();
    const record_count = options.frames * options.max_scopes;

    const records = try allocator.alloc(Record, record_count);
    errdefer allocator.free(records);
    const used = try allocator.alloc(u32, options.frames);
    errdefer allocator.free(used);
    @memset(used, 0);
    const results = try allocator.alloc(Result, options.max_scopes);
    errdefer allocator.free(results);
    const ticks = try allocator.alloc([2]u64, options.max_scopes * 2);
    errdefer allocator.free(ticks);

    const period = device.properties.core.limits.timestamp_period;
    const is_supported = source.timestamp_bits > 0 and period > 0;
    if (!is_supported) log.info("queue family {d} has no timestamps: the profiler is off", .{source.family});

    const pool: vk.QueryPool = if (is_supported) try vkd.createQueryPool(&.{
        .query_type = .timestamp,
        .query_count = record_count * 2,
    }, null) else .null;
    // New queries must be reset before their first use.
    if (is_supported) vkd.resetQueryPool(pool, 0, record_count * 2);

    return .{
        .device = vkd,
        .pool = pool,
        .ns_per_tick = period,
        .tick_mask = if (source.timestamp_bits >= 64)
            std.math.maxInt(u64)
        else
            (@as(u64, 1) << @intCast(source.timestamp_bits)) - 1,
        .scopes_per_frame = options.max_scopes,
        .records = records,
        .used = used,
        .results = results,
        .ticks = ticks,
        .slot = 0,
        .depth = 0,
        .cpu_start_ns = null,
        .is_calibrated = is_supported and canCalibrate(device),
        .dropped = 0,
        .allocator = allocator,
    };
}

/// The GPU must be done with every measured command buffer.
pub fn deinit(self: *Profiler) void {
    self.device.destroyQueryPool(self.pool, null);
    self.allocator.free(self.ticks);
    self.allocator.free(self.results);
    self.allocator.free(self.used);
    self.allocator.free(self.records);
    self.* = undefined;
}

/// Starts recording into frame slot `slot`, and returns what that slot measured the last time. Call it after waiting
/// for the slot's timeline value, where the slot's command pool is reset too: the GPU must be done with it. The result
/// is valid until the next call.
pub fn beginFrame(self: *Profiler, slot: u32) vk.DeviceWrapper.GetQueryPoolResultsError![]const Result {
    std.debug.assert(slot < self.used.len);
    self.slot = slot;
    self.depth = 0;
    self.cpu_start_ns = null;
    if (self.pool == .null or self.used[slot] == 0) return &.{};

    const count = self.used[slot] * 2;
    const first = self.firstQuery(slot);
    // No WAIT flag: the profiler never stalls. A query that is not ready says so, and `collect` drops it.
    _ = try self.device.getQueryPoolResults(
        self.pool,
        first,
        count,
        count * @sizeOf([2]u64),
        self.ticks.ptr,
        @sizeOf([2]u64),
        .{ .@"64" = true, .with_availability = true },
    );
    const results = self.collect(slot);

    self.device.resetQueryPool(self.pool, first, count);
    self.used[slot] = 0;
    return results;
}

/// Opens a scope. `name` must live until the results are read, so use string literals. Scopes nest. All calls must come
/// from one thread, also when they record into different command buffers.
pub fn begin(self: *Profiler, cmd: vk.CommandBufferProxy, name: []const u8) Scope {
    if (self.pool == .null) return .none;
    const index = self.used[self.slot];
    if (index == self.scopes_per_frame) {
        self.dropped += 1;
        return .none;
    }
    self.records[self.slot * self.scopes_per_frame + index] = .{
        .name = name,
        .depth = self.depth,
        .is_closed = false,
    };
    self.used[self.slot] += 1;
    self.depth += 1;
    cmd.writeTimestamp2(.{ .top_of_pipe = true }, self.pool, self.firstQuery(self.slot) + index * 2);
    return @fromBackingInt(@intCast(index));
}

/// Closes a scope, once everything recorded in it has finished on the GPU.
pub fn end(self: *Profiler, cmd: vk.CommandBufferProxy, scope: Scope) void {
    if (scope == .none) return;
    const index = @backingInt(scope);
    self.records[self.slot * self.scopes_per_frame + index].is_closed = true;
    self.depth -= 1;
    cmd.writeTimestamp2(.{ .bottom_of_pipe = true }, self.pool, self.firstQuery(self.slot) + index * 2 + 1);
}

fn firstQuery(self: *const Profiler, slot: u32) u32 {
    return slot * self.scopes_per_frame * 2;
}

/// Turns `ticks` into `results`.
fn collect(self: *Profiler, slot: u32) []const Result {
    const records = self.records[slot * self.scopes_per_frame ..][0..self.used[slot]];

    // Command buffers may run in another order than they were recorded, so look for the earliest scope. Comparing
    // differences instead of values still works when the counter wraps around during the frame.
    var origin: ?u64 = null;
    for (records, 0..) |record, i| {
        const start, const is_ready = self.ticks[i * 2];
        if (!record.is_closed or is_ready == 0) continue;
        if (origin == null or (start -% origin.?) & self.tick_mask > self.tick_mask / 2) origin = start;
    }
    if (origin) |ticks| self.cpu_start_ns = self.cpuTime(ticks);

    var count: usize = 0;
    for (records, 0..) |record, i| {
        const start, const start_ready = self.ticks[i * 2];
        const stop, const stop_ready = self.ticks[i * 2 + 1];
        if (!record.is_closed or start_ready == 0 or stop_ready == 0) {
            self.dropped += 1;
            continue;
        }
        self.results[count] = .{
            .name = record.name,
            .depth = record.depth,
            .start_ns = self.nanoseconds(start -% origin.?),
            .duration_ns = self.nanoseconds(stop -% start),
        };
        count += 1;
    }
    return self.results[0..count];
}

fn nanoseconds(self: *const Profiler, ticks: u64) u64 {
    return @intFromFloat(@as(f64, @floatFromInt(ticks & self.tick_mask)) * self.ns_per_tick);
}

/// When the GPU's counter showed `ticks`, on the CPU clock.
fn cpuTime(self: *const Profiler, ticks: u64) ?u64 {
    if (!self.is_calibrated) return null;
    var now: [2]u64 = undefined;
    _ = self.device.getCalibratedTimestampsKHR(&.{
        .{ .time_domain = .device_khr },
        .{ .time_domain = .clock_monotonic_khr },
    }, &now) catch return null;
    return now[1] -| self.nanoseconds(now[0] -% ticks);
}

fn canCalibrate(device: *const Device) bool {
    // Windows counts in another unit, and has no clock in `std.Io` to compare with.
    if (builtin.os.tag == .windows or !device.capabilities.calibrated_timestamps) return false;
    var domains: [16]vk.TimeDomainKHR = undefined;
    var count: u32 = domains.len;
    _ = device.instance.getPhysicalDeviceCalibrateableTimeDomainsKHR(device.physical_device, &count, &domains) catch
        return false;
    return std.mem.findScalar(vk.TimeDomainKHR, domains[0..count], .device_khr) != null and
        std.mem.findScalar(vk.TimeDomainKHR, domains[0..count], .clock_monotonic_khr) != null;
}
