//! The instance, adapter, device and queue, and every call that may fail.
//!
//! WebGPU reports mistakes through callbacks. Here they become log lines, and `error.Rejected` from the call that made
//! them.
//!
//! The adapter must be able to present to the window, so the surface comes between the two steps:
//!
//! ```zig
//! var device: wgpu.Device = try .init(.{ .window = window });
//! defer device.deinit();
//! var surface: wgpu.Surface = try .init(&device, window);
//! defer surface.deinit();
//! try device.open(allocator, .{ .surface = surface.handle });
//! ```

const Device = @This();

const std = @import("std");
const core = @import("core.zig");
const c = core.c;
const NativeWindow = @import("../surface.zig").NativeWindow;

const log = std.log.scoped(.zvkpu_wgpu);

instance: c.WGPUInstance,
/// Null until `open`, like the two below.
adapter: c.WGPUAdapter,
handle: c.WGPUDevice,
queue: c.WGPUQueue,
/// The driver took the device away. Set from any thread.
is_lost: std.atomic.Value(bool),

pub const InstanceOptions = struct {
    /// The APIs it may run on.
    backends: c.WGPUInstanceBackend = c.WGPUInstanceBackend_Primary,
    /// The window there will be a surface for: some drivers want its display now.
    window: ?NativeWindow = null,
};

pub const Options = struct {
    label: []const u8 = "zvkpu",
    /// The adapter must be able to present to it.
    surface: c.WGPUSurface = null,
    /// The integrated GPU rather than the discrete one.
    low_power: bool = false,
    /// `open` fails without them. Those in `optional_features` are enabled wherever the GPU has them.
    required_features: []const c.WGPUFeatureName = &.{},
};

pub const optional_features = [_]c.WGPUFeatureName{
    c.WGPUFeatureName_TextureCompressionBC,
    c.WGPUFeatureName_TextureCompressionASTC,
    c.WGPUFeatureName_TimestampQuery,
    c.WGPUFeatureName_IndirectFirstInstance,
    c.WGPUFeatureName_RG11B10UfloatRenderable,
    c.WGPUFeatureName_BGRA8UnormStorage,
    c.WGPUFeatureName_Float32Filterable,
    c.WGPUFeatureName_Float32Blendable,
};

/// Makes the instance. The caller calls `deinit`, also when `open` fails.
pub fn init(options: InstanceOptions) error{NoAdapter}!Device {
    c.wgpuSetLogCallback(onLog, null);
    c.wgpuSetLogLevel(c.WGPULogLevel_Warn);
    const extras: c.WGPUInstanceExtras = .{
        .chain = .{ .sType = c.WGPUSType_InstanceExtras },
        .backends = options.backends,
        .displayHandle = if (options.window) |window| displayOf(window) else .{},
    };
    return .{
        .instance = c.wgpuCreateInstance(&.{ .nextInChain = @constCast(&extras.chain) }) orelse return error.NoAdapter,
        .adapter = null,
        .handle = null,
        .queue = null,
        .is_lost = .init(false),
    };
}

