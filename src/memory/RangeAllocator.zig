//! Hands out pieces of a range of numbers, in constant time. `Heap` uses one per block of GPU memory.
//!
//! It never touches the memory it manages: the bookkeeping lives in normal memory, because the CPU cannot write headers
//! into GPU memory. It follows OffsetAllocator by Sebastian Aaltonen (MIT): https://github.com/sebbbi/OffsetAllocator
//!
//! How it works
//! - Free ranges are sorted into 256 bins by size. Bin sizes grow like a small float with 3 mantissa bits, so a range
//!   is at most 12.5% larger than its bin says.
//! - Two levels of bit masks say which bins have something. Two bit scans find the smallest bin that surely fits.
//! - Each range knows its neighbors, so `free` joins it with the free ones next to it.
//!
//! It counts in units. The owner decides how many bytes a unit has, and that is also the alignment.

const RangeAllocator = @This();

const std = @import("std");

const none = std.math.maxInt(u32);
const mantissa_bits = 3;
const leaves_per_top = 1 << mantissa_bits;

nodes: std.ArrayList(Node),
/// The first unused entry of `nodes`, linked through `bin_next`.
unused_node: u32,
/// The first free range of each bin.
bins: [32 * leaves_per_top]u32,
/// Bit `i` is set when `used_leaves[i]` is not zero.
used_tops: u32,
used_leaves: [32]u8,
free_units: u32,

/// A piece that was handed out. Give it back to `free` unchanged.
pub const Range = struct {
    /// In units.
    offset: u32,
    node: u32,
};

const Node = struct {
    offset: u32,
    size: u32,
    bin_previous: u32 = none,
    bin_next: u32 = none,
    /// The ranges right before and after this one, free or not.
    neighbor_previous: u32 = none,
    neighbor_next: u32 = none,
    is_allocated: bool = false,
};

/// Starts with everything free. The caller calls `deinit` with the same allocator.
pub fn init(allocator: std.mem.Allocator, units: u32) std.mem.Allocator.Error!RangeAllocator {
    var self: RangeAllocator = .{
        .nodes = .empty,
        .unused_node = none,
        .bins = @splat(none),
        .used_tops = 0,
        .used_leaves = @splat(0),
        .free_units = 0,
    };
    try self.nodes.ensureUnusedCapacity(allocator, 1);
    _ = self.insertFree(0, units);
    return self;
}

pub fn deinit(self: *RangeAllocator, allocator: std.mem.Allocator) void {
    self.nodes.deinit(allocator);
    self.* = undefined;
}

/// Finds room for `units`, which must not be 0. Null when there is none.
pub fn allocate(self: *RangeAllocator, allocator: std.mem.Allocator, units: u32) std.mem.Allocator.Error!?Range {
    std.debug.assert(units > 0);
    // Splitting needs one more node. Get it first, so that a failure changes nothing.
    if (self.unused_node == none) try self.nodes.ensureUnusedCapacity(allocator, 1);

    const bin = self.findBin(binRoundUp(units)) orelse return null;
    const index = self.bins[bin];
    self.removeFree(index);

    const node = &self.nodes.items[index];
    node.is_allocated = true;
    const offset = node.offset;
    const rest = node.size - units;
    const next = node.neighbor_next;
    node.size = units;

    if (rest > 0) {
        const rest_index = self.insertFree(offset + units, rest);
        self.linkNeighbors(index, rest_index);
        self.linkNeighbors(rest_index, next);
    }
    return .{ .offset = offset, .node = index };
}

pub fn free(self: *RangeAllocator, range: Range) void {
    const node = self.nodes.items[range.node];
    std.debug.assert(node.is_allocated and node.offset == range.offset);

    var offset = node.offset;
    var size = node.size;
    var previous = node.neighbor_previous;
    var next = node.neighbor_next;

    if (previous != none and !self.nodes.items[previous].is_allocated) {
        const joined = self.nodes.items[previous];
        offset = joined.offset;
        size += joined.size;
        self.removeFree(previous);
        self.releaseNode(previous);
        previous = joined.neighbor_previous;
    }
    if (next != none and !self.nodes.items[next].is_allocated) {
        const joined = self.nodes.items[next];
        size += joined.size;
        self.removeFree(next);
        self.releaseNode(next);
        next = joined.neighbor_next;
    }
    self.releaseNode(range.node);

    const index = self.insertFree(offset, size);
    self.linkNeighbors(previous, index);
    self.linkNeighbors(index, next);
}

