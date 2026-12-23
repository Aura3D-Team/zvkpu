# zvkpu

A thin GPU layer in Zig: modern Vulkan with the boilerplate gone and nothing hidden, and WebGPU for the machines Vulkan cannot serve. It opens no windows, loads no assets and knows nothing of scenes. [zender](https://github.com/Aura3D-Team/zender) builds one interface over both.

- **Vulkan 1.3 and up:** instance, device, swapchain, memory, buffers with GPU pointers, images, bindless textures, graphics, compute and mesh pipelines, acceleration structures for ray queries, synchronization. Newer extensions are used where the device has them.
- **WebGPU:** `zvkpu.wgpu`, through [wgpu-native](https://github.com/gfx-rs/wgpu-native): device, surface, mipmaps, GPU timing. The build downloads its library for the target.
- **Measuring:** GPU time per pass, CPU time per phase, memory by tag, and a JSON report with a verdict for CI.
- **Debugging:** validation layers in debug builds, names for every object, RenderDoc captures from code.

| | Linux | Windows | Android | macOS |
|---|---|---|---|---|
| Vulkan | yes | builds | builds | |
| WebGPU | yes | builds | builds | not tried |

"Builds" means that it cross-compiles in CI and has not run on such a device yet.

## Example

Every wrapper shows its raw handle and the device proxy, so plain Vulkan is always one step away.

```zig
const zvkpu = @import("zvkpu");

var loader: zvkpu.Loader = try .init(); // opens libvulkan
defer loader.deinit();
var instance: zvkpu.Instance = try .init(gpa, &loader, .{ .app_name = "app" });
defer instance.deinit();
const adapters = try zvkpu.Adapter.enumerate(arena, &instance);
var device: zvkpu.Device = try .init(gpa, try zvkpu.Adapter.pick(adapters, .{}), .{});
defer device.deinit();

var queue: zvkpu.Queue = try .init(io, &device, device.queues.graphics);
defer queue.deinit();
var heap: zvkpu.memory.Heap = .init(gpa, io, &device, .{});
defer heap.deinit();
var numbers: zvkpu.memory.Buffer = try .init(&heap, .{ .size = 4096 });
defer numbers.deinit(&heap);
// numbers.address is a GPU pointer: hand it to a shader.
```

[src/main.zig](src/main.zig) goes on from here to a compute shader and its result, [bench/frames.zig](bench/frames.zig) to a swapchain.

## Use it

```sh
zig fetch --save git+https://github.com/Aura3D-Team/zvkpu#v0.1.0
```

```zig
// build.zig
const zvkpu = b.dependency("zvkpu", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zvkpu", zvkpu.module("zvkpu"));
```

For Android, give your own artifacts the NDK's libc too, which Zig does not have: `exe.setLibCFile(try @import("zvkpu").androidLibc(b, target, ndk))`.

## Build

Needs Zig 0.17.1. No Vulkan SDK: the bindings are generated from the official registry by [vulkan-zig](https://github.com/Snektron/vulkan-zig), and `libvulkan` is opened when the program runs. A clone of this repository also needs [zlinter](https://github.com/Aura3D-Team/zlinter) in the folder next to it.

| Command | |
|---|---|
| `zig build run` | lists the GPUs and checks a compute shader |
| `zig build test` | tests that need no GPU |
| `zig build test-leaks` | the tests again, with each allocation failing in turn: nothing may leak or crash |
| `zig build test-gpu` | tests that need a Vulkan driver with `VK_EXT_headless_surface`: Mesa's lavapipe is enough |
| `zig build bench -- --report metrics.json` | draws frames without a window and reports their times |
| `zig build docs` | API documentation, in `zig-out/docs` |
| `zig build lint` | check the code against the standard. `-- --fix` formats it |
| `-Dtarget=x86_64-windows-gnu` | cross-compiles |
| `-Dtarget=aarch64-linux-android -Dandroid_ndk=<path>` | needs the NDK, also found through `ANDROID_NDK_HOME` |

## More

- [docs/LAYOUT.md](docs/LAYOUT.md): how the code is organized, which Vulkan features it uses, design rules
- [CHANGELOG.md](CHANGELOG.md)
- [PROJECT_STANDARDS.md](https://github.com/Aura3D-Team/zlinter/blob/main/PROJECT_STANDARDS.md): conventions of the code, in zlinter

Licensed under [Apache-2.0](LICENSE).