/// Opens a device with all that its GPU can do. Do not move `self` from here on: callbacks point to it.
pub fn open(self: *Device, allocator: std.mem.Allocator, options: Options) error{ OutOfMemory, NoAdapter }!void {
    // Both requests answer before they return.
    _ = c.wgpuInstanceRequestAdapter(self.instance, &.{
        .powerPreference = if (options.low_power)
            c.WGPUPowerPreference_LowPower
        else
            c.WGPUPowerPreference_HighPerformance,
        .compatibleSurface = options.surface,
    }, .{ .mode = c.WGPUCallbackMode_AllowSpontaneous, .callback = onAdapter, .userdata1 = self });
    if (self.adapter == null) return error.NoAdapter;

    // The defaults are what the weakest GPU has: ask for all of this one.
    var limits: c.WGPULimits = .{};
    _ = c.wgpuAdapterGetLimits(self.adapter, &limits);
    var features: std.ArrayList(c.WGPUFeatureName) = .empty;
    defer features.deinit(allocator);
    try features.appendSlice(allocator, options.required_features);
    for (optional_features) |feature| {
        if (c.wgpuAdapterHasFeature(self.adapter, feature) != 0) try features.append(allocator, feature);
    }
    _ = c.wgpuAdapterRequestDevice(self.adapter, &.{
        .label = core.text(options.label),
        .requiredFeatureCount = features.items.len,
        .requiredFeatures = features.items.ptr,
        .requiredLimits = &limits,
        .deviceLostCallbackInfo = .{
            .mode = c.WGPUCallbackMode_AllowSpontaneous,
            .callback = onDeviceLost,
            .userdata1 = self,
        },
        .uncapturedErrorCallbackInfo = .{ .callback = onError },
    }, .{ .mode = c.WGPUCallbackMode_AllowSpontaneous, .callback = onDevice, .userdata1 = self });
    if (self.handle == null) return error.NoAdapter;
    self.queue = c.wgpuDeviceGetQueue(self.handle);
}

/// The GPU must be idle, and all that was made from the device released.
pub fn deinit(self: *Device) void {
    core.release(self.queue);
    core.release(self.handle);
    core.release(self.adapter);
    core.release(self.instance);
    self.* = undefined;
}

pub fn has(self: *const Device, feature: c.WGPUFeatureName) bool {
    return c.wgpuDeviceHasFeature(self.handle, feature) != 0;
}

/// `wgpuDeviceCreate<kind>`: `device.create("Sampler", &.{ ... })`. The caller releases the result.
pub fn create(
    self: *const Device,
    comptime kind: []const u8,
    descriptor: *const @field(c, "WGPU" ++ kind ++ "Descriptor"),
) core.Error!@field(c, "WGPU" ++ kind) {
    self.pushErrors();
    const object = @field(c, "wgpuDeviceCreate" ++ kind)(self.handle, descriptor);
    errdefer core.release(object);
    try self.popErrors();
    return object;
}

/// The caller releases it.
pub fn createShader(self: *const Device, wgsl: []const u8) core.Error!c.WGPUShaderModule {
    const source: c.WGPUShaderSourceWGSL = .{
        .chain = .{ .sType = c.WGPUSType_ShaderSourceWGSL },
        .code = core.text(wgsl),
    };
    return self.create("ShaderModule", &.{ .nextInChain = @constCast(&source.chain) });
}

/// Catches what goes wrong on this thread until `popErrors`.
pub fn pushErrors(self: *const Device) void {
    c.wgpuDevicePushErrorScope(self.handle, c.WGPUErrorFilter_OutOfMemory);
    c.wgpuDevicePushErrorScope(self.handle, c.WGPUErrorFilter_Validation);
}

pub fn popErrors(self: *const Device) core.Error!void {
    var answer: Answer = .{};
    for (0..2) |_| _ = c.wgpuDevicePopErrorScope(self.handle, .{
        .mode = c.WGPUCallbackMode_AllowSpontaneous,
        .callback = onScope,
        .userdata1 = &answer,
    });
    while (answer.pending > 0) _ = c.wgpuDevicePoll(self.handle, 0, null);
    if (answer.failure) |failure| return failure;
}

pub const max_encoders = 64;

/// Finishes the encoders and runs them in this order. The caller still releases them. Returns the ticket for `wait`.
pub fn submit(
    self: *const Device,
    encoders: []const c.WGPUCommandEncoder,
) (core.Error || error{ DeviceLost, TooManyEncoders })!u64 {
    var commands: [max_encoders]c.WGPUCommandBuffer = undefined;
    if (encoders.len > commands.len) return error.TooManyEncoders;
    self.pushErrors();
    for (encoders, commands[0..encoders.len]) |encoder, *command| command.* = c.wgpuCommandEncoderFinish(encoder, &.{});
    defer for (commands[0..encoders.len]) |command| core.release(command);
    // Submitting a rejected command buffer ends the program.
    try self.popErrors();
    self.pushErrors();
    const ticket = c.wgpuQueueSubmitForIndex(self.queue, encoders.len, &commands);
    try self.popErrors();
    if (self.is_lost.load(.acquire)) return error.DeviceLost;
    return ticket;
}

