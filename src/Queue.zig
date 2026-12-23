//! Submits work and waits for it. One timeline semaphore per queue is the only clock the CPU needs.
//!
//! Holds `vk.QueueProxy`, the family index, a timeline semaphore and the last submitted value.
//!
//! - `submit` returns the timeline value reached when the work finishes. "Is this frame done?" is one comparison, and
//!   deferred deletion is "free this when the timeline passes N".
//! - Submission uses `vkQueueSubmit2`. Binary semaphores exist only for the swapchain.
//!
//! Watch out
//! - A `VkQueue` takes one thread at a time, so `submit`, `present` and `drain` take turns through `Serial`.
//! - Batch: one submit with several command buffers costs much less than several submits.
//! - Wait with a timeout and log when it expires. An infinite wait hides a GPU hang.

const Queue = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const sync = @import("sync.zig");
const Serial = @import("Serial.zig");

const log = std.log.scoped(.zvkpu_queue);

/// The most one `submit` can take.
const max_commands = 64;
const max_semaphores = 8;

/// How long `wait` stays silent before it logs that the GPU may hang.
const patience_ns = 5 * std.time.ns_per_s;

queue: vk.QueueProxy,
device: vk.DeviceProxy,
family: u32,
/// Counts finished submissions. Other queues may wait on it: see `reached`.
timeline: vk.Semaphore,
io: std.Io,
/// Vulkan allows one thread at a time in a `VkQueue`.
serial: Serial,
/// The value the latest submission signals. Written in a turn of `serial`, read from anywhere.
submitted: std.atomic.Value(u64),
/// The highest value known to be reached. Saves a driver call when the answer is already known.
completed: std.atomic.Value(u64),

/// A semaphore that a submission waits for or signals.
pub const SemaphoreUse = struct {
    semaphore: vk.Semaphore,
    /// For timeline semaphores only.
    value: u64 = 0,
    /// When waiting, the stages that must not start before it. When signaling, the stages that must finish first.
    stages: vk.PipelineStageFlags2 = .{ .all_commands = true },
};

/// Work for one `submit`, and the semaphores around it.
pub const Submission = struct {
    commands: []const vk.CommandBuffer = &.{},
    wait_for: []const SemaphoreUse = &.{},
    /// In addition to the queue's timeline, which is always signaled.
    signal: []const SemaphoreUse = &.{},
};

pub const SubmitError = error{
    /// More than 64 command buffers or 7 semaphores at once.
    SubmissionTooLarge,
} || vk.DeviceWrapper.QueueSubmit2Error;

pub const WaitError = vk.DeviceWrapper.WaitSemaphoresError;

/// Wraps one of `device.queues`. Create one `Queue` per Vulkan queue and do not copy it: copies would not take turns.
/// The device must outlive it. The caller calls `deinit`.
pub fn init(io: std.Io, device: *const Device, source: Device.FamilyQueue) vk.DeviceWrapper.CreateSemaphoreError!Queue {
    const vkd = device.proxy();
    return .{
        .queue = .init(source.handle, device.wrapper),
        .device = vkd,
        .family = source.family,
        .timeline = try sync.createTimeline(vkd, 0),
        .io = io,
        .serial = .{},
        .submitted = .init(0),
        .completed = .init(0),
    };
}

/// Waits for all submitted work, then destroys the timeline.
pub fn deinit(self: *Queue) void {
    self.waitIdle() catch |err| log.warn("the queue did not become idle: {t}", .{err});
    self.device.destroySemaphore(self.timeline, null);
    self.* = undefined;
}

/// Sends the work to the GPU and returns the timeline value it will reach. Give that value to `wait` or `isDone`, or
/// keep it next to a resource to know when it can be freed. Any thread may call it.
pub fn submit(self: *Queue, submission: Submission) SubmitError!u64 {
    if (submission.commands.len > max_commands or
        submission.wait_for.len > max_semaphores or
        submission.signal.len >= max_semaphores) return error.SubmissionTooLarge;
    return self.serial.call(self.io, submitInTurn, .{ self, submission });
}

