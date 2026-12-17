//! Submits work and waits for it. One timeline semaphore per queue is the only clock the CPU needs.
//!
//! Holds: `vk.QueueProxy`, family index, a timeline semaphore, and the last submitted value.
//!
//! Design
//! - `submit` returns the timeline value that will be reached when the work finishes. "Is this frame done?" becomes
//!   one integer comparison, and deferred deletion becomes "free this when the timeline passes N".
//! - Submit with `vkQueueSubmit2`. Each wait and signal names its own pipeline stage.
//! - Wait on the CPU with `vkWaitSemaphores`, poll with `vkGetSemaphoreCounterValue`.
//! - Binary semaphores exist only for the swapchain: acquire and present do not accept timeline ones.
//!
//! Watch out
//! - A `VkQueue` is externally synchronized: two threads may not submit to it at once. Use a mutex here, or
//!   VK_KHR_internally_synchronized_queues when the device has it.
//! - Batch. One submit with several command buffers costs much less than several submits.
//! - Wait with a timeout and log when it expires. An infinite wait hides a GPU hang.
//!
//! In Aura3D (C++ 0.13)
//! - `engine/include/aura/Renderer/Vulkan/VkAura/VkQueueManager/` picks the family; `VkTimelineQueue/` is the clock.
//!   Since 0.13 one timeline semaphore covers frames, uploads and deferred deletion: exactly the design above.
//! - Lesson from 0.13: `updateBuffer()` used to wait for the queue to go idle before writing. Ordering by submission
//!   (record the copy in the next batch, with barriers) gives the same guarantee without the CPU waiting. Reach for a
//!   CPU wait only for readback.
//!
//! Tools
//! - std: `std.Io.Mutex` for the submit lock (`std.Thread.Mutex` no longer exists in 0.17), `std.atomic.Value(u64)` for the
//!   last submitted value.
//!
//! Links
//! - Submission: https://docs.vulkan.org/spec/latest/chapters/cmdbuffers.html
//! - Timeline semaphores: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_timeline_semaphore.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/extensions/timeline_semaphore
//! - Internally synchronized queues: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_internally_synchronized_queues.html

const Queue = @This();

const std = @import("std");
const vk = @import("vulkan");
const Device = @import("Device.zig");
const sync = @import("sync.zig");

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
mutex: std.Io.Mutex,
/// The value the latest submission signals. Written under the mutex, read from anywhere.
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

/// Wraps one of `device.queues`. Create one `Queue` per Vulkan queue and do not copy it: it holds the lock. The device
/// must outlive it. The caller calls `deinit`.
pub fn init(io: std.Io, device: *const Device, source: Device.FamilyQueue) vk.DeviceWrapper.CreateSemaphoreError!Queue {
    const vkd = device.proxy();
    return .{
        .queue = .init(source.handle, device.wrapper),
        .device = vkd,
        .family = source.family,
        .timeline = try sync.createTimeline(vkd, 0),
        .io = io,
        .mutex = .init,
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

    var commands: [max_commands]vk.CommandBufferSubmitInfo = undefined;
    for (submission.commands, commands[0..submission.commands.len]) |command, *info|
        info.* = .{ .command_buffer = command, .device_mask = 0 };

    var waits: [max_semaphores]vk.SemaphoreSubmitInfo = undefined;
    for (submission.wait_for, waits[0..submission.wait_for.len]) |use, *info| info.* = semaphoreInfo(use);

    var signals: [max_semaphores]vk.SemaphoreSubmitInfo = undefined;
    for (submission.signal, signals[1..][0..submission.signal.len]) |use, *info| info.* = semaphoreInfo(use);

    // The value is chosen under the lock, because timeline values must grow in submission order.
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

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

/// Presents, under the same lock as `submit`. Returns `.success` or `.suboptimal_khr`.
pub fn present(self: *Queue, info: *const vk.PresentInfoKHR) vk.DeviceWrapper.QueuePresentKHRError!vk.Result {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.queue.presentKHR(info);
}

/// Waits until the queue has nothing left to do, presents included, which the timeline does not count. Other threads
/// cannot submit meanwhile.
pub fn drain(self: *Queue) vk.DeviceWrapper.QueueWaitIdleError!void {
    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);
    return self.queue.waitIdle();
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
