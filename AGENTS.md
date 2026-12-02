# AI Agent Instructions — Dawnforge (D game engine)

Dawnforge is a commercial-grade 3D game engine written in **D**, targeting Bevy Engine (Rust) quality. Read this before making any changes.

## Project Identity

- **Language**: D (dlang.org)
- **Build**: DUB (`dub.json`) — no Meson, no CMake
- **Compiler**: DMD for development, LDC2 for release builds
- **GPU**: WGPU-native via `extern(C)` bindings (not bindbc-wgpu)
- **Window/Input**: SDL3 via `extern(C)` bindings (not bindbc-sdl)
- **Platform**: Linux Wayland (primary), X11 (secondary)
- **ECS**: Sparse-set SoA with compile-time variadic templates

## Critical Rules

### Safety

- **Every module starts with `@safe:`** at the top level. This is non-negotiable.
- C interop functions are wrapped in `@trusted` with **minimal scope** — the `@trusted` block should contain only the unsafe call, not surrounding logic.
- **DIP1000** is enabled (`-preview=dip1000`). Respect scope/return semantics for pointers.
- Never use `@system` unless absolutely unavoidable. Explain why in a comment if you do.

### Bindings

- Bindings are **manual `extern(C) nothrow @nogc`** declarations in `source/bindings/`.
- **Do NOT** add dub dependencies for bindbc-sdl, bindbc-wgpu, or similar. We control our own bindings.
- When adding new WGPU/SDL3 functions, match the C header signatures exactly. Use `const(T)*` for C's `const T*` — never `T const*` (not valid D syntax).
- Opaque handles are `alias WGPUFoo = void*`.
- Exception to "declarations only": the WGPU calls counted per frame (draws, dispatches, pipeline / bind group / buffer binds, passes, queue writes, object creation) are declared as `pragma(mangle, "wgpuX") ... wgpuX_(...)` plus an inlined `extern (D)` wrapper `wgpuX` that bumps `wgpuCallStats` (read through `engine.gpu.frame_stats`). Give a new function of those kinds the same treatment.

### Architecture

- **Components are POD structs** — no classes, no inheritance, no GC pointers (`!hasIndirections!T` enforced at compile time).
- **Entities are `uint` IDs** (`EntityId` alias). No entity objects on the heap.
- **Systems are template functions or plain functions** — no interfaces, no virtual dispatch. GC is allowed in gameplay systems (see GC Policy).
- `World!(Components...)` generates one `ComponentStore(T)` per component type at compile time.
- **RAII** for GPU resources — use `Handle(T, releaseFn)` from `engine/core/resource.d` or scope guards.

### Code Style

- Module declarations match directory structure: `module engine.gpu.context;` for `source/engine/gpu/context.d`.
- Imports use the fully qualified module path: `import engine.core.log;`, not relative imports.
- Package modules (`package.d`) re-export submodules with `public import`.
- Prefer `immutable` for local variables that don't change. Use `const` for function parameters.
- No classes in engine code. Structs only. `@disable this(this)` for move-only types.
- Logging via `engine.core.log` — `info()`, `warn()`, `err()`, `fatal()`. Fatal calls `abort()`.

### Documentation & Language

- **All documentation must be written in English.** This applies to all files in `docs/`, architecture documents, roadmaps, implementation plans, code comments, docstrings, and commit messages. Never write documentation or plans in Portuguese or any other language. All existing and future documentation must be maintained in English.
- **Document every change or new feature in the engine's markdown documentation.** Whenever you add a feature or modify existing behavior, update the relevant markdown files in `docs/` (such as `docs/graphics.md`, `docs/editor-guide.md`, `docs/export-guide.md`, `docs/scripting-guide.md`, `docs/README.md`, etc.) and `CHANGELOG.md` as appropriate.
- **Keep the development usage guide (`docs/game-development-guide.md`) concise and practical, linking to deep-dive docs for complex features.** In `docs/game-development-guide.md`, provide a clear, high-level overview of how to use every user-facing or developer-facing feature (quick-start usage, key options, and a short example), and link to the dedicated markdown files in `docs/` (e.g., `docs/graphics.md`, `docs/animation-guide.md`, `docs/scripting-guide.md`, `docs/editor-guide.md`, `docs/export-guide.md`) for in-depth architecture, edge cases, and full reference details.

### Workflow: Commits and Memory

- **Always make multiple small, focused local git commits — one per feature / sub-step / delivery** (never bundle multiple unrelated features or sub-phases into a single giant commit, and never push unless asked). Each commit must leave tests green.
- **At every step / phase / milestone, record in ai-memory what was decided and what was done** (decisions, deviations from the plan, open items), so later sessions can resume without re-deriving context.

