//! The instance, adapter, device and queue, and every call that may fail.
//!
//! WebGPU reports mistakes through callbacks. Here they become log lines, and `error.Rejected` from the call that made
//! them: see `scoped`.
//!
//! In a browser nothing may wait. The page opens the device before `main` (`web.js`), and WebGPU says in the console what
//! it rejects, too late for an error here: a create that failed gives an object that does nothing.
//!
//! The adapter must be able to present to the window, so the surface comes between the two steps:
//!
//! ```zig
//! var device: wgpu.Device = try .init(io, .{ .window = window });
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
const Serial = @import("../Serial.zig");

const log = std.log.scoped(.zvkpu_wgpu);

instance: c.WGPUInstance,
/// Null until `open`, like the two below.
adapter: c.WGPUAdapter,
handle: c.WGPUDevice,
queue: c.WGPUQueue,
/// The driver took the device away. Set from any thread.
is_lost: std.atomic.Value(bool),
/// wgpu-native keeps one error scope stack per device, so scoped calls take turns.
serial: Serial,
/// The last ticket, where wgpu-native does not count them: on the web.
submitted: u64,
io: std.Io,

/// The APIs an instance may run on. A browser chooses itself.
pub const Backends = if (core.is_web) void else c.WGPUInstanceBackend;
pub const all_backends: Backends = if (core.is_web) {} else c.WGPUInstanceBackend_Primary;

/// What `init` takes for the instance.
pub const InstanceOptions = struct {
    backends: Backends = all_backends,
    /// The window there will be a surface for: some drivers want its display now.
    window: ?NativeWindow = null,
};

/// What `init` asks of the adapter and the device.
pub const Options = struct {
    label: []const u8 = "zvkpu",
    /// The adapter must be able to present to it.
    surface: c.WGPUSurface = null,
    /// The integrated GPU rather than the discrete one.
    low_power: bool = false,
    /// `open` fails without them. Those in `optional_features` are enabled wherever the GPU has them.
    required_features: []const c.WGPUFeatureName = &.{},
};

/// What zvkpu itself uses where it can.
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
pub fn init(io: std.Io, options: InstanceOptions) error{NoAdapter}!Device {
    return .{
        .instance = createInstance(options) orelse return error.NoAdapter,
        .adapter = null,
        .handle = null,
        .queue = null,
        .is_lost = .init(false),
        .serial = .{},
        .submitted = 0,
        .io = io,
    };
}

fn createInstance(options: InstanceOptions) c.WGPUInstance {
    if (core.is_web) return c.wgpuCreateInstance(null);
    c.wgpuSetLogCallback(onLog, null);
    c.wgpuSetLogLevel(c.WGPULogLevel_Warn);
    const extras: c.WGPUInstanceExtras = .{
        .chain = .{ .sType = c.WGPUSType_InstanceExtras },
        .backends = options.backends,
        .displayHandle = if (options.window) |window| displayOf(window) else .{},
    };
    return c.wgpuCreateInstance(&.{ .nextInChain = @constCast(&extras.chain) }); // only read
}

// `web.js`
extern fn zvkpu_web_device(instance: c.WGPUInstance) c.WGPUDevice;
extern fn zvkpu_web_is_lost() bool;