/// Waits until the GPU finished the submission with this ticket.
pub fn wait(self: *const Device, ticket: u64) error{DeviceLost}!void {
    _ = c.wgpuDevicePoll(self.handle, 1, &ticket);
    if (self.is_lost.load(.acquire)) return error.DeviceLost;
}

/// Waits for the GPU, then shows the first `size` bytes of a `MapRead` buffer. Undo it with `wgpuBufferUnmap`.
pub fn map(self: *const Device, buffer: c.WGPUBuffer, size: usize) error{DeviceLost}![]const u8 {
    var status: ?c.WGPUMapAsyncStatus = null;
    _ = c.wgpuBufferMapAsync(buffer, c.WGPUMapMode_Read, 0, size, .{
        .mode = c.WGPUCallbackMode_AllowSpontaneous,
        .callback = onMapped,
        .userdata1 = &status,
    });
    while (status == null) _ = c.wgpuDevicePoll(self.handle, 1, null);
    if (status != c.WGPUMapAsyncStatus_Success) return error.DeviceLost;
    const bytes: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(buffer, 0, size));
    return bytes[0..size];
}

fn displayOf(window: NativeWindow) c.WGPUNativeDisplayHandle {
    return switch (window) {
        .wayland => |w| .{
            .type = c.WGPUNativeDisplayHandleType_Wayland,
            .data = .{ .wayland = .{ .display = w.display } },
        },
        .xlib => |w| .{ .type = c.WGPUNativeDisplayHandleType_Xlib, .data = .{ .xlib = .{ .display = w.display } } },
        else => .{},
    };
}

// Callbacks

const Answer = struct { pending: u32 = 2, failure: ?core.Error = null };

fn onScope(
    _: c.WGPUPopErrorScopeStatus,
    kind: c.WGPUErrorType,
    message: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const answer: *Answer = @ptrCast(@alignCast(userdata));
    answer.pending -= 1;
    if (kind == c.WGPUErrorType_NoError) return;
    log.err("{s}", .{core.slice(message)});
    answer.failure = if (kind == c.WGPUErrorType_OutOfMemory) error.OutOfMemory else error.Rejected;
}

fn onAdapter(
    _: c.WGPURequestAdapterStatus,
    adapter: c.WGPUAdapter,
    message: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const self: *Device = @ptrCast(@alignCast(userdata));
    self.adapter = adapter;
    if (adapter == null) log.warn("no adapter: {s}", .{core.slice(message)});
}

fn onDevice(
    _: c.WGPURequestDeviceStatus,
    device: c.WGPUDevice,
    message: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const self: *Device = @ptrCast(@alignCast(userdata));
    self.handle = device;
    if (device == null) log.warn("no device: {s}", .{core.slice(message)});
}

fn onDeviceLost(
    _: [*c]const c.WGPUDevice,
    reason: c.WGPUDeviceLostReason,
    message: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    // Also called when the device is released, or was never made.
    if (reason != c.WGPUDeviceLostReason_Unknown) return;
    const self: *Device = @ptrCast(@alignCast(userdata));
    self.is_lost.store(true, .release);
    log.err("device lost: {s}", .{core.slice(message)});
}

fn onMapped(
    status: c.WGPUMapAsyncStatus,
    _: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const result: *?c.WGPUMapAsyncStatus = @ptrCast(@alignCast(userdata));
    result.* = status;
}

fn onError(
    _: [*c]const c.WGPUDevice,
    _: c.WGPUErrorType,
    message: c.WGPUStringView,
    _: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    log.err("{s}", .{core.slice(message)});
}

fn onLog(level: c.WGPULogLevel, message: c.WGPUStringView, _: ?*anyopaque) callconv(.c) void {
    const line = core.slice(message);
    if (level == c.WGPULogLevel_Error) log.err("{s}", .{line}) else log.warn("{s}", .{line});
}
