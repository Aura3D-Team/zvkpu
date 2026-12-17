# Project Standards

Conventions for organizing and writing Zig code in this repository. They follow the Zig standard library style so the code reads like idiomatic Zig.

## 1. Naming

### Files

A Zig file is a struct. The name tells the reader what kind.

| File contains | Name | Example |
|---|---|---|
| Top-level fields (the file *is* a type) | `PascalCase.zig` | `Window.zig`, `Renderer.zig`, `Gpu.zig` |
| Only functions/constants (the file is a namespace) | `snake_case.zig` | `surface.zig`, `math.zig`, `c.zig` |

### Identifiers

Zig uses three cases. The case tells the reader what the thing *is* before they read its declaration.

| Kind | Style | Example |
|---|---|---|
| Types: structs, enums, unions, opaque types | `PascalCase` | `Renderer`, `RenderPass`, `Color` |
| Error sets | `PascalCase` | `pub const Error = error{...}` |
| Error values | `PascalCase` | `error.OutOfMemory`, `error.WgpuPipeline` |
| Functions that return a `type` | `PascalCase` | `fn List(comptime T: type) type` |
| Variables and constants of type `type` | `PascalCase` | `const Window = @import("Window.zig");` |
| Functions | `camelCase` | `createPipeline`, `beginFrame` |
| Variables, parameters, struct fields | `snake_case` | `frame_count`, `clear_color` |
| Constants (non-type values) | `snake_case` | `max_frames`, `default_width` |
| Enum values | `snake_case` | `.triangle_list`, `.clear` |
| Namespace files and namespace structs (no fields) | `snake_case` | `surface.zig`, `std.mem` |

#### How to choose, in short

- **`PascalCase`: "is it a type?"** If the name refers to a type, or a function that returns one, or an error, use `PascalCase`. If you can write `x: Name`, it is `PascalCase`.
- **`camelCase`: "is it a function you call?"** Any normal function or method, including `init`, `deinit`, and `getTime`.
- **`snake_case`: everything else.** Plain values, fields, parameters, constants, enum values, and namespaces.

#### Details that trip people up

- **Constants are not `SCREAMING_CASE`.** Zig does not use it. Write `max_frames`, not `MAX_FRAMES`.
- **Acronyms are treated as words.** Write `HttpClient`, `GpuDevice`, `parseUrl`, `Uri`. Do not write `HTTPClient` or `parseURL`.
- **Enum values and error values differ.** Enum values are `snake_case` (`.out_of_memory`), error values are `PascalCase` (`error.OutOfMemory`).
- **A function that returns a type is `PascalCase`, not `camelCase`**, because the result is used as a type: `const Items = List(u32);`.
- **A function returning a struct instance is still `camelCase`.** Only functions returning `type` use `PascalCase`.
- **Files follow the same split:** a file with fields is a type (`Window.zig`), a file without fields is a namespace (`surface.zig`). See the Files table above.
- **Do not repeat the type in the name.** Inside `Window.zig`, write `Window.init`, not `Window.initWindow`, and `window.title`, not `window.window_title`.
- **Names from C keep their C spelling.** `c.wgpuDeviceCreateRenderPipeline` and `c.WGPUColor` stay as the header declares them. Wrap them in your own Zig-named functions and types, so C style stays inside `c.zig` and the wrapper layer.
- **Single-letter names** are acceptable only for tiny scopes (`i`, `x`, `y`) or for `comptime T: type`.
- **Unused or private names** are not prefixed with an underscore. To discard a value, assign it to `_`.

#### Quick example

```zig
const Renderer = @import("Renderer.zig");   // type            -> PascalCase

const max_frames = 3;                       // constant value  -> snake_case

pub const Error = error{ OutOfMemory, DeviceLost }; // error set and values -> PascalCase

const Mode = enum { windowed, fullscreen }; // type PascalCase, values snake_case

pub fn Pool(comptime T: type) type {        // returns a type  -> PascalCase
    return struct { items: []T, count: usize }; // fields -> snake_case
}

pub fn beginFrame(frame_index: usize) !void {} // function camelCase, parameter snake_case
```

## 2. File Layout

### Struct file

Order the contents of a file like this:

```zig
const Window = @This();              // 1. self-alias

const std = @import("std");          // 2. imports: std, third-party, local
const wgpu = @import("wgpu");
const Renderer = @import("Renderer.zig");

handle: *c.GLFWwindow,               // 3. fields
allocator: std.mem.Allocator,

pub const Error = error{ CreateFailed }; // 4. nested types and constants

pub fn init(allocator: std.mem.Allocator) Error!Window {} // 5. init/deinit first,
pub fn deinit(self: *Window) void {}                      //    then the public API

fn helper() void {}                  // 6. private helpers last

test "Window init" {}                // 7. tests at the bottom
```

