//! Counts what goes through an allocator: live and peak bytes, allocations, frees, and a histogram of sizes. Wrap any
//! allocator with it, one per tag, so a report says where memory went:
//!
//! ```zig
//! var assets: zvkpu.TrackingAllocator = .init(gpa, "assets");
//! defer _ = assets.deinit(); // logs a leak, with its tag
//! const allocator = assets.allocator();
//! ```
//!
//! Any thread may use it: the counters are relaxed atomics, never a lock. A snapshot taken while other threads
//! allocate can be off by a few, which a report tolerates and a lock on every allocation would not be worth.

const TrackingAllocator = @This();

const std = @import("std");

const log = std.log.scoped(.zvkpu_memory);

child: std.mem.Allocator,
/// Names the counters in logs and reports.
tag: []const u8,
counters: Counters,

/// Allocations by size: class `i` holds those of [2^i, 2^(i+1)) bytes, and the last one everything larger. The same
/// total in a thousand large blocks or ten million small ones behaves nothing alike.
pub const size_classes = 32;

/// Lock-free counters, shared with `memory.DriverAllocator`. On a 32-bit system, those that only grow start over at
/// 4 GiB.
pub const Counters = struct {
    live_bytes: std.atomic.Value(usize) = .init(0),
    peak_bytes: std.atomic.Value(usize) = .init(0),
    allocated_bytes: std.atomic.Value(usize) = .init(0),
    freed_bytes: std.atomic.Value(usize) = .init(0),
    allocations: std.atomic.Value(usize) = .init(0),
    frees: std.atomic.Value(usize) = .init(0),
    sizes: [size_classes]std.atomic.Value(usize) = @splat(.init(0)),

    /// Counts one allocation. From any thread.
    pub fn recordAllocation(self: *Counters, bytes: usize) void {
        _ = self.allocations.fetchAdd(1, .monotonic);
        _ = self.allocated_bytes.fetchAdd(bytes, .monotonic);
        _ = self.sizes[sizeClass(bytes)].fetchAdd(1, .monotonic);
        const live = self.live_bytes.fetchAdd(bytes, .monotonic) + bytes;
        _ = self.peak_bytes.fetchMax(live, .monotonic);
    }

    /// Counts one free. From any thread.
    pub fn recordFree(self: *Counters, bytes: usize) void {
        _ = self.frees.fetchAdd(1, .monotonic);
        _ = self.freed_bytes.fetchAdd(bytes, .monotonic);
        _ = self.live_bytes.fetchSub(bytes, .monotonic);
    }

    /// A resize in place: one block that changed size, not an allocation and a free.
    pub fn recordResize(self: *Counters, old_bytes: usize, new_bytes: usize) void {
        if (new_bytes > old_bytes) {
            const grown = new_bytes - old_bytes;
            _ = self.allocated_bytes.fetchAdd(grown, .monotonic);
            const live = self.live_bytes.fetchAdd(grown, .monotonic) + grown;
            _ = self.peak_bytes.fetchMax(live, .monotonic);
        } else {
            const shrunk = old_bytes - new_bytes;
            _ = self.freed_bytes.fetchAdd(shrunk, .monotonic);
            _ = self.live_bytes.fetchSub(shrunk, .monotonic);
        }
    }

    /// The counters now. While other threads allocate, they may be of slightly different moments.
    pub fn snapshot(self: *const Counters) Snapshot {
        var sizes: [size_classes]u64 = undefined;
        for (&sizes, &self.sizes) |*to, *from| to.* = from.load(.monotonic);
        return .{
            .live_bytes = self.live_bytes.load(.monotonic),
            .peak_bytes = self.peak_bytes.load(.monotonic),
            .allocated_bytes = self.allocated_bytes.load(.monotonic),
            .freed_bytes = self.freed_bytes.load(.monotonic),
            .allocations = self.allocations.load(.monotonic),
            .frees = self.frees.load(.monotonic),
            .sizes = sizes,
        };
    }
};

/// The counters at one moment, as plain numbers.
pub const Snapshot = struct {
    live_bytes: u64 = 0,
    peak_bytes: u64 = 0,
    /// Since `init`, never decreasing.
    allocated_bytes: u64 = 0,
    freed_bytes: u64 = 0,
    allocations: u64 = 0,
    frees: u64 = 0,
    sizes: [size_classes]u64 = @splat(0),

    /// Allocations that were never freed.
    pub fn outstanding(self: Snapshot) u64 {
        return self.allocations -| self.frees;
    }
};

/// Counts what goes through `child`. `tag` must outlive it. The caller calls `deinit`, and must not move the result
/// while an allocator from it is in use.
pub fn init(child: std.mem.Allocator, tag: []const u8) TrackingAllocator {
    return .{ .child = child, .tag = tag, .counters = .{} };
}

/// Logs what was never freed, with the tag, and returns whether anything was.
pub fn deinit(self: *TrackingAllocator) bool {
    const end = self.snapshot();
    const leaked = end.live_bytes > 0 or end.outstanding() > 0;
    if (leaked) log.warn("{s}: {d} bytes in {d} allocations were never freed", .{
        self.tag, end.live_bytes, end.outstanding(),
    });
    self.* = undefined;
    return leaked;
}

/// Give this one to the code to measure. Must not outlive the `TrackingAllocator`.
pub fn allocator(self: *TrackingAllocator) std.mem.Allocator {
    return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
}

/// See `Counters.snapshot`.
pub fn snapshot(self: *const TrackingAllocator) Snapshot {
    return self.counters.snapshot();
}

/// The class `bytes` is counted in: floor(log2(bytes)), at most the last one. Zero bytes count in class 0.
pub fn sizeClass(bytes: usize) usize {
    if (bytes <= 1) return 0;
    return @min(std.math.log2_int(usize, bytes), size_classes - 1);
}

/// The smallest size in class `class`, to label a histogram.
pub fn sizeClassMin(class: usize) u64 {
    return if (class == 0) 0 else @as(u64, 1) << @intCast(class);
}

fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const self: *TrackingAllocator = @ptrCast(@alignCast(context));
    const memory = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
    self.counters.recordAllocation(len);
    return memory;
}

fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const self: *TrackingAllocator = @ptrCast(@alignCast(context));
    if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
    self.counters.recordResize(memory.len, new_len);
    return true;
}

fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
    const self: *TrackingAllocator = @ptrCast(@alignCast(context));
    const moved = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    self.counters.recordResize(memory.len, new_len);
    return moved;
}

fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const self: *TrackingAllocator = @ptrCast(@alignCast(context));
    self.child.rawFree(memory, alignment, ret_addr);
    self.counters.recordFree(memory.len);
}

test "a leak is counted and reported with its tag" {
    var tracking: TrackingAllocator = .init(std.testing.allocator, "test");
    const gpa = tracking.allocator();
    {
        const kept = try gpa.alloc(u8, 100);
        defer gpa.free(kept);
        const freed = try gpa.alloc(u8, 3000);
        gpa.free(freed);

        const now = tracking.snapshot();
        try std.testing.expectEqual(100, now.live_bytes);
        try std.testing.expectEqual(3100, now.peak_bytes);
        try std.testing.expectEqual(1, now.outstanding());
        try std.testing.expectEqual(1, now.sizes[sizeClass(3000)]);
    }
    try std.testing.expect(!tracking.deinit());
}
