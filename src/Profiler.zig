//! GPU time per named scope, measured with timestamp queries.
//!
//! Design
//! - One timestamp `VkQueryPool` per frame in flight. `begin(cmd, "shadows")` and `end` each write one timestamp with
//!   `vkCmdWriteTimestamp2`.
//! - Read results some frames later, without the WAIT flag. The profiler must never stall the GPU it measures.
//! - Reset from the CPU with `vkResetQueryPool` (host query reset, core 1.2).
//! - Scopes nest. Store the depth, so a UI can draw a flame graph.
//! - Return plain data. Drawing it is someone else's job.
//!
//! Watch out
//! - Multiply ticks by `timestampPeriod` to get nanoseconds.
//! - Mask with the queue family's `timestampValidBits`. Zero means that queue has no timestamps.
//! - Scopes overlap on the GPU. Their sum can be larger than the frame, and that is not a bug.
//! - On tile-based mobile GPUs, timestamps inside a render pass mean little. Measure whole passes.
//!
//! Optional: VK_KHR_calibrated_timestamps lines GPU time up with CPU time, so both fit on one timeline.
//!
//! Tools
//! - std: `std.Io.Timestamp` for CPU time (`std.time.Timer` no longer exists in 0.17).
//! - ztracy (MIT, Zig 0.17): CPU zones in the Tracy viewer. Better in the app framework than as a zvkpu dependency.
//!   https://github.com/zig-gamedev/ztracy
//!
//! Links
//! - Queries: https://docs.vulkan.org/spec/latest/chapters/queries.html
//! - Khronos sample: https://github.com/KhronosGroup/Vulkan-Samples/tree/main/samples/api/timestamp_queries
//! - Calibrated timestamps: https://docs.vulkan.org/refpages/latest/refpages/source/VK_KHR_calibrated_timestamps.html
//! - Tracy, a profiler with a Vulkan integration to learn from: https://github.com/wolfpld/tracy
