//! Runs calls on shared state one at a time, from any thread, with atomics only.
//!
//! A caller leaves its call on a lock-free list. The caller that finds no call running takes the turn and runs every
//! call waiting, its own included. The others sleep until their own call is done. Nobody waits for a lock, and a turn
//! nobody else wants costs a few atomic operations.
//!
//! For state that only one thread at a time may touch, like a `VkQueue`. Keep calls short, and never call the same
//! `Serial` from inside a call: it would wait for itself.

const Serial = @This();

const std = @import("std");

/// Calls waiting for a turn, the latest first.
pending: std.atomic.Value(?*Call) = .init(null),
/// Whether some thread is running calls.
is_busy: std.atomic.Value(bool) = .init(false),

const Call = struct {
    run: *const fn (*Call) void,
    next: ?*Call,
    done: std.Io.Event,
};

/// Runs `function` with `args` once no other call runs, maybe on another thread, and returns its result.
pub fn call(
    self: *Serial,
    io: std.Io,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) @typeInfo(@TypeOf(function)).@"fn".return_type.? {
    const Frame = struct {
        base: Call,
        args: @TypeOf(args),
        result: @typeInfo(@TypeOf(function)).@"fn".return_type.?,

        fn run(base: *Call) void {
            const frame: *@This() = @fieldParentPtr("base", base);
            frame.result = @call(.auto, function, frame.args);
        }
    };
    var frame: Frame = .{
        .base = .{ .run = Frame.run, .next = null, .done = .unset },
        .args = args,
        .result = undefined,
    };

    var head = self.pending.load(.monotonic);
    while (true) {
        frame.base.next = head;
        head = self.pending.cmpxchgWeak(head, &frame.base, .seq_cst, .monotonic) orelse break;
    }
    self.runPending(io);
    frame.base.done.waitUncancelable(io);
    return frame.result;
}

/// Takes the turn if it is free and runs calls until none are left.
fn runPending(self: *Serial, io: std.Io) void {
    // The thread that gives the turn back looks once more: a call left meanwhile found the turn taken.
    while (self.pending.load(.seq_cst) != null and !self.is_busy.swap(true, .seq_cst)) {
        while (self.pending.swap(null, .acquire)) |latest| {
            var oldest: ?*Call = null;
            var next: ?*Call = latest;
            while (next) |item| {
                next = item.next;
                item.next = oldest;
                oldest = item;
            }
            while (oldest) |item| {
                // Its caller may return as soon as it is done.
                oldest = item.next;
                item.run(item);
                item.done.set(io);
            }
        }
        self.is_busy.store(false, .seq_cst);
    }
}
