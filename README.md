# zvkpu

The GPU API layer of the stack, what `VkAura/` and `WgpuAura/` are in the C++ Aura3D. It is window-agnostic and depends on nothing else of ours.

- **Vulkan:** instance, device, swapchain, memory, buffers, images, pipelines, descriptor heap, synchronization, compute, ray tracing, GPU profiling and debug.
- **WebGPU:** `zvkpu.wgpu`, through wgpu-native, for the machines Vulkan cannot serve. Only in builds with `-Dwgpu=true`, which download it.

```sh
zig build          # build (Zig 0.17.x)
zig build run      # lists the GPUs and checks a compute shader (src/main.zig)
zig build test     # unit tests
zig build test-gpu # tests on a Vulkan driver
```

Bindings come from [vulkan-zig](https://github.com/Snektron/vulkan-zig) and are generated from `vk.xml` at build time. `libvulkan` (`vulkan-1.dll` on Windows) is loaded at runtime, so no Vulkan SDK is needed to build.

- [docs/LAYOUT.md](docs/LAYOUT.md): code organization inside zvkpu
- [PROJECT_STANDARDS.md](PROJECT_STANDARDS.md): naming, layout and the other conventions