### Performance Principles

- **Cache locality first** — contiguous arrays (`T[]`), sparse-set iteration over dense storage.
- **No allocations in hot paths** — pre-allocate, reuse buffers, avoid `new` in frame loops.
- **Compile-time dispatch** — templates over interfaces. The compiler should know exact types.
- **No hash maps for component lookup** — sparse-set gives O(1) with two array reads.
- **Struct-based DOD** keeps the GC out of hot paths — it only sees a handful of root objects.

### GC Policy — Two Layers

The engine uses a two-layer model for GC: strict in the engine core, permissive for gameplay.

| Layer | GC | `@nogc` | Who writes it |
|:---|:---|:---|:---|
| **Engine core** (`engine/`) | Forbidden in frame path | Required on all frame-loop functions | Engine developers |
| **Gameplay / public API** (systems, game logic) | Allowed by default | Opt-in for performance-critical systems | Game developers |

**The boundary is the frame loop.** Everything inside `engine/` called from `pollEvents()` through `endFrame()` must be `@nogc`. Gameplay systems that consume `World.query()` ranges are free to use the GC.

**Component data is always strict:**
- Components must pass `isPod!T` (from `engine.core.pod`) — no slices, strings, delegates, class refs, or pointers to GC memory.
- Use `Pod!T` in every container declaration. It produces a clear compile error with a link to the docs if violated.
- This ensures the GC never scans the dense arrays in `ComponentStore`, even with thousands of entities.
- Dynamic arrays (`T[]`) used for internal ECS storage are GC roots, but their *contents* (POD structs) are never scanned.

**Gameplay system logic is free:**
- Systems are regular functions — they may allocate, use `string`, `format`, dynamic arrays, closures.
- For performance-critical systems, developers can opt into `@nogc` and use pre-allocated buffers.
- This mirrors Unity's model (C++ engine / C# gameplay) but within a single language.

### GC-Safe Primitives (`engine.core`)

Four primitives enforce the two-layer model at compile time. Use them whenever game code needs to store data in engine memory.

#### `Pod!T` / `isPod!T` — `engine.core.pod`

Compile-time gate for engine storage. Fails with a descriptive error if `T` contains any GC-traced indirection.

```d
import engine.core.pod : isPod, Pod;

struct Particle { float x, y, vx, vy; ushort kind; }  // ok
struct Bad { string label; }                           // compile error via Pod!Bad

struct ParticlePool(T) { Pod!T[] data; }  // fails loudly if T is not POD
```

**Rule:** Every array or container that lives in engine memory must use `Pod!T`. This is already enforced in `ComponentStore`; apply it to any new buffer you add.

#### `Handle!T` — `engine.core.handle`

8-byte POD typed reference to an engine-owned resource. Replaces class refs and raw pointers when crossing the gameplay→engine boundary.

```d
import engine.core.handle : Handle;

struct NpcDomain {}
struct SafeNpc { Handle!NpcDomain target; uint hp; }  // POD, no GC cost
```

- `index` + `generation` for use-after-free detection.
- `isNull()` checks `index == 0` (zero-init is null).
- **Rule:** Never store a `class` reference or `T*` in engine storage. Use `Handle!T` instead.

#### `StringId` + `StringTable` — `engine.core.strings`

4-byte POD string identifier. Replaces `string` in engine-owned data structures.

```d
import engine.core.strings : StringId, StringTable;

StringTable strings;                          // one per World / asset system
StringId mat = strings.intern("stone");       // game code can still use string
struct Vertex { float x,y,z; StringId mat; }  // POD — no GC cost per vertex
```

- All character data lives in one `char[]` buffer → the GC traces one root regardless of how many strings are interned.
- Intern stable identifiers (material names, dialog keys, asset paths). Use `FrameArena` for per-frame labels.
- **Rule:** Never store a `string` field in any struct that lives beyond one frame in engine memory.

#### `FrameArena` — `engine.core.arena`

Per-frame bump-pointer allocator for transient POD data and formatted strings. The engine resets it once per frame in `endFrame()`.

```d
import engine.core.arena : FrameArena;

void aiSystem(ref World w, ref FrameArena tmp, float dt) {
    auto scratch  = tmp.alloc!int(64);              // dies at frame end
    auto label    = tmp.fmt("npc=%d hp=%d", id, hp); // no GC allocation
    debugOverlay.draw(label);                        // reads it this frame
}
```

