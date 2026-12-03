# AI Agent Instructions — Dawnforge (D game engine)

Commercial-grade 3D game engine in **D**, targeting Bevy Engine (Rust) quality. Build: **DUB** only (no Meson/CMake);
**DMD** for development, **LDC2** for release. GPU: **WGPU-native**, window/input: **SDL3**, both through our own
`extern(C)` bindings. Platform: Linux Wayland (primary), X11 (secondary). ECS: sparse-set SoA with compile-time
variadic templates.

## Finding things — read this first

- **Index: [docs/README.md](docs/README.md)** — task → doc → code routing, `engine.*` module map, and a catalog of
  every doc with its size in tokens and its status. Start there instead of listing or grepping `docs/`.
- **API lookup (`df api`):** build once with `dub build --config=df`, then query public `engine.*` symbols,
  modules, or packages via `./df api <query>` / `./df api --search <sub|q>` (derived from `dmd -X` into
  `.engine/api.json`) instead of reading large source files.
- **Never read a large doc whole.** Get its outline with `grep -n '^##' docs/<doc>.md`, then read only the section
  (Read with `offset`/`limit`). The index flags docs over ~8k tokens.
- **Search by heading:** `grep -rn -i '^#.*<term>' docs/`. **By body:** `grep -rln -i '<term>' docs/`.
- `CHANGELOG.md` (~21k tokens): grep it, never read it whole.
- **Source of truth:** code > guides (`docs/*-guide.md`, `graphics.md`, …) > `CHANGELOG.md` > plans. A plan marked
  Done is history; do not reopen it.

## Critical rules

### Safety

- **Every module starts with `@safe:`** at the top level. Non-negotiable.
- C interop is wrapped in `@trusted` with **minimal scope**: the block holds only the unsafe call, not surrounding logic.
- **DIP1000** is enabled (`-preview=dip1000`). Respect scope/return semantics for pointers.
- Never use `@system` unless absolutely unavoidable; explain why in a comment if you do.

### Bindings

- Bindings are **manual `extern(C) nothrow @nogc`** declarations in `source/bindings/`.
- **Do NOT** add dub dependencies for bindbc-sdl, bindbc-wgpu, or similar. We control our own bindings.
- Match the C header signatures exactly. Use `const(T)*` for C's `const T*` — never `T const*` (not valid D).
- Opaque handles are `alias WGPUFoo = void*`.
- Exception to "declarations only": the WGPU calls counted per frame (draws, dispatches, pipeline / bind group /
  buffer binds, passes, queue writes, object creation) are declared as `pragma(mangle, "wgpuX") ... wgpuX_(...)`
  plus an inlined `extern (D)` wrapper `wgpuX` that bumps `wgpuCallStats` (read through `engine.gpu.frame_stats`).
  Give a new function of those kinds the same treatment.

### Architecture

- **Components are POD structs** — no classes, no inheritance, no GC pointers (`!hasIndirections!T` enforced at compile time).
- **Entities are `uint` IDs** (`EntityId` alias). No entity objects on the heap.
- **Systems are template functions or plain functions** — no interfaces, no virtual dispatch.
- `World!(Components...)` generates one `ComponentStore(T)` per component type at compile time.
- **RAII** for GPU resources — `Handle(T, releaseFn)` from `engine/core/resource.d` or scope guards.

### Code style

- Module declarations match directory structure: `module engine.gpu.context;` for `source/engine/gpu/context.d`.
- Imports use the fully qualified module path (`import engine.core.log;`), never relative imports.
- Package modules (`package.d`) re-export submodules with `public import`.
- Prefer `immutable` for locals that don't change; `const` for function parameters.
- No classes in engine code. Structs only. `@disable this(this)` for move-only types.
- Logging via `engine.core.log` — `info()`, `warn()`, `err()`, `fatal()`. Fatal calls `abort()`.

### GC policy

Two layers; full reference with examples and measured numbers: **[docs/gc-policy.md](docs/gc-policy.md)**.

- **Engine core** (`engine/`): everything called from `pollEvents()` through `endFrame()` must be `@nogc`.
- **Gameplay systems**: GC allowed by default (`string`, `format`, closures); `@nogc` is opt-in.
- **Engine storage is always POD:** wrap every container element type in `Pod!T` (`engine.core.pod`). Use
  `Handle!T` instead of class refs / `T*`, `StringId` instead of `string`, `FrameArena` instead of `format()` /
  `new` for per-frame data.
- `steadygc` (`symgc`) is an optional plug-in collector; stock DMD/LDC + stock GC is the default and all `gc.d`
  hooks no-op there.

### Performance

- Cache locality first: contiguous `T[]`, sparse-set iteration over dense storage.
- No allocations in hot paths: pre-allocate and reuse buffers, no `new` in frame loops.
- Compile-time dispatch: templates over interfaces. No hash maps for component lookup.
- Mesh optimization (`engine.meshopt.pipeline`, `optimizeMesh`) runs at import/load time, never in the frame loop.

### Documentation

- **All documentation, plans, code comments, docstrings and commit messages are in English.**
- **Always keep the Engine documentation up to date — developers and AI agents rely on it to know how to use the engine.**
  Whenever you add, change, or remove an engine feature, public API, CLI/config option, or workflow, update the
  relevant `docs/*.md`, `docs/game-development-guide.md` (if user-facing), docstrings on public symbols, and
  `CHANGELOG.md` (`[Unreleased]`) in the same delivery — never leave docs stale or defer them for later.
