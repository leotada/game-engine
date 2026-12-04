# Bindings Rules (`source/bindings/`)

- **Manual `extern(C) nothrow @nogc` only:** never add `bindbc-sdl`, `bindbc-wgpu`, or similar DUB dependencies.
- **C99 signature accuracy:** match upstream headers exactly. Use `const(T)*` for C `const T*` — never `T const*` (enforced by `binding-const-ptr` in `tools/lint.d`). Opaque handles are `alias WGPUFoo = void*`.
- **WGPU enum values:** enums in `bindings/wgpu.d` must match official `webgpu.h` (v29) bit-for-bit; mismatches corrupt GPU state silently.
- **`BindingNotUsed = 0`:** `WGPUBufferBindingType`, `WGPUSamplerBindingType`, `WGPUTextureSampleType`, `WGPUStorageTextureAccess`, etc. have `BindingNotUsed = 0` before `Undefined = 1`. Default sub-structs in `WGPUBindGroupLayoutEntry` must use `BindingNotUsed` (0).
- **Per-frame call counters:** WGPU calls counted per frame (draws, dispatches, pipeline/bind-group/buffer binds, passes, queue writes, object creation) must be declared as `pragma(mangle, "wgpuX") ... wgpuX_(...)` plus an inlined `extern(D)` wrapper `wgpuX` that bumps `wgpuCallStats` (`engine.gpu.frame_stats`).
- **Callbacks:** `extern(C)` callbacks passed to WGPU/SDL3 need `@trusted` if they cast pointers.
