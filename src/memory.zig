//! Re-exports `memory/`, so callers write `zvkpu.memory.Buffer`.
//!
//! `Heap` takes big blocks from Vulkan. `Buffer` and `Image` take pieces of those blocks.