- `docs/game-development-guide.md` stays concise and practical (quick start, key options, short example) and links
  to the deep-dive docs.
- **A new doc must be added to the catalog in [docs/README.md](docs/README.md)** (size, status, one-line scope), and
  a plan's status line must be updated in both the plan and the catalog when it changes.

### Workflow

- **Many small, focused local commits — one per feature / sub-step / delivery.** Never bundle unrelated work;
  never push unless asked. Every commit leaves tests green.
- **At every step / phase / milestone, record in ai-memory** what was decided and done (decisions, deviations,
  open items) so later sessions can resume without re-deriving context.

## Build commands

```bash
dub build --config=df                # unified quiet CLI (`./df`)
./df check [module_or_path]          # lint + targeted (or full library) unit tests
./df api <symbol|package|--search q> # public API lookup via dmd -X (.engine/api.json)
dub test --config=library            # all unit tests (set DF_LOG=off to silence logs)
dub run --config=lint                # GC-safe storage lint
dub build --config=editor            # visual editor (dub run --config=editor to run)
dub build --config=player            # standalone game player
dub build --config=player-static --compiler=ldc2 --build=release  # static release player
dub run --config=player -- --headless-frames=600 --assert-no-gc   # zero-GC check (also editor, outdoor)
dub run --config=export -- --target=linux-x86_64 --release --archive  # export release bundle
dub test --config=export             # exporter tests (incl. ldd static verification)
dub run --config=render-check        # GPU pixel checks (--check=<name>; needs a window/GPU)
dub run --config=surface-shadow-check # surface-shader displace animates shadows (needs GPU)
dub build --config=gesc              # dawnforge-gesc chunk tool
dub build --config=texc --compiler=ldc2 --build=release  # dawnforge-texc (PNG → KTX2 BC7/BC5)
dub build --config=animc            # dawnforge-animc (glTF → .ozz skeleton/clips)
dub run --config=outdoor             # OW-3 outdoor demo; also ui-gallery, demo, benchmark
dub build --config=library           # engine as a static library
```

All configs: `grep -n '"name"' dub.json`.

## Recipes

- **New component:** POD struct (`struct Velocity { float x = 0, y = 0, z = 0; }`), add it to the world type
  (`alias GameWorld = World!(Position, Velocity, Sprite);`), consume it from a system function.
- **New GPU resource:** declare the WGPU function in `source/bindings/wgpu.d` (exact C99 signature), wrap it in a
  `@trusted` helper in `engine/gpu/`, clean up with `Handle(T, releaseFn)` or `scope(exit)`.
- **New SDL3 function:** declare it in `source/bindings/sdl3.d` with `extern(C) nothrow @nogc`, wrap it `@trusted`
  in `engine/platform/`.

## Common mistakes to avoid

- **`T const*` in bindings** — D syntax is `const(T)*`.
- **Forgetting `@trusted` on callbacks** — `extern(C)` callbacks passed to WGPU/SDL3 need it if they cast pointers.
- **Returning scope variables** — DIP1000 forbids returning pointers to stack data. Use `return ref` or allocate on the caller's side.
- **Classes for components** — breaks cache locality and involves the GC.
- **Adding bindbc dependencies** — we maintain our own bindings.
- **Wrong WGPU enum values** — enums in `bindings/wgpu.d` **must** match the official
  [`webgpu.h`](https://github.com/webgpu-native/webgpu-headers/blob/main/webgpu.h) exactly; a mismatch corrupts
  data silently (e.g. a wrong `WGPUVertexFormat` makes geometry invisible with no error).
- **Forgetting `BindingNotUsed = 0`** — since webgpu.h v29, `WGPUBufferBindingType`, `WGPUSamplerBindingType`,
  `WGPUTextureSampleType`, `WGPUStorageTextureAccess` and others have `BindingNotUsed = 0` before `Undefined = 1`.
  Default sub-struct values in `WGPUBindGroupLayoutEntry` must use `BindingNotUsed` (0).
- **`string` or class refs in engine storage** — the GC scans every pointer-shaped word; a `string` in a 64 MB
  terrain buffer costs a ~5–9 ms mark pause (measured). Use `StringId` / `Handle!T`; `Pod!T` makes it a build error.
- **`format()` for per-frame labels inside the engine** — allocates on the GC heap. Use `FrameArena.fmt()`.
- **Interning unbounded strings** — `StringTable.intern()` keeps each unique string forever. Intern only bounded
  identifiers; per-frame labels (`"npc_42_t1200"`) belong in `FrameArena`.
- **Enabling `FrameGcScheduler` mid-game** — it triples total pause under sustained allocation. Use `GC.disable()`
  + `GC.collect()` only at scene transitions and loading screens.
- **Returning a struct constructor call from a union-based SIMD struct** — DMD 2.113 segfaults with `-inline` on
  `return V(v * o.v);`. Build the result in a named local (`V r; r.v = ...; return r;`). See
  [docs/dmd-inline-crash.md](docs/dmd-inline-crash.md).
- **Calling the zstd C library or adding a C compression dependency** — compression goes through
  `engine.assets.zstd` (pure-D `vendor/zipd`, `@nogc nothrow`, levels 1..9). Keep that API stable; `chunk_binary.d` depends on it.
- **`std.math` real-precision functions or `std.algorithm.sort` inside `engine.meshopt`** — breaks bit-exactness
  with upstream meshoptimizer. Use `core.stdc.math` and the sorts in `engine.meshopt.internal.sort`.
