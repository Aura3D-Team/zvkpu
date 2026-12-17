# zvkpu code organization

This doc sets the direction for how code inside zvkpu is organized. It is a map, not an implementation. Names follow [PROJECT_STANDARDS.md](../PROJECT_STANDARDS.md): `PascalCase.zig` is a type, `snake_case.zig` is a namespace.

Every file in the tree below is implemented. The comment at the top of each says how to use it, what to watch out for, and where the official documentation is.

## What the setup gives you

| Piece | Where | Notes |
|---|---|---|
| Zig pin | `build.zig.zon` → `minimum_zig_version = "0.17.1"` | |
| Vulkan bindings | `@import("vulkan")` | [vulkan-zig](https://github.com/Snektron/vulkan-zig), branch `zig-0.17-compat`, generated at build time from `vk.xml` |
| Vulkan registry | `vulkan_headers` dependency | Vulkan-Headers `v1.4.370`. To move to a newer one, bump it with `zig fetch --save=vulkan_headers git+https://github.com/KhronosGroup/Vulkan-Headers#<tag>` |
| Library module | `zvkpu` → `src/root.zig` | has the `vulkan` import |
| Scratch executable | `src/main.zig` | `zig build run` (pass arguments after `--`): lists the GPUs, then checks one compute shader on the best |
| Tests | `zig build test`, `zig build test-gpu` | the second needs a Vulkan driver with `VK_EXT_headless_surface`, such as lavapipe |

Nothing links against `libvulkan` at build time. zvkpu loads it at runtime (`libvulkan.so.1` on Linux, `libvulkan.so` on Android, `vulkan-1.dll` on Windows). That keeps the library window-agnostic and cross-compilable.

Loading at runtime still needs libc on Linux. Without it `std.DynLib` uses Zig's own ELF loader and fails with `error.FileNotFound`, even when `libvulkan.so.1` is installed. That is why `build.zig` sets `.link_libc = true` on the module.

### vulkan-zig in one paragraph

vulkan-zig gives three levels of bindings:

- **Dispatch:** `vk.BaseDispatch`, `vk.InstanceDispatch`, `vk.DeviceDispatch`. Plain structs of function pointers.
- **Wrapper:** `vk.BaseWrapper`, `vk.InstanceWrapper`, `vk.DeviceWrapper`. These turn `VkResult` into Zig errors and out-parameters into return values. Load one with `vk.BaseWrapper.load(get_instance_proc_addr)`, then load an `InstanceWrapper` from the instance and a `DeviceWrapper` from the device.
- **Proxy:** `vk.InstanceProxy`, `vk.DeviceProxy`, `vk.QueueProxy`, `vk.CommandBufferProxy`. A handle plus a pointer to its wrapper, so `device.createBuffer(...)` passes the handle for you.

Keep the wrapper in stable memory and hand out proxies. Wrapper pointers stay out of the hot structs on purpose, because LLVM optimizes them better as a separate pointer.

Names lose their prefix: `VK_EXT_debug_utils` is `vk.instance_extensions.ext_debug_utils`, and flags are packed structs without `_BIT`, as in `.{ .compute_shader = true }`. The notes in the files use the C names, because that is what the Vulkan documentation uses.

Re-export the bindings from `root.zig` (`pub const vk = @import("vulkan");`). Then zender and the examples use the same `vk` types as zvkpu does, and `gpu.native()` stays honest.

## Which Vulkan features, and what to fall back to

Vulkan 1.4 is the current version, and Khronos has said there is no 1.5 in 2026. The modern tier requires 1.3 and uses newer features when the device has them.

| Area | Baseline (always there) | Newer, used when available | Replaces in the old C++ |
|---|---|---|---|
| Passes | dynamic rendering | | `VkRenderPass`, `VkFramebuffer` |
| Barriers | synchronization2, global memory barriers, one layout table (`sync.ImageUse`) | | `vkCmdPipelineBarrier` and layout tracking |
| Waiting | timeline semaphores | `VK_KHR_internally_synchronized_queues` | one fence per frame |
| Buffers in shaders | buffer device address | `VK_KHR_device_address_commands` | uniform buffer descriptors |
| Textures in shaders | descriptor indexing, one large set (`descriptor.Heap`) | | already bindless: one global texture set |
| Per-draw data | one push constant: the root pointer | `vkCmdPushDataEXT`, with the descriptor heap | bound buffers and sets |
| Shader objects | `VkShaderModule` | 1.4 / maintenance5: pass SPIR-V directly | |
| Draws | indirect count | `VK_EXT_mesh_shader`, `VK_EXT_device_generated_commands` | one call per object |
| Presenting | `VK_KHR_swapchain`, semaphores per image | `VK_KHR_swapchain_maintenance1`: resizing without waiting. `VK_KHR_present_wait2`: `Swapchain.waitShown` for low latency | |
| Uploads | upload buffer + copy | host image copy (`Image.writeFromCpu`) | |
| Threads in one pass | secondary command buffers (`CommandPool.beginSecondary`) | `VK_KHR_maintenance7`: inline draws in the same pass | suspending and resuming passes |
| Rays | | `VK_KHR_ray_query` first, ray tracing pipeline later | |

Two things to expect soon: `VK_KHR_descriptor_heap` and `VK_KHR_shader_object`. Khronos announced both as in progress at SIGGRAPH 2026, and neither is in the pinned registry. Avoid `VK_EXT_descriptor_buffer`: the registry marks it as deprecated by `VK_EXT_descriptor_heap`.

## Proposed tree

```
src/
  root.zig              # public face: re-exports below + `pub const vk`
  main.zig              # scratch exe, stays thin
  shaders/              # only for main.zig: GLSL source and compiled SPIR-V

  Loader.zig            # opens libvulkan, gets vkGetInstanceProcAddr, owns BaseWrapper
  Instance.zig          # VkInstance, InstanceWrapper, debug messenger, layers/extensions
  Adapter.zig           # VkPhysicalDevice + queried properties/features
  Capabilities.zig      # what the adapter supports: tier check, optional features as bools
  Device.zig            # VkDevice, DeviceWrapper, queue families, enabled features
  Queue.zig             # submit, present, timeline-semaphore waits

  memory.zig            # re-exports memory/
  memory/
    Heap.zig            # sub-allocator over vkAllocateMemory (BDA-capable blocks)
    RangeAllocator.zig  # internal: finds free ranges inside a block
    Buffer.zig          # buffer + device address
    Image.zig           # image, views; transitions through sync.ImageUse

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
    RayTracing.zig      # optional
    Cache.zig           # compiled pipelines between runs, bytes in and out

  CommandPool.zig
  CommandBuffer.zig     # recording helpers on vk.CommandBufferProxy
  sync.zig              # namespace: scopes, image uses, barriers (coarse, synchronization2)
  Swapchain.zig         # takes a vk.SurfaceKHR from the app, never creates windows

  rt.zig                # re-exports rt/
  rt/
    AccelerationStructure.zig

  Profiler.zig          # timestamp query pools, per-frame scopes, lined up with the CPU clock
  debug.zig             # namespace: object names, labels, messenger callback → std.log
  surface.zig           # native window handles, for Vulkan and WebGPU; the Vulkan surface

  wgpu.zig              # re-exports wgpu/, and the C API as `c`. Only with -Dwgpu=true
  wgpu/
    core.zig            # internal: what the others share
    Device.zig          # instance, adapter, device, queue; callbacks become errors
    Surface.zig         # the window's images, like Swapchain
    Mipmaps.zig         # mip levels, which WebGPU cannot blit
    Profiler.zig        # GPU time per pass, with the results of the Vulkan one
```

This is a starting map. Add files when the code asks for them, and keep nesting at two levels.

## Layering inside zvkpu

Imports only point downward. A file never imports something above it.

```
Loader
  └─ Instance ── debug
       └─ Adapter ── Capabilities
            └─ Device ── Queue
                 ├─ memory (Heap → Buffer, Image)
                 ├─ descriptor.Heap
                 ├─ Shader → pipeline (Layout, Cache → Graphics / Compute / Mesh / RayTracing)
                 ├─ CommandPool → CommandBuffer ── sync
                 ├─ rt.AccelerationStructure
                 ├─ Profiler
                 └─ Swapchain

wgpu/core
  └─ Device ── surface
       └─ Surface, Mipmaps, Profiler
```

## Design rules specific to zvkpu

1. **Window-agnostic.** `Instance.init` accepts extra instance extensions from the caller, such as the ones GLFW or SDL say are needed. `Swapchain.init` takes a `vk.SurfaceKHR`, which the app creates itself or through `surface.create` from its native handles. zvkpu has no windowing code and no windowing import.
2. **Knows nothing of ours.** No zender, no Aura3D types. zender adapts to zvkpu, never the other way.
3. **Expose, don't hide.** Every wrapper type exposes its raw handle (`buffer.handle`) and the `vk.DeviceProxy`, so callers can always fall back to plain Vulkan.
4. **Capabilities are data.** `Capabilities` is a plain struct of bools and limits filled from the adapter queries (mesh shaders, ray query, descriptor heap, unified image layouts). zender turns it into its comptime capability declaration. zvkpu itself stays runtime-honest.
5. **Hard floor at init.** `Device.init` fails with a named error (`error.Vulkan13Unsupported`, `error.BufferDeviceAddressUnsupported`, `error.DescriptorIndexingUnsupported`) when the adapter is below the modern tier minimum.
6. **Modern Vulkan only.** Older machines get WebGPU. Dynamic rendering, synchronization2, timeline semaphores, buffer device address. No `VkRenderPass` and no framebuffers.
7. **Explicit allocators and scoped logs.** Every `init` takes a `std.mem.Allocator`. Each file logs through its own scope: `const log = std.log.scoped(.zvkpu_device);`.
8. **Validation in debug builds.** Debug builds enable `VK_LAYER_KHRONOS_validation` and the debug messenger when they are present, and route the messages to `std.log`. Release builds enable neither.

## M0

Done: `zig build run` covers all of it. These were the steps:

1. `Loader`: open the library and load `BaseWrapper`.
2. `Instance` and `debug`: create the instance and route validation messages to `std.log`.
3. `Adapter` and `Capabilities`: enumerate GPUs, print them, decide the tier.
4. `Device` and `Queue`: create the logical device with the required features.
5. `main.zig`: headless bring-up, then one compute dispatch that writes through a buffer device address.

The swapchain comes after the headless path works, because it is the only piece that touches the app's window.

## Local tools (Linux)

The Vulkan loader and drivers are already installed. For development, also install:

| Tool | Ubuntu/Debian package | Why |
|---|---|---|
| Validation layers | `vulkan-validationlayers` | `VK_LAYER_KHRONOS_validation` |
| `vulkaninfo` | `vulkan-tools` | check what the GPU exposes |
| Shader compiler | `slangc`, from [Slang releases](https://github.com/shader-slang/slang/releases) | Slang → SPIR-V, with GPU pointers and descriptor heap support |
| SPIR-V tools | `spirv-tools` | `spirv-val`, `spirv-dis` |

```sh
sudo apt install vulkan-validationlayers vulkan-tools spirv-tools
```

Lavapipe (`lvp_icd.json`, a CPU Vulkan driver) is installed, so CI or a GPU-less machine can still run `main.zig`. Select it with `VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json`.

Packaged validation layers can be older than the registry pinned here. If they do not know a new extension, use the [Vulkan SDK](https://vulkan.lunarg.com/sdk/home) or build them from source.

## Libraries and tools

Checked in December 2026. "Zig" is the version the package itself declares. Only vulkan-zig was built here, so test the others before you depend on them.

| Library | License | Zig | Use it for |
|---|---|---|---|
| [vulkan-zig](https://github.com/Snektron/vulkan-zig) | MIT | 0.17 branch | the bindings, already set up |
| [zslang](https://github.com/zig-gamedev/zslang) | see repository | 0.17.0 | Slang compiler with bindings; work in progress. `slangc` as a build step also works |
| [zig-offset-allocator](https://github.com/FarhollowGames/zig-offset-allocator) | MIT | 0.17.1 | compare with your own `memory/Heap.zig`; very new |
| [RenderDoc](https://renderdoc.org) | MIT | | capture and inspect a frame |

To read, not to depend on:

- [OffsetAllocator](https://github.com/sebbbi/OffsetAllocator): the model for `memory/Heap.zig`. It replaces Vulkan Memory Allocator from the C++ version.
- [NoGraphicsAPI](https://github.com/sebbbi/NoGraphicsAPI) and its [Zig 0.17 port](https://github.com/traeak/zig-nographicsapi): the same design as the modern tier, on descriptor heaps and address commands.
- [Vulkan Samples](https://github.com/KhronosGroup/Vulkan-Samples): one example per feature, from Khronos.

## Where the C++ code goes

Paths are relative to `engine/include/aura/Renderer/Vulkan/` in the C++ Aura3D repository, as of 0.13. That code already uses dynamic rendering, synchronization2, one timeline semaphore and a bindless texture set; what it lacks is GPU pointers, so per-frame and per-instance data still go through descriptor sets. Each file in `src/` has an "In Aura3D (C++ 0.13)" note with the details and the bugs found there. Delete this section when the migration ends.

| C++ (0.13) | Zig |
|---|---|
| `VkAura/VkLoader/` (`VkSymbols.inc`) | `Loader.zig` |
| `VkAura/VkInstanceManager/`, `VkAura/VkDebugger/`, `VkAura/VkDebugMode/` | `Instance.zig`, `debug.zig` |
| `VkAura/VkDeviceManager/` | `Adapter.zig`, `Capabilities.zig`, `Device.zig` |
| `VkAura/VkQueueManager/`, `VkAura/VkTimelineQueue/` | `Queue.zig` |
| `VkAura/VkMemory/` (VMA) | `memory/Heap.zig` |
| `VulkanResources.cpp` (`createBuffer`, `readBuffer`), `VulkanArenaBlock.h` | `memory/Buffer.zig`: one type, because every buffer is a pointer |
| `VkAura/VkTextureStore/`, `VkAura/VkWindowAttachments/` | `memory/Image.zig` |
| `VkAura/VkDescriptors/` (`VkBindlessTable`) | `descriptor/Heap.zig`, path 2 |
| `VkAura/VkPipelines/` | `pipeline/Graphics.zig`, `pipeline/Layout.zig` |
| `VulkanDraw.cpp` (`dispatch`) | `pipeline/Compute.zig` |
| `VkAura/VkPipelineCache/` | `pipeline/Cache.zig`; the file I/O moves to the app |
| `cmake/Shaders.cmake` (WGSL -> SPIR-V with naga, embedded) | `Shader.zig` takes the bytes; compiling is a build step |
| `VkAura/VkCommandManager/` | `CommandPool.zig` |
| `VkAura/VkPassRecorder/` | `CommandBuffer.zig` |
| `VkAura/VkBarrier/`, `VkAura/VkFrameSync/` | `sync.zig`, `Queue.zig` |
| `VkAura/VkSwapChainManager/` | `Swapchain.zig` |
| `VkAura/VkSurfaceManager/` | `surface.zig` |
| `VkAura/VkUploadQueue/` | zender's `upload.zig` |
| `VkAura/VkTimestampQuery/` | `Profiler.zig` |
| `VulkanBackend.cpp`, `VulkanDraw.cpp` | zender's `backend/Vulkan.zig` |
| `../WebGPU/WgpuAura/WgpuCore.h` | `wgpu/core.zig` |
| `../WebGPU/WgpuAura/WgpuDevice/` | `wgpu/Device.zig` |
| `../WebGPU/WgpuAura/WgpuSurface/` | `wgpu/Surface.zig` |
| `../WebGPU/WgpuAura/WgpuNativeWindow/` | `surface.zig` |
| `../WebGPU/WgpuAura/WgpuTimestamps/` | `wgpu/Profiler.zig` |
| `../WebGPU/WgpuAura/WgpuTextureStore/` | `wgpu/Mipmaps.zig`; the rest is in zender's `backend/Wgpu.zig` |
| `../WebGPU/WgpuAura/WgpuPipelines/`, `WgpuBindings/`, `WebGpuBackend.cpp` | zender's `backend/Wgpu.zig` |

## Lessons from Aura3D 0.13

Bugs and measurements from the C++ version that apply here. Each one has a test in the C++ repository.

1. **Test feature selection without a GPU.** `drawIndirectFirstInstance` was never enabled, and neither the validation layer nor GPU-assisted validation reported it. Make "what we enable" a pure function of "what the adapter has" and unit-test it (`Capabilities.zig`, `Device.zig`).
2. **Choose the queue for the surface.** The queue family was picked without checking present support. An adapter that cannot reach the window must be passed over, not fail the backend (`Adapter.zig`).
3. **Rebuild the swapchain between frames only,** never at 0x0, and recover a lost surface by making a new one (`Swapchain.zig`).
4. **Out of memory is an error value,** not a crash (`memory/`).
5. **Do not wait for the GPU to write a buffer.** Record the copy in the next batch with barriers; only readback waits (`Queue.zig`, `memory/Buffer.zig`).
6. **Measure memory placement.** For streamed data, system RAM wrote 3.3x faster on the CPU but made the frame 24% slower than BAR memory (`memory/Heap.zig`).
7. **Secondary command buffers:** suspend/resume must be declared when a pass begins; VK_KHR_maintenance7's mixed contents let a pass record inline and still execute workers' buffers (`CommandPool.zig`).
8. **Count validation errors in tests** and fail on any (`debug.zig`).
