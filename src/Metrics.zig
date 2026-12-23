//! The benchmark run: frame times, phases, GPU time and memory, collected once a frame and written as one JSON report
//! with a pass or fail verdict. The app decides when the run ends and where the report goes:
//!
//! ```zig
//! var metrics: zvkpu.Metrics = try .init(gpa, .{ .phases = &Timer.phase_names, .frames = 1000 });
//! defer metrics.deinit();
//! // each frame:
//! const frame = timer.endFrame();
//! metrics.add(.{ .ns = frame.ns, .phase_ns = &frame.phase_ns, .live_bytes = tracking.snapshot().live_bytes });
//! if (metrics.isDone()) {
//!     try metrics.writeReport(&file_writer.interface, gpa, .{ .backend = "vulkan" });
//!     break;
//! }
//! ```
//!
//! Raw samples live in a ring of `Options.capacity` frames, so memory stays bounded on a long run. Totals that a window
//! would distort (frame count, mean, extremes, the memory trend) are kept for the whole run.

const Metrics = @This();

const std = @import("std");
const builtin = @import("builtin");
const stats = @import("stats.zig");
const TrackingAllocator = @import("TrackingAllocator.zig");
const Heap = @import("memory/Heap.zig");

/// Bumped when a field of the report changes meaning.
pub const schema = 1;

options: Options,
/// Ring of the latest frames: `frame_ns[i]`, and `phase_ns[i * phases.len ..][0..phases.len]`.
frame_ns: []u64,
phase_ns: []u64,
/// Zero where the frame had no GPU time.
gpu_ns: []u64,
next: usize,
is_wrapped: bool,

warmup_left: u32,
captured: u64,
total_ns: u64,
min_ns: u64,
max_ns: u64,
phase_total_ns: []u64,
over_budget: u64,
streak: u32,
max_streak: u32,
/// Live bytes against the frame index, for the leak check.
live_trend: stats.Trend,
/// Counters at the first captured frame, to tell the run from the startup.
first_live_bytes: ?u64,
first_allocations: ?u64,
last_live_bytes: ?u64,
last_allocations: ?u64,
gpu_frames: u64,
allocator: std.mem.Allocator,

/// What to measure, and when the run fails.
pub const Options = struct {
    /// Names of the phases each frame reports, in order: `PhaseTimer(Phase).phase_names`. Must outlive the metrics.
    phases: []const []const u8 = &.{},
    /// Free text copied into the report, such as a commit or a scene.
    label: []const u8 = "",
    /// Frames ignored at the start: shader compilation, uploads and a settling swapchain would skew p99.
    warmup_frames: u32 = 60,
    /// Frames kept for the distributions: 20000 is about 5 minutes at 60 FPS.
    capacity: u32 = 20000,
    /// Frames after which `isDone` is true. Zero: the app ends the run.
    frames: u64 = 0,
    /// The time a frame must stay under: 60 FPS by default.
    budget_ns: u64 = std.time.ns_per_s / 60,
    /// The share of frames over budget above which the run fails.
    max_over_budget: f64 = 0.05,
    /// Growth of live bytes per frame, fitted over the whole run, above which the run fails as a leak.
    max_leak_bytes_per_frame: f64 = 1024,
};

/// One frame.
pub const Frame = struct {
    /// Since the previous frame ended.
    ns: u64,
    /// One per `Options.phases`, or empty.
    phase_ns: []const u64 = &.{},
    /// From `Profiler`, when the frame was measured on the GPU.
    gpu_ns: ?u64 = null,
    /// From a `TrackingAllocator` of the app, for the leak check.
    live_bytes: ?u64 = null,
    allocations: ?u64 = null,
};

