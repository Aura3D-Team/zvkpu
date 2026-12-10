// Compute shader for `headless_compute.zig`: writes `i * 2` through a GPU pointer.
//
// What to write
// - A push constant block with one field: a pointer to `uint`.
// - An entry point marked `[shader("compute")]` and `[numthreads(64, 1, 1)]` that takes `SV_DispatchThreadID`.
//
// Compile
//   slangc write_address.slang -target spirv -entry main -stage compute -o write_address.spv
//
// Links
// - Pointers in Slang: https://docs.shader-slang.org/en/latest/external/slang/docs/user-guide/03-convenience-features.html
// - Push constants in Slang: https://docs.shader-slang.org/en/latest/external/slang/docs/user-guide/a2-01-spirv-target-specific.html