/// Opens a device with all that its GPU can do. Do not move `self` from here on: callbacks point to it. On the web the
/// page opened it already, with every feature the GPU has.
pub fn open(self: *Device, allocator: std.mem.Allocator, options: Options) error{ OutOfMemory, NoAdapter }!void {
    if (core.is_web) {
        self.handle = zvkpu_web_device(self.instance) orelse return error.NoAdapter;
        self.queue = c.wgpuDeviceGetQueue(self.handle);
        for (options.required_features) |feature| if (!self.has(feature)) return error.NoAdapter;
        return;
    }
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

/// Whether the device was made with `feature`: a required one, or one of `optional_features` that the GPU has.
pub fn has(self: *const Device, feature: c.WGPUFeatureName) bool {
    return c.wgpuDeviceHasFeature(self.handle, feature) != 0;
}

/// `wgpuDeviceCreate<kind>`: `device.create("Sampler", &.{ ... })`. The caller releases the result.
pub fn create(
    self: *Device,
    comptime kind: []const u8,
    descriptor: *const @field(c, "WGPU" ++ kind ++ "Descriptor"),
) core.Error!@field(c, "WGPU" ++ kind) {
    return self.scoped(@field(c, "wgpuDeviceCreate" ++ kind), .{ self.handle, descriptor });
}

/// The caller releases it.
pub fn createShader(self: *Device, wgsl: []const u8) core.Error!c.WGPUShaderModule {
    const source: c.WGPUShaderSourceWGSL = .{
        .chain = .{ .sType = c.WGPUSType_ShaderSourceWGSL },
        .code = core.text(wgsl),
    };
    return self.create("ShaderModule", &.{ .nextInChain = @constCast(&source.chain) }); // only read
}

/// Runs `function` and returns `error.Rejected` or `error.OutOfMemory` when WebGPU reported a mistake meanwhile, after
/// releasing what it made. A scope catches the mistakes of every thread, so scoped calls take turns: keep them short.
pub fn scoped(
    self: *Device,
    comptime function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) core.Error!@typeInfo(@TypeOf(function)).@"fn".return_type.? {
    if (core.is_web) return @call(.auto, function, args);
    const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
    const Turn = struct {
        result: Result,
        errors: core.Error!void,

        fn run(device: *const Device, call_args: @TypeOf(args)) @This() {
            c.wgpuDevicePushErrorScope(device.handle, c.WGPUErrorFilter_OutOfMemory);
            c.wgpuDevicePushErrorScope(device.handle, c.WGPUErrorFilter_Validation);
            const result = @call(.auto, function, call_args);
            return .{ .result = result, .errors = device.popErrors() };
        }
    };
    const turn = self.serial.call(self.io, Turn.run, .{ self, args });
    turn.errors catch |err| {
        if (comptime core.isObject(Result)) core.release(turn.result);
        return err;
    };
    return turn.result;
}

fn popErrors(self: *const Device) core.Error!void {
    var answer: Answer = .{};
    for (0..2) |_| _ = c.wgpuDevicePopErrorScope(self.handle, .{
        .mode = c.WGPUCallbackMode_AllowSpontaneous,
        .callback = onScope,
        .userdata1 = &answer,
    });
    while (answer.pending.load(.acquire) > 0) _ = c.wgpuDevicePoll(self.handle, 0, null);
    // `onScope` stores only values of the enum.
    return switch (@as(Answer.Failure, @fromBackingInt(@intCast(answer.failure.load(.acquire))))) {
        .none => {},
        .rejected => error.Rejected,
        .out_of_memory => error.OutOfMemory,
    };
}

/// That one `submit` takes.
pub const max_encoders = 64;

/// Finishes the encoders and runs them in this order. The caller still releases them. Returns the ticket for `wait`.
pub fn submit(
    self: *Device,
    encoders: []const c.WGPUCommandEncoder,
) (core.Error || error{ DeviceLost, TooManyEncoders })!u64 {
    var commands: [max_encoders]c.WGPUCommandBuffer = undefined;
    if (encoders.len > commands.len) return error.TooManyEncoders;
    const finished = self.scoped(finish, .{ encoders, commands[0..encoders.len] });
    defer for (commands[0..encoders.len]) |command| core.release(command);
    // Submitting a rejected command buffer ends the program.
    try finished;
    if (core.is_web) {
        c.wgpuQueueSubmit(self.queue, encoders.len, &commands);
        self.submitted += 1;
    } else self.submitted = try self.scoped(c.wgpuQueueSubmitForIndex, .{ self.queue, encoders.len, &commands });
    try self.checkLost();
    return self.submitted;
}

/// Whether the driver took the device away.
pub fn checkLost(self: *const Device) error{DeviceLost}!void {
    if (if (core.is_web) zvkpu_web_is_lost() else self.is_lost.load(.acquire)) return error.DeviceLost;
}

fn finish(encoders: []const c.WGPUCommandEncoder, commands: []c.WGPUCommandBuffer) void {
    for (encoders, commands) |encoder, *command| command.* = c.wgpuCommandEncoderFinish(encoder, &.{});
}

/// Waits until the GPU finished the submission with this ticket. On the web it does not: the browser asks for frames only
/// as fast as they are drawn, and WebGPU keeps what the GPU still uses, so all that takes a wait elsewhere is safe.
pub fn wait(self: *const Device, ticket: u64) error{DeviceLost}!void {
    if (!core.is_web) _ = c.wgpuDevicePoll(self.handle, 1, &ticket);
    try self.checkLost();
}

/// How far the map of one `MapRead` buffer got. The callback writes it, maybe from another thread, so keep it at one
/// address while a map is pending. wgpu-native lacks `wgpuBufferGetMapState`.
pub const Mapping = struct {
    state: std.atomic.Value(State) = .init(.unmapped),

    /// `failed` ends there: the buffer will not be mapped.
    pub const State = enum(u8) { unmapped, pending, mapped, failed };
};

/// Waits for the GPU, then shows the first `size` bytes of the buffer. Undo it with `unmap`.
pub fn map(
    self: *Device,
    buffer: c.WGPUBuffer,
    size: usize,
    mapping: *Mapping,
) error{ DeviceLost, Rejected }![]const u8 {
    if (core.is_web) @compileError("a page cannot wait for the GPU: use `tryMap`");
    while (true) {
        if (try self.tryMap(buffer, size, mapping)) |bytes| return bytes;
        _ = c.wgpuDevicePoll(self.handle, 1, null);
    }
}

/// `map` without waiting: null until the work submitted before the first call is done. Call it again later, as once a
/// frame.
pub fn tryMap(
    self: *Device,
    buffer: c.WGPUBuffer,
    size: usize,
    mapping: *Mapping,
) error{ DeviceLost, Rejected }!?[]const u8 {
    if (mapping.state.load(.acquire) == .unmapped) {
        mapping.state.store(.pending, .release);
        _ = c.wgpuBufferMapAsync(buffer, c.WGPUMapMode_Read, 0, size, .{
            .mode = c.WGPUCallbackMode_AllowSpontaneous,
            .callback = onMapped,
            .userdata1 = mapping,
        });
    }
    if (!core.is_web) _ = c.wgpuDevicePoll(self.handle, 0, null);
    try self.checkLost();
    switch (mapping.state.load(.acquire)) {
        .unmapped, .pending => return null,
        .failed => {
            mapping.state.store(.unmapped, .release);
            return error.Rejected;
        },
        .mapped => {
            const bytes: [*]const u8 = @ptrCast(c.wgpuBufferGetConstMappedRange(buffer, 0, size));
            return bytes[0..size];
        },
    }
}

/// Undoes `map` and `tryMap`, and cancels a map still pending. Do it before releasing the buffer.
pub fn unmap(buffer: c.WGPUBuffer, mapping: *Mapping) void {
    // A pending map calls back from inside `wgpuBufferUnmap`.
    if (mapping.state.load(.acquire) != .unmapped) c.wgpuBufferUnmap(buffer);
    mapping.state.store(.unmapped, .release);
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

/// Callbacks may run on another thread.
const Answer = struct {
    pending: std.atomic.Value(u32) = .init(2),
    /// The worse one wins.
    failure: std.atomic.Value(u8) = .init(@backingInt(Failure.none)),

    const Failure = enum(u8) { none, rejected, out_of_memory };
};

fn onScope(
    _: c.WGPUPopErrorScopeStatus,
    kind: c.WGPUErrorType,
    message: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const answer: *Answer = @ptrCast(@alignCast(userdata));
    defer _ = answer.pending.fetchSub(1, .release);
    if (kind == c.WGPUErrorType_NoError) return;
    log.err("{s}", .{core.slice(message)});
    const failure: Answer.Failure = if (kind == c.WGPUErrorType_OutOfMemory) .out_of_memory else .rejected;
    _ = answer.failure.fetchMax(@backingInt(failure), .release);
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
    message: c.WGPUStringView,
    userdata: ?*anyopaque,
    _: ?*anyopaque,
) callconv(.c) void {
    const mapping: *Mapping = @ptrCast(@alignCast(userdata));
    mapping.state.store(switch (status) {
        c.WGPUMapAsyncStatus_Success => .mapped,
        c.WGPUMapAsyncStatus_Error => .failed,
        // Cancelled by `unmap` or by the end of the instance.
        else => .unmapped,
    }, .release);
    if (status == c.WGPUMapAsyncStatus_Error) log.err("map: {s}", .{core.slice(message)});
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