/// Puts a free range into its bin. A node must be available: an unused one, or capacity in the list.
fn insertFree(self: *RangeAllocator, offset: u32, size: u32) u32 {
    const bin = binRoundDown(size);
    const head = self.bins[bin];

    const index = self.takeNode();
    self.nodes.items[index] = .{ .offset = offset, .size = size, .bin_next = head };
    if (head != none) self.nodes.items[head].bin_previous = index;

    self.bins[bin] = index;
    self.used_leaves[bin / leaves_per_top] |= leafBit(bin);
    self.used_tops |= topBit(bin);
    self.free_units += size;
    return index;
}

/// Takes a free range out of its bin. Its node and neighbors stay as they are.
fn removeFree(self: *RangeAllocator, index: u32) void {
    const node = &self.nodes.items[index];
    if (node.bin_next != none) self.nodes.items[node.bin_next].bin_previous = node.bin_previous;
    if (node.bin_previous != none) {
        self.nodes.items[node.bin_previous].bin_next = node.bin_next;
    } else {
        const bin = binRoundDown(node.size);
        self.bins[bin] = node.bin_next;
        if (node.bin_next == none) {
            const top = bin / leaves_per_top;
            self.used_leaves[top] &= ~leafBit(bin);
            if (self.used_leaves[top] == 0) self.used_tops &= ~topBit(bin);
        }
    }
    node.bin_next = none;
    node.bin_previous = none;
    self.free_units -= node.size;
}

/// The smallest bin with something in it, starting at `minimum`.
fn findBin(self: *const RangeAllocator, minimum: u32) ?u32 {
    const top = minimum / leaves_per_top;
    const leaf_mask = @as(u32, std.math.maxInt(u32)) << @intCast(minimum % leaves_per_top);
    const leaves = self.used_leaves[top] & leaf_mask;
    if (leaves != 0) return top * leaves_per_top + @ctz(leaves);

    if (top + 1 >= 32) return null;
    const tops = self.used_tops & (@as(u32, std.math.maxInt(u32)) << @intCast(top + 1));
    if (tops == 0) return null;
    const next_top: u32 = @ctz(tops);
    return next_top * leaves_per_top + @ctz(self.used_leaves[next_top]);
}

fn linkNeighbors(self: *RangeAllocator, left: u32, right: u32) void {
    if (left != none) self.nodes.items[left].neighbor_next = right;
    if (right != none) self.nodes.items[right].neighbor_previous = left;
}

fn takeNode(self: *RangeAllocator) u32 {
    if (self.unused_node != none) {
        const index = self.unused_node;
        self.unused_node = self.nodes.items[index].bin_next;
        return index;
    }
    self.nodes.addOneAssumeCapacity().* = undefined;
    return @intCast(self.nodes.items.len - 1);
}

fn releaseNode(self: *RangeAllocator, index: u32) void {
    // Not allocated, so freeing the same range twice trips the assert in `free`.
    self.nodes.items[index] = .{ .offset = none, .size = 0, .bin_next = self.unused_node };
    self.unused_node = index;
}

/// The bin whose ranges are all at least `size`. For searching.
fn binRoundUp(size: u32) u32 {
    const bin = binRoundDown(size);
    return if (binSize(bin) < size) bin + 1 else bin;
}

/// The bin that `size` belongs to. For storing.
fn binRoundDown(size: u32) u32 {
    if (size < leaves_per_top) return size;
    const highest_bit: u32 = 31 - @clz(size);
    const shift: u5 = @intCast(highest_bit - mantissa_bits);
    return (@as(u32, shift) + 1) * leaves_per_top + ((size >> shift) & (leaves_per_top - 1));
}

/// The smallest size in a bin.
fn binSize(bin: u32) u32 {
    const exponent = bin / leaves_per_top;
    const mantissa = bin % leaves_per_top;
    if (exponent == 0) return mantissa;
    return (mantissa | leaves_per_top) << @intCast(exponent - 1);
}

fn topBit(bin: u32) u32 {
    return @as(u32, 1) << @intCast(bin / leaves_per_top);
}

fn leafBit(bin: u32) u8 {
    return @as(u8, 1) << @intCast(bin % leaves_per_top);
}