/// What the report says besides the frames. All optional.
pub const Extra = struct {
    /// Such as "vulkan" or "wgpu".
    backend: []const u8 = "",
    /// The app's tracked allocators.
    cpu: []const Tagged = &.{},
    /// `memory.Heap.stats`.
    gpu_heap: ?Heap.Stats = null,
    /// `memory.Heap.budget` of the device-local heap.
    gpu_budget: ?Heap.Budget = null,
    /// `memory.DriverAllocator.snapshot`.
    driver: ?TrackingAllocator.Snapshot = null,
    /// `Profiler.dropped`.
    gpu_dropped: u64 = 0,

    /// The counters of one allocator, under a name for the report.
    pub const Tagged = struct { tag: []const u8, snapshot: TrackingAllocator.Snapshot };
};

/// Allocates the ring now: `add` never allocates. The caller calls `deinit`.
pub fn init(allocator: std.mem.Allocator, options: Options) std.mem.Allocator.Error!Metrics {
    const capacity = @max(1, options.capacity);
    const frame_ns = try allocator.alloc(u64, capacity);
    errdefer allocator.free(frame_ns);
    const phase_ns = try allocator.alloc(u64, capacity * options.phases.len);
    errdefer allocator.free(phase_ns);
    const gpu_ns = try allocator.alloc(u64, capacity);
    errdefer allocator.free(gpu_ns);
    const phase_total_ns = try allocator.alloc(u64, options.phases.len);
    @memset(phase_total_ns, 0);
    return .{
        .options = options,
        .frame_ns = frame_ns,
        .phase_ns = phase_ns,
        .gpu_ns = gpu_ns,
        .next = 0,
        .is_wrapped = false,
        .warmup_left = options.warmup_frames,
        .captured = 0,
        .total_ns = 0,
        .min_ns = std.math.maxInt(u64),
        .max_ns = 0,
        .phase_total_ns = phase_total_ns,
        .over_budget = 0,
        .streak = 0,
        .max_streak = 0,
        .live_trend = .{},
        .first_live_bytes = null,
        .first_allocations = null,
        .last_live_bytes = null,
        .last_allocations = null,
        .gpu_frames = 0,
        .allocator = allocator,
    };
}

pub fn deinit(self: *Metrics) void {
    self.allocator.free(self.phase_total_ns);
    self.allocator.free(self.gpu_ns);
    self.allocator.free(self.phase_ns);
    self.allocator.free(self.frame_ns);
    self.* = undefined;
}

/// Records one frame. Cheap enough for every frame: no allocation, no sorting, no I/O.
pub fn add(self: *Metrics, frame: Frame) void {
    if (self.warmup_left > 0) {
        self.warmup_left -= 1;
        return;
    }
    const phase_count = self.options.phases.len;
    std.debug.assert(frame.phase_ns.len == phase_count or frame.phase_ns.len == 0);

    self.frame_ns[self.next] = frame.ns;
    self.gpu_ns[self.next] = frame.gpu_ns orelse 0;
    const phases = self.phase_ns[self.next * phase_count ..][0..phase_count];
    if (frame.phase_ns.len == 0) @memset(phases, 0) else @memcpy(phases, frame.phase_ns);
    self.next += 1;
    if (self.next == self.frame_ns.len) {
        self.next = 0;
        self.is_wrapped = true;
    }

    self.captured += 1;
    self.total_ns += frame.ns;
    self.min_ns = @min(self.min_ns, frame.ns);
    self.max_ns = @max(self.max_ns, frame.ns);
    for (self.phase_total_ns, phases) |*total, ns| total.* += ns;
    if (frame.gpu_ns != null) self.gpu_frames += 1;

    if (frame.ns > self.options.budget_ns) {
        self.over_budget += 1;
        self.streak += 1;
        self.max_streak = @max(self.max_streak, self.streak);
    } else {
        self.streak = 0;
    }

    if (frame.live_bytes) |live| {
        if (self.first_live_bytes == null) self.first_live_bytes = live;
        self.last_live_bytes = live;
        self.live_trend.add(@floatFromInt(live));
    }
    if (frame.allocations) |count| {
        if (self.first_allocations == null) self.first_allocations = count;
        self.last_allocations = count;
    }
}