- Only `isPod!T` types may be allocated (enforced at compile time).
- `fmt()` wraps `sformat` — never allocates on the GC heap.
- **Rule:** Prefer `FrameArena` over `format()` / `new` for any string or scratch buffer used inside a single frame.

### Why this matters — measured numbers

Benchmark: 1200 frames, 4096 NPCs, same logical workload, `precise:1` GC.

| metric | class graph + `string` fields | `Pod!T` + `Handle!T` + `StringId` + `FrameArena` |
|---|---|---|
| max GC pause | **7.3 ms** | **1.9 ms** (−74%) |
| total pause | 197.9 ms | 3.8 ms (−98%) |
| max frame | 16.1 ms (stalls at 60Hz) | 8.6 ms (within budget) |
| collections | 40 | 3 |

Full methodology and results: [docs/incremental-gc-research.md](docs/incremental-gc-research.md) §7.5.  
Implementation plan: [docs/gc-safe-architecture-plan.md](docs/gc-safe-architecture-plan.md).

### Optional Plug-in GC: `steadygc` (`symgc`)

The engine ships with `steadygc` (`symgc`) as an **optional, plug-in collector** (`engine/core/gc.d`, `vendor/symgc/`).
- **No custom compiler required:** The engine compiles and runs out-of-the-box with **standard stock DMD** (`/usr/bin/dmd`) and **stock LDC**.
- **Three tiers of operation:**
  1. *Tier 1: Stock DMD / LDC + Stock GC (Default)*: Plain `dub build` and `dub run`. All `gc.d` hooks gracefully no-op.
  2. *Tier 2: Stock DMD / LDC + SteadyGC*: Run with `--DRT-gcopt=gc:sdcq`. SteadyGC runs concurrent sweeping without compiler barriers (~1.1–1.3 ms pause).
  3. *Tier 3: Custom Compiler + SteadyGC*: `dub build --config=player-symgc` or `benchmark-symgc`. Uses `-preview=gcbarrier` (DMD) / `-gc-card-marking` (LDC) to achieve 0.09–0.13 ms p99 pauses.
- **Graceful fallback:** All `gc.d` functions check `gcIsSteadyGcActive()`. Under stock GC, `gcStepFrameSlack`, `gcDefragment`, `gcExcludeCurrentThread`, and `gcBarrierRange` are safe, instant no-ops.
- Full architecture: [docs/symgc-multiplatform-integration.md](docs/symgc-multiplatform-integration.md).

## Directory Structure