### Namespace file

No fields. Start with imports, then constants, then public functions, then private helpers, then tests.

### Rules

- One major type per file. Small helper types may be nested inside the owning struct.
- Import the type, not the module, when the file is a struct: `const Window = @import("Window.zig");`.
- Keep imports at the top of the file, never inside functions.

## 3. Project Structure

```
build.zig
build.zig.zon
src/
  main.zig            # thin entry point: set up, run, tear down
  Window.zig
  Renderer.zig
  gpu/
    Gpu.zig           # struct: owns instance/adapter/device
    surface.zig       # namespace: surface helpers
  shaders/
    triangle.wgsl
tests/                # integration tests (when added)
```

- `main.zig` stays thin. Logic lives in the other files so it can be tested and reused.
- A directory groups a subsystem. When a subsystem needs a single public face, add a sibling `name.zig` that re-exports the files in `name/`:
  ```zig
  // gpu.zig
  pub const Gpu = @import("gpu/Gpu.zig");
  pub const surface = @import("gpu/surface.zig");
  ```
  Zig has no `mod.zig` magic, so this explicit re-export file is the idiom.
- Keep nesting shallow. Two levels is usually enough.
- A file can only `@import` files inside its own module root. Set the module root at `src/`, and use `addImport` in `build.zig` to reach anything outside it.

## 4. Dependencies Between Files

- Dependencies point one way, from low-level to high-level: `gpu` → `Renderer` → `main`. Do not create import cycles, even though Zig tolerates them.
- Lower layers know nothing about higher layers. `Gpu` must not import `Renderer`.
- Wrap C libraries once. Put the single `@cImport` in `c.zig`, and expose Zig-friendly structs over it. Other files import `c.zig` and never call `@cImport` themselves.

## 5. Memory and Resource Management

- Take a `std.mem.Allocator` as a parameter. Never use a global allocator.
- Every `init` has a matching `deinit`. `init` returns the value, and `deinit` takes `*T`.
- Store an allocator in a struct only if the struct needs it after `init`.
- Use `errdefer` right after each acquisition so a failed `init` cleans up what it already created.
- Use an arena allocator for data that shares a single lifetime (per-frame or per-load).
- `deinit` releases resources in the reverse order of acquisition.
- Never use a mutex. Share state through atomics and lock-free structures. What must run one call at a time takes turns through zvkpu's `Serial`.

## 6. Errors

- Define small, named error sets per module (`pub const Error = error{...}`) for public APIs.
- Inferred error sets (`!T`) are fine for private helpers.
- Propagate with `try`. Handle with `catch` only where the program can act on the error.
- Do not use `unreachable` or `@panic` for conditions that depend on external input.

## 7. Comptime and Generics

- Generic types are functions returning `type`, written in their own file when non-trivial.
- Prefer plain runtime code. Use `comptime` when it removes duplication or catches errors at compile time, not for cleverness.

## 8. Tests

- Put unit tests at the bottom of the file they cover.
- Name tests by behavior: `test "init fails on zero size"`.
- Run every test in the module from the root file:
  ```zig
  test {
      std.testing.refAllDecls(@This());
  }
  ```
- Tests that need several modules, a GPU, or the filesystem go in `tests/`.
- Use `std.testing.allocator` so leaks fail the test.

## 9. Formatting and Documentation

- Run `zig fmt` before every commit. Formatting is not negotiable or discussed in review.
- Use `///` doc comments on every `pub` declaration. Describe what it does and who owns the returned resources.
- Use `//` comments to explain *why*, not *what*.
- Mark open work with `TODO(name):` and a reason.

## 10. Build

- `build.zig` defines the modules, the executable, and the test and run steps.
- Declare dependencies in `build.zig.zon` with a pinned version/hash.
- Split code into a separate module only when it has its own dependencies, needs reuse, or needs a compiler-enforced boundary. Otherwise keep one module with a clean folder structure.

## 11. Shaders and Assets

- Shaders live in `src/shaders/`, one file per shader, named after what they draw (`triangle.wgsl`).
- Embed them with `@embedFile` so the binary has no runtime path dependency.

## 12. Commits

- Use short, imperative commit subjects with a type prefix, matching the existing history: `Added:`, `Updated:`, `Fixed:`, `Removed:`.
- One logical change per commit.
