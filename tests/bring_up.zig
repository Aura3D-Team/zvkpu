//! GPU test 1: does the machine have a usable Vulkan device?
//!
//! Steps
//! 1. `Loader` -> `Instance` -> list adapters and print name, driver and `Capabilities`.
//! 2. Create a `Device` on the first adapter that meets the modern tier.
//! 3. Destroy everything in reverse order.
//!
//! Pass when there are no validation errors and `std.testing.allocator` reports no leak.
//! Skip with `error.SkipZigTest` when no Vulkan loader is installed.
//!
//! These tests need their own step in build.zig, for example `zig build test-gpu`, so `zig build test` still works on
//! machines without a GPU. Lavapipe, the Mesa CPU driver, can run them in CI.
//!
//! In Aura3D (C++ 0.13)
//! - `tests/test_gpu_backends.cpp` is the C++ equivalent: it runs only when `AURA_TEST_DISPLAY` names an X server
//!   (Xvfb) and reports "skipped" (exit 77) otherwise. Keep a skip distinct from a pass, so CI without a GPU says so
//!   instead of passing quietly.
//!
//! Tools
//! - std: `std.testing.allocator` finds leaks, `std.testing.checkAllAllocationFailures` tests every `errdefer` path.
//!
//! Links
//! - Lavapipe: https://docs.mesa3d.org/drivers/llvmpipe.html
//! - Choosing a driver by environment variable: https://github.com/KhronosGroup/Vulkan-Loader/blob/main/docs/LoaderDriverInterface.md
