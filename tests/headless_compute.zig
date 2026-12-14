//! GPU test 2: the smallest program that uses the whole modern path. No window.
//!
//! Steps
//! 1. Allocate a readback `Buffer` for 1024 `u32` values.
//! 2. Create a `pipeline.Compute` from `shaders/write_address.slang`.
//! 3. Push the buffer's GPU address as the root pointer and dispatch.
//! 4. Add a barrier from compute shader write to host read. Submit. Wait on the timeline value.
//! 5. Check that element `i` holds `i * 2`.
//!
//! When this passes, these all work: memory, GPU pointers, shaders, pipelines, commands, barriers and submission.
//!
//! In Aura3D (C++ 0.13)
//! - `tests/test_gpu_backends.cpp` checks buffers round-tripping, indirect arguments written by the GPU, and out of
//!   memory returning an invalid handle, under the validation layer, with the error count unchanged at the end.
//! - Lavapipe runs it on a machine without a GPU, but its timing says nothing about real hardware.
//!
//! Tools
//! - std: `std.testing.expectEqualSlices` prints the first difference.
//!
//! Links
//! - Compute: https://docs.vulkan.org/spec/latest/chapters/dispatch.html
//! - Host reads need a barrier too: https://docs.vulkan.org/guide/latest/synchronization_examples.html
