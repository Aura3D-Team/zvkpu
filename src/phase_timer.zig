//! CPU time per phase of a frame, for phases the app names in its own enum:
//!
//! ```zig
//! const Phase = enum { acquire, record, submit, present };
//! var timer: zvkpu.PhaseTimer(Phase) = .init(io);
//!
//! const scope = timer.begin(.record);
//! recordScene();
//! timer.end(scope);
//! // ... once a frame, after its last phase:
//! const frame = timer.endFrame();
//! metrics.add(.{ .ns = frame.ns, .phase_ns = &frame.phase_ns });
//! ```
//!
//! Phases are spans of one thread's frame, not a call tree: a phase measured twice in a frame adds up, and nested
//! scopes of one phase count twice. Time outside every phase shows in reports as "unscoped".

const std = @import("std");

/// One time per value of `Phase`, an enum of your own, summed over the frame.
pub fn PhaseTimer(comptime Phase: type) type {
    return struct {
        const Self = @This();

        pub const phase_count = std.enums.values(Phase).len;
        /// The names reports use, in the order of `Frame.phase_ns`.
        pub const phase_names: [phase_count][]const u8 = blk: {
            var names: [phase_count][]const u8 = undefined;
            for (std.enums.values(Phase), &names) |phase, *name| name.* = @tagName(phase);
            break :blk names;
        };

        io: std.Io,
        /// This frame's time per phase so far, indexed like `phase_names`.
        current: [phase_count]u64,
        last_frame_end: std.Io.Timestamp,

        /// An open phase. Give it to `end`.
        pub const Scope = struct { phase: Phase, start: std.Io.Timestamp };

        /// One finished frame.
        pub const Frame = struct {
            /// Since the end of the previous frame: more than the sum of the phases by the time outside them.
            ns: u64,
            phase_ns: [phase_count]u64,
        };

        pub fn init(io: std.Io) Self {
            return .{ .io = io, .current = @splat(0), .last_frame_end = now(io) };
        }

        /// Starts a phase. Give the result to `end`.
        pub fn begin(self: *const Self, phase: Phase) Scope {
            return .{ .phase = phase, .start = now(self.io) };
        }

        /// Adds the time since `begin` to the phase.
        pub fn end(self: *Self, scope: Scope) void {
            self.current[indexOf(scope.phase)] += elapsed(scope.start, now(self.io));
        }

        /// Closes the frame and starts the next one.
        pub fn endFrame(self: *Self) Frame {
            const frame_end = now(self.io);
            defer {
                self.current = @splat(0);
                self.last_frame_end = frame_end;
            }
            return .{ .ns = elapsed(self.last_frame_end, frame_end), .phase_ns = self.current };
        }

        fn indexOf(phase: Phase) usize {
            return std.mem.findScalar(Phase, std.enums.values(Phase), phase).?;
        }
    };
}

fn now(io: std.Io) std.Io.Timestamp {
    return std.Io.Clock.awake.now(io);
}

fn elapsed(from: std.Io.Timestamp, to: std.Io.Timestamp) u64 {
    return @intCast(@max(0, from.durationTo(to).nanoseconds));
}
