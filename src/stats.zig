//! Distributions over a run of samples, such as frame times. A mean alone cannot tell a flat 4 ms run from one that
//! averages 4 ms with a 40 ms hitch every second, so a `Summary` also has the median, p95, p99 and spread.
//!
//! Pure functions and plain data: nothing here allocates. `summarize` sorts into scratch memory the caller gives.

const std = @import("std");

/// One metric's distribution. `stddev` is the population standard deviation (divided by N): the samples are the whole
/// run, not a draw from a larger one.
pub const Summary = struct {
    count: usize = 0,
    min: f64 = 0,
    max: f64 = 0,
    mean: f64 = 0,
    /// The 50th percentile, interpolated for even counts.
    median: f64 = 0,
    stddev: f64 = 0,
    p95: f64 = 0,
    p99: f64 = 0,
    /// Median absolute deviation: median(|x - median|). Small next to a large `stddev` means a smooth run with
    /// hitches. Zero from `summarizeSorted`, which cannot compute it in one pass.
    mad: f64 = 0,
};

/// Summarizes `samples`, which need not be sorted. `scratch` must be as long as `samples`; it is overwritten.
pub fn summarize(samples: []const f64, scratch: []f64) Summary {
    std.debug.assert(scratch.len >= samples.len);
    const sorted = scratch[0..samples.len];
    @memcpy(sorted, samples);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    var summary = summarizeSorted(sorted);

    // The deviations are sorted in the same memory: the summary no longer needs the samples.
    for (sorted) |*sample| sample.* = @abs(sample.* - summary.median);
    std.mem.sort(f64, sorted, {}, std.sort.asc(f64));
    summary.mad = percentile(sorted, 0.5);
    return summary;
}

/// Summarizes samples sorted in ascending order. Leaves `mad` at zero.
pub fn summarizeSorted(sorted: []const f64) Summary {
    if (sorted.len == 0) return .{};
    const n: f64 = @floatFromInt(sorted.len);

    var sum: f64 = 0;
    for (sorted) |sample| sum += sample;
    const mean = sum / n;

    // Two passes, not the sum-of-squares shortcut: with frame times' large mean and small spread, E[x^2] - E[x]^2
    // cancels its own digits away and can even go negative.
    var squared_error: f64 = 0;
    for (sorted) |sample| squared_error += (sample - mean) * (sample - mean);

    return .{
        .count = sorted.len,
        .min = sorted[0],
        .max = sorted[sorted.len - 1],
        .mean = mean,
        .median = percentile(sorted, 0.5),
        .stddev = @sqrt(squared_error / n),
        .p95 = percentile(sorted, 0.95),
        .p99 = percentile(sorted, 0.99),
    };
}

/// The `fraction` quantile of ascending `sorted`, interpolated between the two samples around it. `fraction` is
/// clamped to [0, 1]; 0.5 is the median.
pub fn percentile(sorted: []const f64, fraction: f64) f64 {
    if (sorted.len == 0) return 0;
    const rank = std.math.clamp(fraction, 0, 1) * @as(f64, @floatFromInt(sorted.len - 1));
    const lower: usize = @intFromFloat(rank);
    const upper = @min(lower + 1, sorted.len - 1);
    const weight = rank - @as(f64, @floatFromInt(lower));
    return sorted[lower] * (1 - weight) + sorted[upper] * weight;
}

/// The fraction of `samples` strictly above `threshold`: how often a run went over budget, with no distribution
/// assumed. Compare with `normalExceedance`: when they disagree, the samples are not normal, as frame times rarely are.
pub fn exceedance(samples: []const f64, threshold: f64) f64 {
    if (samples.len == 0) return 0;
    var over: usize = 0;
    for (samples) |sample| {
        if (sample > threshold) over += 1;
    }
    return @as(f64, @floatFromInt(over)) / @as(f64, @floatFromInt(samples.len));
}

/// P(X > threshold) for a normal distribution with the mean and deviation of `summary`. It puts a number on a budget
/// the run never crossed, but only as an order of magnitude: frame times have a longer right tail than a normal one.
pub fn normalExceedance(summary: Summary, threshold: f64) f64 {
    if (summary.count == 0) return 0;
    if (summary.stddev <= 0) return if (summary.mean > threshold) 1 else 0;
    const z = (threshold - summary.mean) / summary.stddev;
    return 0.5 * erfc(z / std.math.sqrt2);
}

/// The complementary error function, with a relative error under 1.2e-7 everywhere, so far tails keep their digits
/// where 1 - erf(x) would cancel to zero. Chebyshev fit from Numerical Recipes, 6.2.
pub fn erfc(x: f64) f64 {
    const z = @abs(x);
    const t = 1 / (1 + 0.5 * z);
    const poly = -z * z - 1.26551223 + t * (1.00002368 + t * (0.37409196 + t * (0.09678418 +
        t * (-0.18628806 + t * (0.27886807 + t * (-1.13520398 + t * (1.48851587 +
            t * (-0.82215223 + t * 0.17087277))))))));
    const result = t * @exp(poly);
    return if (x >= 0) result else 2 - result;
}

/// The least-squares slope of a series against its index, kept in four sums, so the samples need not be. Fed live
/// bytes once a frame, it answers "does this leak?" in bytes per frame.
pub const Trend = struct {
    count: u64 = 0,
    sum_x: f64 = 0,
    sum_y: f64 = 0,
    sum_xy: f64 = 0,
    sum_xx: f64 = 0,

    /// Appends `value` at the next index.
    pub fn add(self: *Trend, value: f64) void {
        const x: f64 = @floatFromInt(self.count);
        self.sum_x += x;
        self.sum_y += value;
        self.sum_xy += x * value;
        self.sum_xx += x * x;
        self.count += 1;
    }

    /// In units of the values per sample. Zero for fewer than two samples.
    pub fn slope(self: Trend) f64 {
        if (self.count < 2) return 0;
        const n: f64 = @floatFromInt(self.count);
        const denominator = n * self.sum_xx - self.sum_x * self.sum_x;
        return if (denominator == 0) 0 else (n * self.sum_xy - self.sum_x * self.sum_y) / denominator;
    }
};

test "summary of a known run" {
    var scratch: [5]f64 = undefined;
    const summary = summarize(&.{ 5, 1, 4, 2, 3 }, &scratch);
    try std.testing.expectEqual(5, summary.count);
    try std.testing.expectEqual(1, summary.min);
    try std.testing.expectEqual(5, summary.max);
    try std.testing.expectEqual(3, summary.mean);
    try std.testing.expectEqual(3, summary.median);
    try std.testing.expectApproxEqAbs(@sqrt(2.0), summary.stddev, 1e-12);
    try std.testing.expectApproxEqAbs(4.8, summary.p95, 1e-12);
    try std.testing.expectEqual(1, summary.mad);
}

test "tails and trends" {
    try std.testing.expectApproxEqRel(0.15865525393, normalExceedance(.{ .count = 1, .mean = 0, .stddev = 1 }, 1), 1e-6);
    try std.testing.expectApproxEqRel(2.866515719e-7, erfc(5.0 / std.math.sqrt2) / 2, 1e-6);
    try std.testing.expectEqual(0.4, exceedance(&.{ 1, 2, 3, 4, 5 }, 3));

    var trend: Trend = .{};
    for (0..10) |i| trend.add(100 + 3 * @as(f64, @floatFromInt(i)));
    try std.testing.expectApproxEqAbs(3, trend.slope(), 1e-9);
}