/// Timeline values must grow in submission order, so the value is chosen in the turn.
fn submitInTurn(self: *Queue, submission: Submission) SubmitError!u64 {
    var commands: [max_commands]vk.CommandBufferSubmitInfo = undefined;
    for (submission.commands, commands[0..submission.commands.len]) |command, *info|
        info.* = .{ .command_buffer = command, .device_mask = 0 };

    var waits: [max_semaphores]vk.SemaphoreSubmitInfo = undefined;
    for (submission.wait_for, waits[0..submission.wait_for.len]) |use, *info| info.* = semaphoreInfo(use);

    var signals: [max_semaphores]vk.SemaphoreSubmitInfo = undefined;
    for (submission.signal, signals[1..][0..submission.signal.len]) |use, *info| info.* = semaphoreInfo(use);

    const value = self.submitted.load(.monotonic) + 1;
    signals[0] = semaphoreInfo(.{ .semaphore = self.timeline, .value = value });

    try self.queue.submit2(&.{.{
        .wait_semaphore_info_count = @intCast(submission.wait_for.len),
        .p_wait_semaphore_infos = &waits,
        .command_buffer_info_count = @intCast(submission.commands.len),
        .p_command_buffer_infos = &commands,
        .signal_semaphore_info_count = @intCast(submission.signal.len + 1),
        .p_signal_semaphore_infos = &signals,
    }}, .null);

    self.submitted.store(value, .release);
    return value;
}

/// Presents, taking turns with `submit`. Returns `.success` or `.suboptimal_khr`.
pub fn present(self: *Queue, info: *const vk.PresentInfoKHR) vk.DeviceWrapper.QueuePresentKHRError!vk.Result {
    return self.serial.call(self.io, vk.QueueProxy.presentKHR, .{ self.queue, info });
}

/// Waits until the queue has nothing left to do, presents included, which the timeline does not count. Other threads
/// cannot submit meanwhile.
pub fn drain(self: *Queue) vk.DeviceWrapper.QueueWaitIdleError!void {
    return self.serial.call(self.io, vk.QueueProxy.waitIdle, .{self.queue});
}

/// Makes a submission on another queue wait until this one reaches `value`:
/// `compute.submit(.{ .wait_for = &.{graphics.reached(value, stages)} })`.
pub fn reached(self: *const Queue, value: u64, stages: vk.PipelineStageFlags2) SemaphoreUse {
    return .{ .semaphore = self.timeline, .value = value, .stages = stages };
}

/// Whether the GPU reached `value`. Never waits.
pub fn isDone(self: *Queue, value: u64) vk.DeviceWrapper.GetSemaphoreCounterValueError!bool {
    if (value <= self.completed.load(.acquire)) return true;
    const now = try self.device.getSemaphoreCounterValue(self.timeline);
    _ = self.completed.fetchMax(now, .release);
    return value <= now;
}

/// Blocks until the GPU reaches `value`. Logs a warning every few seconds meanwhile, so a hang does not go unnoticed. A
/// GPU that stopped for good ends the wait with `error.DeviceLost`.
pub fn wait(self: *Queue, value: u64) WaitError!void {
    var waited_s: u64 = 0;
    while (!try self.waitFor(value, patience_ns)) {
        waited_s += patience_ns / std.time.ns_per_s;
        log.warn("still waiting for value {d} after {d} s (last submitted: {d})", .{
            value, waited_s, self.lastSubmitted(),
        });
    }
}

/// Like `wait`, but gives up after `timeout_ns` and returns false.
pub fn waitFor(self: *Queue, value: u64, timeout_ns: u64) WaitError!bool {
    if (value <= self.completed.load(.acquire)) return true;
    const result = try self.device.waitSemaphores(&.{
        .semaphore_count = 1,
        .p_semaphores = @ptrCast(&self.timeline),
        .p_values = @ptrCast(&value),
    }, timeout_ns);
    if (result == .timeout) return false;
    _ = self.completed.fetchMax(value, .release);
    return true;
}

/// Waits for everything submitted so far. Work that other threads submit meanwhile is not included.
pub fn waitIdle(self: *Queue) WaitError!void {
    return self.wait(self.lastSubmitted());
}

/// The value of the latest submission, or 0 before the first one.
pub fn lastSubmitted(self: *const Queue) u64 {
    return self.submitted.load(.acquire);
}

fn semaphoreInfo(use: SemaphoreUse) vk.SemaphoreSubmitInfo {
    return .{ .semaphore = use.semaphore, .value = use.value, .stage_mask = use.stages, .device_index = 0 };
}
