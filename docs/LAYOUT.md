# zvkpu code organization

This doc sets the direction for how code inside zvkpu is organized. It is a map, not an implementation. Names follow [PROJECT_STANDARDS.md](../PROJECT_STANDARDS.md): `PascalCase.zig` is a type, `snake_case.zig` is a namespace.

## What the setup gives you

| Piece | Where | Notes |
|---|---|---|
| Zig pin | `build.zig.zon` → `minimum_zig_version = "0.17.1"` | |
| Vulkan bindings | `@import("vulkan")` | [vulkan-zig](https://github.com/Snektron/vulkan-zig), branch `zig-0.17-compat`, generated at build time from `vk.xml` |
| Vulkan registry | `vulkan_headers` dependency | Vulkan-Headers `v1.4.370`. To move to a newer one, bump it with `zig fetch --save=vulkan_headers git+https://github.com/KhronosGroup/Vulkan-Headers#<tag>` |
| Library module | `zvkpu` → `src/root.zig` | has the `vulkan` import |
| Scratch executable | `src/main.zig` | `zig build run` (pass arguments after `--`) |
| Tests | `zig build test` | runs the tests of both the module and the executable |

Nothing links against `libvulkan` at build time. zvkpu loads it at runtime (`libvulkan.so.1` / `vulkan-1.dll` / `libvulkan.so` on Android). That keeps the library window-agnostic and cross-compilable.

### vulkan-zig in one paragraph

vulkan-zig gives three levels of bindings:

- **Dispatch:** `vk.BaseDispatch`, `vk.InstanceDispatch`, `vk.DeviceDispatch`. Plain structs of function pointers.
- **Wrapper:** `vk.BaseWrapper`, `vk.InstanceWrapper`, `vk.DeviceWrapper`. These turn `VkResult` into Zig errors and out-parameters into return values. Load one with `vk.BaseWrapper.load(get_instance_proc_addr)`, then load an `InstanceWrapper` from the instance and a `DeviceWrapper` from the device.
- **Proxy:** `vk.InstanceProxy`, `vk.DeviceProxy`, `vk.QueueProxy`, `vk.CommandBufferProxy`. A handle plus a pointer to its wrapper, so `device.createBuffer(...)` passes the handle for you.

Keep the wrapper in stable memory and hand out proxies. Wrapper pointers stay out of the hot structs on purpose, because LLVM optimizes them better as a separate pointer.

Re-export the bindings from `root.zig` (`pub const vk = @import("vulkan");`). Then zender and the examples use the same `vk` types as zvkpu does, and `gpu.native()` stays honest.

## Proposed tree

```
src/
  root.zig              # public face: re-exports below + `pub const vk`
  main.zig              # scratch exe, stays thin

  Loader.zig            # opens libvulkan, gets vkGetInstanceProcAddr, owns BaseWrapper
  Instance.zig          # VkInstance, InstanceWrapper, debug messenger, layers/extensions
  Adapter.zig           # VkPhysicalDevice + queried properties/features
  Capabilities.zig      # what the adapter supports: tier check, optional features as bools
  Device.zig            # VkDevice, DeviceWrapper, queue families, enabled features
  Queue.zig             # submit, present, timeline-semaphore waits

  memory.zig            # re-exports memory/
  memory/
    Heap.zig            # sub-allocator over vkAllocateMemory (BDA-capable blocks)
    Buffer.zig          # buffer + device address
    Image.zig           # image, views, (unified layouts when available)

  descriptor.zig        # re-exports descriptor/
  descriptor/
    Heap.zig            # bindless texture/sampler heap: descriptor heap ext or indexing fallback

  Shader.zig            # SPIR-V module (bytes come from the caller, via @embedFile in tests)
  pipeline.zig          # re-exports pipeline/
  pipeline/
    Layout.zig          # one push-constant root pointer per draw, plus the heap layout
    Graphics.zig        # dynamic rendering, no VkRenderPass
    Compute.zig
    Mesh.zig            # optional: mesh shaders
    RayTracing.zig      # optional

  CommandPool.zig
  CommandBuffer.zig     # recording helpers on vk.CommandBufferProxy
  sync.zig              # namespace: barrier helpers (coarse, synchronization2), Semaphore, Fence
  Swapchain.zig         # takes a vk.SurfaceKHR from the app, never creates windows

  rt.zig                # re-exports rt/
  rt/
    AccelerationStructure.zig

  Profiler.zig          # timestamp query pools, per-frame scopes
  debug.zig             # namespace: object names, labels, messenger callback → std.log

tests/                  # need a GPU: instance/device bring-up, headless compute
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
                 ├─ Shader → pipeline (Layout → Graphics / Compute / Mesh / RayTracing)
                 ├─ CommandPool → CommandBuffer ── sync
                 ├─ rt.AccelerationStructure
                 ├─ Profiler
                 └─ Swapchain
```

## Design rules specific to zvkpu

1. **Window-agnostic.** `Instance.init` accepts extra instance extensions from the caller, such as the ones GLFW or SDL say are needed. `Swapchain.init` takes a `vk.SurfaceKHR` the app created. zvkpu has no windowing code and no windowing import.
2. **Knows nothing of ours.** No zender, no Aura3D types. zender adapts to zvkpu, never the other way.
3. **Expose, don't hide.** Every wrapper type exposes its raw handle (`buffer.handle`) and the `vk.DeviceProxy`, so callers can always fall back to plain Vulkan.
4. **Capabilities are data.** `Capabilities` is a plain struct of bools and limits filled from the adapter queries (mesh shaders, ray query, descriptor heap, unified image layouts). zender turns it into its comptime capability declaration. zvkpu itself stays runtime-honest.
5. **Hard floor at init.** `Device.init` fails with a named error (`error.Vulkan13Unsupported`, `error.BufferDeviceAddressUnsupported`, `error.DescriptorIndexingUnsupported`) when the adapter is below the modern tier minimum.
6. **Modern Vulkan only.** Dynamic rendering, synchronization2, timeline semaphores, buffer device address. No `VkRenderPass` and no framebuffers.
7. **Explicit allocators and scoped logs.** Every `init` takes a `std.mem.Allocator`. Each file logs through its own scope: `const log = std.log.scoped(.zvkpu_device);`.
8. **Validation in debug builds.** Debug builds enable `VK_LAYER_KHRONOS_validation` and the debug messenger when they are present, and route the messages to `std.log`. Release builds enable neither.

## Suggested order for M0

1. `Loader`: open the library and load `BaseWrapper`.
2. `Instance` and `debug`: create the instance and route validation messages to `std.log`.
3. `Adapter` and `Capabilities`: enumerate GPUs, print them, decide the tier.
4. `Device` and `Queue`: create the logical device with the required features.
5. `tests/`: headless bring-up, then one compute dispatch that writes through a buffer device address.

The swapchain comes after the headless path works, because it is the only piece that touches the app's window.

## Local tools (Linux)

The Vulkan loader and drivers are already installed. For development, also install:

| Tool | Ubuntu/Debian package | Why |
|---|---|---|
| Validation layers | `vulkan-validationlayers` | `VK_LAYER_KHRONOS_validation` |
| `vulkaninfo` | `vulkan-tools` | check what the GPU exposes |
| Shader compiler | `glslc` (or Slang's `slangc`) | GLSL/Slang → SPIR-V |
| SPIR-V tools | `spirv-tools` | `spirv-val`, `spirv-dis` |

```sh
sudo apt install vulkan-validationlayers vulkan-tools glslc spirv-tools
```

Lavapipe (`lvp_icd.json`, a CPU Vulkan driver) is installed, so CI or a GPU-less machine can still run `tests/`. Select it with `VK_ICD_FILENAMES=/usr/share/vulkan/icd.d/lvp_icd.json`.