```
source/
├── bindings/           # extern(C) declarations for C libraries
│   ├── sdl3.d          # SDL3 (window, events, input, Wayland properties, surfaces, I/O, audio)
│   ├── sdl3_image.d    # SDL3_image (StaticSDLDeps + lazy SDL_LoadObject loader)
│   ├── sdl3_ttf.d      # SDL3_ttf (FreeType 2 SDF/bitmap/kerning, static + dynamic)
│   ├── wgpu.d          # WGPU-native (GPU API based on webgpu.h + Emscripten canvas)
│   └── package.d       # Re-exports
├── engine/             # Core engine modules
│   ├── app.d           # Application framework (window + GPU + input + App.run loop)
│   ├── package.d       # Top-level re-export: `import engine;`
│   ├── assets/         # Disk-to-engine loaders
│   │   ├── image.d     # SDL3_image RGBA8 decoder (PNG/JPG/WEBP/QOI/SVG/TGA/BMP)
│   │   ├── bmp.d       # Uncompressed 24/32-bpp BMP decoder → Texture
│   │   └── gltf.d      # glTF 2.0 mesh + OpenPBR material loader → TexMesh / Texture
│   ├── audio/          # SDL3-backed audio (AudioEngine, AudioClip)
│   │   └── engine.d
│   ├── core/           # Logging, RAII handles, GC-safe primitives
   │   ├── pod.d       # isPod!T / Pod!T — compile-time POD enforcement for engine storage
   │   ├── handle.d    # Handle!T — typed generational handle (replaces class refs)
   │   ├── strings.d   # StringId + StringTable — interned strings for engine storage
   │   └── arena.d     # FrameArena — per-frame bump allocator, reset in endFrame()
│   ├── devtools/       # In-engine developer tooling
│   │   ├── gizmos.d    # Immediate-mode 3D line primitives (lineList, overlay depth)
│   │   └── overlay.d   # Structured FPS + label overlay atop TextRenderer
│   ├── ecs/            # Sparse-set ComponentStore, World template, SceneWorld
│   ├── gpu/            # WGPU context, renderer, pipelines, buffers, shaders, text, shadow
│   ├── graphics/       # High-level mesh, texture, material, 2D SpriteRenderer/Camera2D types
│   ├── meshopt/        # Import-time mesh processing (pure-D meshoptimizer)
│   ├── hotreload/      # Inotify file watcher, build runner, dynamic module loader, state migration
│   ├── math/           # Vec2/3/4, Mat4 (perspective, ortho, lookAt, transforms)
│   ├── platform/       # SDL3 window wrapper, input state
│   ├── project/        # project.json, AssetDatabase (128-bit GUIDs + .meta sidecars)
│   ├── reflect/        # Compile-time reflection, UDAs (@component, @export_), TypeRegistry, serialize
│   ├── scene/          # Camera, controllers, scene graph, scene_file v2, prefab.d, streamer.d, pipeline_warmup.d (PipelineWarmup, on-demand pipeline reports), GESC chunks (chunk_binary.d, chunk_binary_nogc.d, chunk_components.d)
│   ├── script/         # ScriptContext, module_entry.d, scripting API
│   ├── terrain/        # Chunked heightmap terrain: data, generation, splat layers, renderer, Box3D colliders
│   └── ui/             # Retained-mode UI: tree, flexbox, SDF font atlas, widgets, docking system
├── editor/             # Visual editor application (Unity/Godot style)
│   ├── main.d          # Editor entrypoint
│   ├── editor_app.d    # Main loop, dock, top menus, play toolbar
│   ├── play_mode.d     # Non-destructive Play/Pause/Step mode
│   ├── build_export.d  # Standalone player export pipeline
│   ├── shortcuts.d     # Shortcuts and keyboard bindings
│   └── panels/         # Hierarchy, Inspector, Scene View, Game View, Console, Project
tools/
├── build_sdl3_deps.sh  # Build static SDL3, SDL3_image, SDL3_ttf, FreeType libs per target
├── export_main.d       # CLI multiplatform game release exporter (`--config=export`)
├── lint.d              # GC-safe storage lint
├── gesc_main.d         # `dawnforge-gesc` CLI for `.gesc` chunks (`--config=gesc`; vendor/zipd = pure-D zstd codec)
├── web/shell.html      # Emscripten WebGPU HTML shell template
├── web/engine_web.js   # Emscripten JS library (JSPI frame pacing)
└── player/             # Standalone player entrypoint (player_main.d)
└── demo/               # Executable demos
    ├── main.d          # Clear-screen demo
    ├── benchmark.d     # 3D benchmark (1000 cubes, instanced, FPS overlay)
    ├── game.d          # Crystal Collector gameplay demo
    ├── showcase.d      # Solar system (scene graph + textured materials)
    ├── outdoor.d       # OW-3 outdoor demo (terrain, CSM, fog, sky, weather, decals)
    └── ui_gallery.d    # Retained UI widgets and docking gallery
```

## Build Commands

```bash
dub build --config=editor            # Dawnforge visual editor (Unity/Godot style)
dub run --config=editor              # Run Dawnforge visual editor
dub run --config=editor -- --headless-frames=600 --assert-no-gc # Assert zero GC allocations in editor loop
dub build --config=player            # Build standalone game player
dub build --config=player-static --compiler=ldc2 --build=release # Build statically linked release player
dub run --config=player -- --headless-frames=600 --assert-no-gc # Assert zero GC allocations in player loop
dub run --config=export -- --target=linux-x86_64 --release --archive # Export release bundle
dub test --config=export             # Run exporter unit tests (incl. ldd static verification)
dub run --config=outdoor -- --headless-frames=600 --assert-no-gc # OW-3 outdoor scene (terrain, sky, decals)
dub run --config=ui-gallery          # UI widget & docking testbed
dub run --config=lint                # Run GC-safe storage lint
dub build --config=gesc              # Build the `dawnforge-gesc` chunk tool (debug or release)
dub build --config=texc --compiler=ldc2 --build=release # Build the `dawnforge-texc` texture compressor (PNG → KTX2 BC7/BC5)
dub run --config=render-check        # GPU pixel checks of the renderer (--check=<name>; needs a window/GPU)
dub run --config=surface-shadow-check # GPU check: surface-shader displace animates shadows (needs a window/GPU)
dub test --config=library            # Run all unit tests
dub build --config=demo              # Debug build (clear-screen demo)
dub build --config=benchmark         # Debug build (3D benchmark)
dub build --config=library           # Build as static library
```