/// Whether `Options.frames` were captured. Always false when it is zero.
pub fn isDone(self: *const Metrics) bool {
    return self.options.frames > 0 and self.captured >= self.options.frames;
}

/// Whether the run passes every check of the report.
pub fn passes(self: *const Metrics) bool {
    return self.captured > 0 and self.overBudgetShare() <= self.options.max_over_budget and self.leakOk();
}

/// Writes the report as JSON. `scratch` is used for sorting and freed before returning.
pub fn writeReport(
    self: *const Metrics,
    writer: *std.Io.Writer,
    scratch: std.mem.Allocator,
    extra: Extra,
) (std.Io.Writer.Error || std.mem.Allocator.Error)!void {
    const window = if (self.is_wrapped) self.frame_ns.len else self.next;
    // One buffer for the samples of a metric, one to sort them in.
    const samples = try scratch.alloc(f64, window);
    defer scratch.free(samples);
    const sorted = try scratch.alloc(f64, window);
    defer scratch.free(sorted);

    var json: std.json.Stringify = .{ .writer = writer, .options = .{ .whitespace = .indent_2 } };
    try json.beginObject();
    try field(&json, "schema", schema);
    try field(&json, "label", self.options.label);
    try field(&json, "build", .{
        .configuration = @tagName(builtin.mode),
        .target = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.abi),
        .zig = builtin.zig_version_string,
    });
    try field(&json, "run", .{
        .backend = extra.backend,
        .frames_captured = self.captured,
        .frames_warmup = self.options.warmup_frames,
        .wall_seconds = seconds(self.total_ns),
        .sample_window = window,
        .sample_capacity = self.frame_ns.len,
        .window_truncated = self.is_wrapped,
    });

    // The frame times, in milliseconds.
    for (samples, 0..) |*sample, i| sample.* = millis(self.frame_ns[i]);
    const frame = stats.summarize(samples, sorted);
    const budget_ms = millis(self.options.budget_ns);

    try json.objectField("verdict");
    try self.writeVerdict(&json);

    try json.objectField("frame");
    try json.beginObject();
    try field(&json, "cpu_ms", frame);
    try field(&json, "fps", .{
        .mean = perSecond(frame.mean),
        .median = perSecond(frame.median),
        .one_percent_low = perSecond(frame.p99),
        .five_percent_low = perSecond(frame.p95),
    });
    try field(&json, "budget", .{
        .target_ms = budget_ms,
        .over_budget_frames = self.over_budget,
        .over_budget_ratio = self.overBudgetShare(),
        .max_consecutive_over_budget = self.max_streak,
        .probability_empirical = stats.exceedance(samples, budget_ms),
        .probability_normal_fit = stats.normalExceedance(frame, budget_ms),
    });
    try field(&json, "whole_run", .{
        .frames = self.captured,
        .mean_ms = self.meanMillis(self.total_ns),
        .min_ms = if (self.captured > 0) millis(self.min_ns) else 0,
        .max_ms = millis(self.max_ns),
    });
    try json.endObject();

    try json.objectField("phases");
    try json.beginObject();
    const phase_count = self.options.phases.len;
    var accounted_total: u64 = 0;
    for (self.options.phases, 0..) |name, phase| {
        for (samples, 0..) |*sample, i| sample.* = millis(self.phase_ns[i * phase_count + phase]);
        try self.writePhase(&json, name, stats.summarize(samples, sorted), self.phase_total_ns[phase]);
        accounted_total += self.phase_total_ns[phase];
    }
    for (samples, 0..) |*sample, i| {
        var accounted: u64 = 0;
        for (self.phase_ns[i * phase_count ..][0..phase_count]) |ns| accounted += ns;
        sample.* = millis(self.frame_ns[i] -| accounted);
    }
    try self.writePhase(&json, "unscoped", stats.summarize(samples, sorted), self.total_ns -| accounted_total);
    try json.endObject();

    try json.objectField("gpu");
    try json.beginObject();
    try field(&json, "available", self.gpu_frames > 0 or extra.gpu_heap != null);
    try json.objectField("timing");
    try json.beginObject();
    try field(&json, "available", self.gpu_frames > 0);
    try field(&json, "dropped_samples", extra.gpu_dropped);
    if (self.gpu_frames > 0) {
        var count: usize = 0;
        for (self.gpu_ns[0..window]) |ns| {
            if (ns == 0) continue;
            samples[count] = millis(ns);
            count += 1;
        }
        try field(&json, "frame_ms", stats.summarize(samples[0..count], sorted));
    }
    try json.endObject();
    try json.objectField("memory");
    try json.beginObject();
    try field(&json, "available", extra.gpu_heap != null);
    if (extra.gpu_heap) |heap| try field(&json, "device", .{
        .live_blocks = heap.blocks,
        .live_bytes = heap.reserved,
        .in_use_bytes = heap.used,
        .reserved_bytes = heap.reserved -| heap.used,
    });
    if (extra.driver) |driver| try field(&json, "host", .{
        .live_bytes = driver.live_bytes,
        .peak_bytes = driver.peak_bytes,
        .allocation_count = driver.allocations,
        .free_count = driver.frees,
    });
    if (extra.gpu_budget) |budget| try field(&json, "budget", .{
        .device_local_bytes = budget.available,
        .usage_bytes = budget.used,
    });
    try json.endObject();
    try json.endObject();

    try json.objectField("memory");
    try json.beginObject();
    try json.objectField("cpu");
    try json.beginObject();
    try field(&json, "tracked", extra.cpu.len > 0);
    try field(&json, "window", .{
        .live_bytes_delta = delta(self.first_live_bytes, self.last_live_bytes),
        .allocations = delta(self.first_allocations, self.last_allocations),
        .allocations_per_frame = if (self.captured > 0)
            @as(f64, @floatFromInt(delta(self.first_allocations, self.last_allocations))) /
                @as(f64, @floatFromInt(self.captured))
        else
            0,
    });
    try field(&json, "trend", .{ .slope_bytes_per_frame = self.live_trend.slope(), .samples = self.live_trend.count });
    try json.objectField("allocators");
    try json.beginArray();
    for (extra.cpu) |tagged| try writeAllocator(&json, tagged);
    try json.endArray();
    try json.endObject();
    try json.endObject();

    try json.endObject();
    try writer.writeByte('\n');
}

