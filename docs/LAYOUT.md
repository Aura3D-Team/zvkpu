# zvkpu code organization

How the code inside zvkpu is organized, and why. Names follow [PROJECT_STANDARDS.md](https://github.com/Aura3D-Team/zlinter/blob/main/PROJECT_STANDARDS.md): `PascalCase.zig` is a type, `snake_case.zig` is a namespace. The comment at the top of each file says how to use it, what to watch out for, and where the official documentation is.

## What the setup gives you

| Piece | Where | Notes |
|---|---|---|
| Zig pin | `build.zig.zon` → `minimum_zig_version = "0.17.1"` | |
| Vulkan bindings | `@import("vulkan")` | [vulkan-zig](https://github.com/Snektron/vulkan-zig), branch `zig-0.17-compat`, generated at build time from `vk.xml` |
| Vulkan registry | `vulkan_headers` dependency | Vulkan-Headers `v1.4.370`. For a newer one: `zig fetch --save=vulkan_headers git+https://github.com/KhronosGroup/Vulkan-Headers#<tag>` |
| Library module | `zvkpu` → `src/root.zig` | has the `vulkan` import |
| Demo | `src/main.zig` | `zig build run` (pass arguments after `--`): lists the GPUs, then checks one compute shader on the best |
| Tests | `zig build test`, `test-leaks`, `test-gpu` | the last needs a Vulkan driver with `VK_EXT_headless_surface`, such as lavapipe |
| Benchmark | `zig build bench -- --frames N --report FILE` | `bench/frames.zig`: headless frames through `PhaseTimer`, `Profiler`, `TrackingAllocator` and `DriverAllocator` into a `Metrics` report. CI keeps it as an artifact |

Nothing links against `libvulkan` at build time. zvkpu loads it at runtime (`libvulkan.so.1` on Linux, `libvulkan.so` on Android, `vulkan-1.dll` on Windows). That keeps the library window-agnostic and cross-compilable.

Loading at runtime still needs libc on Linux. Without it `std.DynLib` uses Zig's own ELF loader and fails with `error.FileNotFound`, even when `libvulkan.so.1` is installed. That is why `build.zig` sets `.link_libc = true` on the module.

### vulkan-zig in one paragraph

vulkan-zig gives three levels of bindings:

- **Dispatch:** `vk.BaseDispatch`, `vk.InstanceDispatch`, `vk.DeviceDispatch`. Plain structs of function pointers.
- **Wrapper:** `vk.BaseWrapper`, `vk.InstanceWrapper`, `vk.DeviceWrapper`. These turn `VkResult` into Zig errors and out-parameters into return values. Load one with `vk.BaseWrapper.load(get_instance_proc_addr)`, then load an `InstanceWrapper` from the instance and a `DeviceWrapper` from the device.
- **Proxy:** `vk.InstanceProxy`, `vk.DeviceProxy`, `vk.QueueProxy`, `vk.CommandBufferProxy`. A handle plus a pointer to its wrapper, so `device.createBuffer(...)` passes the handle for you.

Keep the wrapper in stable memory and hand out proxies. Wrapper pointers stay out of the hot structs on purpose, because LLVM optimizes them better as a separate pointer.

Names lose their prefix: `VK_EXT_debug_utils` is `vk.instance_extensions.ext_debug_utils`, and flags are packed structs without `_BIT`, as in `.{ .compute_shader = true }`. The notes in the files use the C names, because that is what the Vulkan documentation uses.

Re-export the bindings from `root.zig` (`pub const vk = @import("vulkan");`). Then users have the same `vk` types as zvkpu does.

## Which Vulkan features, and what to fall back to

Vulkan 1.4 is the current version, and Khronos has said there is no 1.5 in 2026. The modern tier requires 1.3 and uses newer features when the device has them.

| Area | Always there | Used when the device has it |
|---|---|---|
| Passes | dynamic rendering | |
| Barriers | synchronization2, global memory barriers, one layout table (`sync.ImageUse`) | `VK_KHR_unified_image_layouts`: every image in `GENERAL` but for presenting, so uses change without layout transitions (`sync.Layouts`) |
| Waiting | timeline semaphores | `VK_KHR_internally_synchronized_queues` |
| Buffers in shaders | buffer device address | `VK_KHR_device_address_commands` |
| Textures in shaders | descriptor indexing, one large set (`descriptor.Heap`) | |
| Per-draw data | one push constant: the root pointer | `vkCmdPushDataEXT`, with the descriptor heap |
| Shader objects | `VkShaderModule` | 1.4 / maintenance5: pass SPIR-V directly |
| Draws | indirect count | `VK_EXT_mesh_shader`, `VK_EXT_device_generated_commands` |
| Presenting | `VK_KHR_swapchain`, semaphores per image | `VK_KHR_swapchain_maintenance1`: resizing without waiting. `VK_KHR_present_wait2`: `Swapchain.waitShown` for low latency |
| Uploads | upload buffer + copy | host image copy (`Image.writeFromCpu`) |
| Threads in one pass | secondary command buffers (`CommandPool.beginSecondary`) | `VK_KHR_maintenance7`: inline draws in the same pass |
| Rays | | `VK_KHR_ray_query` |

Two things to expect soon: `VK_KHR_descriptor_heap` and `VK_KHR_shader_object`. Khronos announced both as in progress at SIGGRAPH 2026, and neither is in the pinned registry. Avoid `VK_EXT_descriptor_buffer`: the registry marks it as deprecated by `VK_EXT_descriptor_heap`.

## Tree

```
src/
  root.zig              # public face: re-exports below + `pub const vk`
  main.zig              # `zig build run`: lists the GPUs and checks a compute shader
  shaders/              # the demo's compute shader, and the mips WebGPU has to draw

  Loader.zig            # opens libvulkan, gets vkGetInstanceProcAddr, owns BaseWrapper
  Instance.zig          # VkInstance, InstanceWrapper, debug messenger, layers/extensions
  Adapter.zig           # VkPhysicalDevice + queried properties/features
  Capabilities.zig      # what the adapter supports: tier check, optional features as bools
  Device.zig            # VkDevice, DeviceWrapper, queue families, enabled features
  Queue.zig             # submit, present, timeline-semaphore waits
  Serial.zig            # calls that need one thread at a time, without a lock (flat combining)

  memory.zig            # re-exports memory/
  memory/
    Heap.zig            # lock-free sub-allocator over vkAllocateMemory: size classes of equal slots
    Buffer.zig          # buffer + device address
    Image.zig           # image, views; transitions through sync.ImageUse
    DriverAllocator.zig # VkAllocationCallbacks that count the driver's own CPU memory

  descriptor.zig        # re-exports descriptor/
  descriptor/
    Heap.zig            # texture and sampler tables: descriptor heap ext, or indexing fallback

  Shader.zig            # SPIR-V module (bytes come from the caller, via @embedFile)
  pipeline.zig          # re-exports pipeline/
  pipeline/
    Layout.zig          # the root pointer per draw: push data, or push constants + one shared layout
    Graphics.zig        # dynamic rendering, no VkRenderPass
    raster.zig          # internal: state shared by Graphics and Mesh
    Compute.zig
    Mesh.zig            # optional: mesh shaders
    Cache.zig           # compiled pipelines between runs, bytes in and out

  CommandPool.zig
  CommandBuffer.zig     # recording helpers on vk.CommandBufferProxy
  sync.zig              # namespace: scopes, image uses, barriers (coarse, synchronization2)
  Swapchain.zig         # takes a vk.SurfaceKHR from the app, never creates windows

  rt.zig                # re-exports rt/
  rt/
    AccelerationStructure.zig

  Profiler.zig          # timestamp query pools, per-frame scopes, lined up with the CPU clock
  phase_timer.zig       # PhaseTimer(Phase): CPU time per phase of a frame, phases named by the app
  Metrics.zig           # benchmark run: frames, phases, GPU time, memory; JSON report with a verdict
  stats.zig             # namespace: percentiles, spread, tail probabilities, trends
  TrackingAllocator.zig # wraps a std.mem.Allocator and counts it, per tag
  debug.zig             # namespace: object names, labels, messenger callback → std.log
  surface.zig           # native window handles, for Vulkan and WebGPU; the Vulkan surface

  wgpu.zig              # re-exports wgpu/, and the C API as `c`. In a browser too: `is_web`
  wgpu/
    web.js              # what a page does: opens the GPU before `main`, since nothing can wait there
    webgpu.h            # the header that is translated for the web
    core.zig            # internal: what the others share
    Device.zig          # instance, adapter, device, queue; callbacks become errors
    Surface.zig         # the window's images, like Swapchain
    Mipmaps.zig         # mip levels, which WebGPU cannot blit
    Profiler.zig        # GPU time per pass, with the results of the Vulkan one

tests/
  gpu.zig               # `zig build test-gpu`: frames, bindless tables, readback, acceleration structures
bench/
  frames.zig            # `zig build bench`: benchmark mode on a headless surface, the Metrics report
```

## Layering inside zvkpu

Imports only point downward. A file never imports something above it.

```
Loader
  └─ Instance ── debug
       └─ Adapter ── Capabilities
            └─ Device ── Queue
                 ├─ memory (Heap → Buffer, Image)
                 ├─ descriptor.Heap
                 ├─ Shader → pipeline (Layout, Cache → Graphics / Compute / Mesh)
                 ├─ CommandPool → CommandBuffer ── sync
                 ├─ rt.AccelerationStructure
                 ├─ Profiler
                 └─ Swapchain

stats ── TrackingAllocator ── memory.DriverAllocator
  └─ Metrics (reads memory.Heap.Stats)        phase_timer: needs only std

wgpu/core
  └─ Device ── surface
       └─ Surface, Mipmaps, Profiler
```

## Design rules specific to zvkpu

1. **Window-agnostic.** `Instance.init` accepts extra instance extensions from the caller, such as the ones GLFW or SDL say are needed. `Swapchain.init` takes a `vk.SurfaceKHR`, which the app creates itself or through `surface.create` from its native handles. zvkpu has no windowing code and no windowing import.
2. **Knows nothing of ours.** No zender and no framework types. aura3d's backends adapt to zvkpu, never the other way.
3. **Expose, don't hide.** Every wrapper type exposes its raw handle (`buffer.handle`) and the `vk.DeviceProxy`, so callers can always fall back to plain Vulkan.
4. **Capabilities are data.** `Capabilities` is a plain struct of bools and limits filled from the adapter queries (mesh shaders, ray query, descriptor heap, unified image layouts). zvkpu stays runtime-honest.
5. **Hard floor at init.** `Device.init` fails with a named error (`error.Vulkan13Unsupported`, `error.BufferDeviceAddressUnsupported`, `error.DescriptorIndexingUnsupported`) when the adapter is below the modern tier minimum.
6. **Modern Vulkan only.** Older machines get WebGPU. Dynamic rendering, synchronization2, timeline semaphores, buffer device address. No `VkRenderPass` and no framebuffers.
7. **Explicit allocators and scoped logs.** Every `init` takes a `std.mem.Allocator`. Each file logs through its own scope: `const log = std.log.scoped(.zvkpu_device);`.
8. **Validation in debug builds.** Debug builds enable `VK_LAYER_KHRONOS_validation` and the debug messenger when they are present, and route the messages to `std.log`. Release builds enable neither.

## Local tools (Linux)

Next to the Vulkan loader and a driver, development wants:

| Tool | Ubuntu/Debian package | Why |
|---|---|---|
| Validation layers | `vulkan-validationlayers` | `VK_LAYER_KHRONOS_validation` |
| `vulkaninfo` | `vulkan-tools` | check what the GPU exposes |
| SPIR-V tools | `spirv-tools` | `spirv-val`, `spirv-dis` |

```sh
sudo apt install vulkan-validationlayers vulkan-tools spirv-tools
```

Lavapipe, Mesa's Vulkan driver for the CPU (`mesa-vulkan-drivers`), runs everything here on a machine without a GPU. Select it with `VK_DRIVER_FILES=/usr/share/vulkan/icd.d/lvp_icd.json`.

Packaged validation layers can be older than the registry pinned here. If they do not know a new extension, use the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home) or build them from source.

## Libraries and tools

| Library | License | Zig | Use it for |
|---|---|---|---|
| [vulkan-zig](https://github.com/Snektron/vulkan-zig) | MIT | 0.17 branch | the bindings, already set up |
| [RenderDoc](https://renderdoc.org) | MIT | | capture and inspect a frame |

To read, not to depend on:

- [OffsetAllocator](https://github.com/sebbbi/OffsetAllocator): the source of the size classes in `memory/Heap.zig`. The heap itself trades its packing for lock-free slots.
- [NoGraphicsAPI](https://github.com/sebbbi/NoGraphicsAPI) and its [Zig 0.17 port](https://github.com/traeak/zig-nographicsapi): the same design as the modern tier, on descriptor heaps and address commands.
- [Vulkan Samples](https://github.com/KhronosGroup/Vulkan-Samples): one example per feature, from Khronos.

## Lessons

Mistakes that are easy to make again, and where the code guards against each.

1. **Test feature selection without a GPU.** A feature that is used and never enabled, such as `drawIndirectFirstInstance`, can go unreported by the validation layer and by GPU-assisted validation. Make "what we enable" a pure function of "what the adapter has" and unit-test it (`Capabilities.zig`, `Device.zig`).
2. **Choose the queue for the surface.** Present support differs per queue family. An adapter that cannot reach the window must be passed over, not fail the backend (`Adapter.zig`).
3. **Rebuild the swapchain between frames only,** never at 0x0, and recover a lost surface by making a new one (`Swapchain.zig`).
4. **Out of memory is an error value,** not a crash (`memory/`).
5. **Do not wait for the GPU to write a buffer.** Record the copy in the next batch with barriers; only readback waits (`Queue.zig`, `memory/Buffer.zig`).
6. **Measure memory placement.** For streamed data, system RAM wrote 3.3x faster on the CPU but made the frame 24% slower than BAR memory (`memory/Heap.zig`).
7. **Secondary command buffers:** suspend/resume must be declared when a pass begins; VK_KHR_maintenance7's mixed contents let a pass record inline and still execute workers' buffers (`CommandPool.zig`).
8. **Count validation errors in tests** and fail on any (`debug.zig`).