## Adding New Components

1. Define a POD struct (no classes, no pointers to GC memory):
   ```d
   struct Velocity { float x = 0, y = 0, z = 0; }
   ```
2. Add to your World type:
   ```d
   alias GameWorld = World!(Position, Velocity, Sprite);
   ```
3. Use in systems:
   ```d
   void moveSystem(W)(ref W world, float dt) {
       // iterate entities with both Position and Velocity
   }
   ```

## Adding New GPU Resources

1. Add the WGPU function declaration to `source/bindings/wgpu.d` matching the C99 signature.
2. Wrap in a `@trusted` helper in the appropriate `engine/gpu/` module.
3. Use `Handle(T, releaseFn)` or `scope(exit)` for cleanup.

## Adding New SDL3 Functions

1. Add the function signature to `source/bindings/sdl3.d` with `extern(C) nothrow @nogc`.
2. Use `@trusted` wrappers in `engine/platform/` modules.

## Mesh Processing

Use `engine.meshopt.pipeline` (`optimizeMesh`) at import or load time. Never call mesh optimization or simplification from the frame loop (`pollEvents` through `endFrame`).

## Common Mistakes to Avoid

- **Using `T const*` in bindings** — D syntax is `const(T)*`. The C-style postfix `const` doesn't compile.
- **Forgetting `@trusted` on callbacks** — `extern(C)` callbacks passed to WGPU/SDL3 need `@trusted` if they do pointer casts.
- **Returning scope variables** — DIP1000 forbids returning pointers to stack-allocated data. Use `return ref` or allocate on the caller's side.
- **Using classes for components** — breaks cache locality and involves GC. Components must be structs.
- **Adding bindbc dependencies** — we maintain our own bindings. Don't add third-party binding packages to dub.json.
- **Wrong WGPU enum values** — enum values in `bindings/wgpu.d` **must** match the official `webgpu.h` header exactly. Always cross-reference `https://github.com/webgpu-native/webgpu-headers/blob/main/webgpu.h` when adding or modifying enums. Mismatched values cause silent data corruption (e.g., wrong `WGPUVertexFormat` makes geometry invisible with no errors).
- **Forgetting `BindingNotUsed = 0`** — since webgpu.h v29, many enums (e.g., `WGPUBufferBindingType`, `WGPUSamplerBindingType`, `WGPUTextureSampleType`, `WGPUStorageTextureAccess`) have `BindingNotUsed = 0` before `Undefined = 1`. Default init values for sub-structs in `WGPUBindGroupLayoutEntry` must use `BindingNotUsed` (0), not `Undefined` (1).
- **Putting `string` or class refs in engine storage** — the GC must scan every pointer-shaped word in every block. A `struct Vertex { string material; }` in a 64 MB terrain buffer forces a ~5–9 ms mark pause per collection (measured). Use `StringId` for material names and `Handle!T` for cross-references. The bad pattern is now a build error via `Pod!T`.
- **Using `format()` for per-frame labels inside the engine** — `format()` allocates on the GC heap. In hot frame paths use `FrameArena.fmt()` which writes into a pre-allocated scratch buffer and is reset at frame end.
- **Intern-ing unbounded strings** — `StringTable.intern()` is O(1) for repeated strings but stores each unique string permanently. Only intern identifiers with bounded cardinality (material names, asset paths, dialog keys). Per-frame computed labels (e.g., `"npc_42_t1200"`) belong in `FrameArena`, not the interner.
- **Enabling `FrameGcScheduler` mid-game** — benchmarks proved the frame-budgeted GC scheduler triples total pause under sustained allocation pressure. Use `GC.disable()` + `GC.collect()` only at explicit scene transitions and loading screens, where the heap is cold and slack is real.
- **Returning a struct constructor call from a union-based SIMD struct** — DMD 2.113 segfaults with `-inline` (release builds) on `return V(v * o.v);` patterns. Build the result in a named local (`V r; r.v = ...; return r;`). Reproducer and details: [docs/dmd-inline-crash.md](docs/dmd-inline-crash.md).
- **Calling the zstd C library or adding a C compression dependency** — compression goes through `engine.assets.zstd` (pure-D `vendor/zipd`, `@nogc nothrow`, levels 1..9). Keep that API stable; `chunk_binary.d` depends on it.
- **Using `std.math` real-precision functions or `std.algorithm.sort` inside `engine.meshopt`** — breaks bit-exactness with upstream meshoptimizer. Use `core.stdc.math` and the sorts in `engine.meshopt.internal.sort`.