fn writeVerdict(self: *const Metrics, json: *std.json.Stringify) std.Io.Writer.Error!void {
    var text: [160]u8 = undefined;
    const share = self.overBudgetShare();
    const slope = self.live_trend.slope();
    try json.beginObject();
    try field(json, "status", if (self.passes()) "pass" else "fail");
    try json.objectField("checks");
    try json.beginArray();
    try check(json, "frames_captured", self.captured > 0, std.fmt.bufPrint(&text, "{d} frames captured", .{
        self.captured,
    }) catch &text);
    try check(json, "frame_budget", share <= self.options.max_over_budget, std.fmt.bufPrint(
        &text,
        "{d:.2}% of frames over {d:.3} ms (limit {d:.2}%)",
        .{ 100 * share, millis(self.options.budget_ns), 100 * self.options.max_over_budget },
    ) catch &text);
    try check(json, "cpu_memory_trend", self.leakOk(), std.fmt.bufPrint(
        &text,
        "{d:.1} bytes/frame of retained growth (limit {d:.1})",
        .{ slope, self.options.max_leak_bytes_per_frame },
    ) catch &text);
    try json.endArray();
    try json.endObject();
}

fn writePhase(
    self: *const Metrics,
    json: *std.json.Stringify,
    name: []const u8,
    summary: stats.Summary,
    total_ns: u64,
) std.Io.Writer.Error!void {
    const mean = self.meanMillis(total_ns);
    const frame_mean = self.meanMillis(self.total_ns);
    try json.objectField(name);
    try json.beginObject();
    inline for (comptime std.meta.fieldNames(stats.Summary)) |name_of| try field(json, name_of, @field(summary, name_of));
    try field(json, "whole_run_mean_ms", mean);
    try field(json, "share_percent", if (frame_mean > 0) 100 * mean / frame_mean else 0);
    try json.endObject();
}

