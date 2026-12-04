# GPU Subsystem Rules (`source/engine/gpu/`)

- **RAII:** manage GPU resources with `Handle(T, releaseFn)` (`engine.core.resource`) or `scope(exit)` / `@disable this(this)` `destroy()`.
- **Uniform alignment:** every WGSL UBO mirror struct must obey 16-byte std140/std430 alignment and include a compile-time `static assert(StructName.sizeof == EXPECTED_SIZE);`.
- **Headless support:** `GpuContext.createHeadless` and `Renderer` offscreen paths must work when `surface is null` (`NativeSurfaceBackend.none`).
- **Zero-GC frame loop:** all per-frame encode/upload/draw paths must be `@nogc` and avoid `format()` or GC allocations.
- **WGSL validation:** validate shader edits offline before running full renders with `./df shader check [paths...]`.
