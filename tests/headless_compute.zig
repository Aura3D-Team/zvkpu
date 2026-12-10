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
//! Tools
//! - std: `std.testing.expectEqualSlices` prints the first difference.
//!
//! Links
//! - Compute: https://docs.vulkan.org/spec/latest/chapters/dispatch.html
//! - Host reads need a barrier too: https://docs.vulkan.org/guide/latest/synchronization_examples.html