fn writeAllocator(json: *std.json.Stringify, tagged: Extra.Tagged) std.Io.Writer.Error!void {
    const counts = tagged.snapshot;
    try json.beginObject();
    try field(json, "tag", tagged.tag);
    try field(json, "live_bytes", counts.live_bytes);
    try field(json, "peak_bytes", counts.peak_bytes);
    try field(json, "total_allocated_bytes", counts.allocated_bytes);
    try field(json, "total_freed_bytes", counts.freed_bytes);
    try field(json, "allocation_count", counts.allocations);
    try field(json, "free_count", counts.frees);
    try field(json, "outstanding_allocations", counts.outstanding());
    try json.objectField("size_classes");
    try json.beginArray();
    for (counts.sizes, 0..) |count, class| {
        if (count == 0) continue;
        try json.beginObject();
        try field(json, "min_bytes", TrackingAllocator.sizeClassMin(class));
        if (class + 1 < TrackingAllocator.size_classes)
            try field(json, "max_bytes", TrackingAllocator.sizeClassMin(class + 1) - 1);
        try field(json, "count", count);
        try json.endObject();
    }
    try json.endArray();
    try json.endObject();
}

fn check(json: *std.json.Stringify, name: []const u8, ok: bool, detail: []const u8) std.Io.Writer.Error!void {
    try json.write(.{ .name = name, .status = if (ok) "pass" else "fail", .detail = detail });
}

fn field(json: *std.json.Stringify, name: []const u8, value: anytype) std.Io.Writer.Error!void {
    try json.objectField(name);
    try json.write(value);
}

fn overBudgetShare(self: *const Metrics) f64 {
    if (self.captured == 0) return 0;
    return @as(f64, @floatFromInt(self.over_budget)) / @as(f64, @floatFromInt(self.captured));
}

/// Without tracked memory there is nothing to fail on.
fn leakOk(self: *const Metrics) bool {
    return self.live_trend.slope() <= self.options.max_leak_bytes_per_frame;
}

fn meanMillis(self: *const Metrics, total_ns: u64) f64 {
    if (self.captured == 0) return 0;
    return millis(total_ns) / @as(f64, @floatFromInt(self.captured));
}

fn millis(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

fn seconds(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_s;
}

fn perSecond(ms: f64) f64 {
    return if (ms > 0) 1000 / ms else 0;
}

fn delta(first: ?u64, last: ?u64) i64 {
    return @as(i64, @intCast(last orelse 0)) - @as(i64, @intCast(first orelse 0));
}

test "a run over budget fails and says why" {
    var metrics: Metrics = try .init(std.testing.allocator, .{
        .phases = &.{ "record", "submit" },
        .warmup_frames = 1,
        .capacity = 4,
        .frames = 5,
        .budget_ns = 10 * std.time.ns_per_ms,
    });
    defer metrics.deinit();
    for ([_]u64{ 99, 5, 6, 20, 7, 8 }) |ms| {
        metrics.add(.{ .ns = ms * std.time.ns_per_ms, .phase_ns = &.{ std.time.ns_per_ms, 0 }, .live_bytes = 100 });
    }
    try std.testing.expect(metrics.isDone());
    try std.testing.expect(!metrics.passes()); // one of five frames is over budget: 20%

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try metrics.writeReport(&out.writer, std.testing.allocator, .{ .backend = "test" });
    const report = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, out.written(), .{});
    defer report.deinit();
    const root = report.value.object;
    try std.testing.expectEqualStrings("fail", root.get("verdict").?.object.get("status").?.string);
    try std.testing.expect(root.get("run").?.object.get("window_truncated").?.bool);
    try std.testing.expect(root.get("phases").?.object.contains("submit"));
}
