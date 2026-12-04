# Plan: AI-Native, Code-First Engine Architecture

> **Status:** done (AI-0..AI-8) · Priority: high · See [roadmap.md](roadmap.md)

## Objective

Evolve Dawnforge into a **code-first, agentic-programming-first** 3D game engine engineered for autonomous AI coding agents with **minimum token cost** and **zero MCP dependency**. The visual scene editor (`source/editor/`, `engine.editor.*`) is explicitly demoted to a secondary, optional consumer built on top of the engine runtime rather than owning runtime types or workflows.

Core goals:

- **Zero MCP overhead:** All discovery, validation, simulation, inspection, and optional live debugging run through one fast, quiet CLI (`df` / `dawnforge-cli`) and plain files — zero persistent JSON tool-schema tax in agent context windows, zero protocol lock-in.
- **Compiler-derived API discovery:** Agents query public engine APIs from compiler-generated metadata (`dmd -X`) in ~100–300 tokens instead of reading 1,500–3,900 line source files.
- **Text-first verification before vision:** A deterministic headless simulation runner (`df sim`) paired with a **Textual World Oracle** surfaces frustum visibility, screen coverage, physics/spatial anomalies, GC bytes, and render stats in ~200–400 tokens of text; low-resolution screenshots / multi-view contact sheets are generated only when visual judgement is needed.
- **Single canonical code-first runtime:** Games use one clean runtime facade (`engine.runtime`) with zero imports from `engine.editor.*`, plus a fluent D builder API (`WorldBuilder`) for code/procedural levels and a token-efficient KDL scene format (`*.dfscene`) for declarative scenes and deterministic future editor round-trips.
- **Zero-noise feedback loops & automated guardrails:** Rules move out of prose prompts into `tools/lint.d` and `df check` (1-line stdout on pass; exact `file:line: message` on failure).
- **Preserve Dawnforge invariants:** `@safe:`, DIP1000, `@nogc` frame path (`Pod!T`, `Handle!T`, `StringId`, `FrameArena`), manual C bindings, and pure DUB/DMD/LDC builds remain intact.

## Current State

Verified repository facts this plan builds on and fixes:

- **Strong foundations already present:**
  - Fast D compilation (DMD 2.114.0 dev, LDC2 release) with compile-time `@safe`, DIP1000, and `!hasIndirections!T` / `Pod!T` checks.
  - [docs/README.md](README.md) task-routing index with `~tok` sizes and [AGENTS.md](../AGENTS.md).
  - Static GC-safety linter in [`tools/lint.d`](../tools/lint.d) (`dub run --config=lint`).
  - Reflection UDAs and runtime descriptors (`FieldKind`, `FieldAttrs`, `TypeRegistry`) in [`source/engine/reflect/descriptor.d`](../source/engine/reflect/descriptor.d) and [`serialize.d`](../source/engine/reflect/serialize.d).
  - Headless physics + `--assert-no-gc` runner in [`tools/player/player_main.d`](../tools/player/player_main.d), GPU capture (`requestCapture` / `readCapture`) in [`source/engine/gpu/renderer.d`](../source/engine/gpu/renderer.d#L717-L817), and pixel regression suite in [`source/demo/render_check.d`](../source/demo/render_check.d).
  - WGSL `#include` preprocessor in [`source/engine/hotreload/shader_source.d`](../source/engine/hotreload/shader_source.d), Euler/Quat conversion (`Quat.fromEulerYXZ` / `toEulerYXZ`) in [`source/engine/math/quat.d`](../source/engine/math/quat.d#L27-L36), procedural `MeshData` shapes in [`source/engine/graphics/shapes.d`](../source/engine/graphics/shapes.d), and `LogLevel` filtering (`setLogLevel`) in [`source/engine/core/log.d`](../source/engine/core/log.d#L36-L38).
- **Current token-cost & agentic bottlenecks (exact paths):**
  1. **Editor leaks into game runtime:** [`tools/player/player_main.d`](../tools/player/player_main.d#L12-L26) imports 8 modules from `engine.editor.*` (`components`, `demo_level`, `light_panel`, `physics_panel`, `physics_sim`, `scene_load`, `selection`, `scene_renderer`). Core runtime types (`Name`, `Parent`, `Visual`, `MaterialOverride`, `PhysicsBody`, `Camera3D`, `SceneRenderer`, `PhysicsSimSession`) live in [`source/engine/editor/`](../source/engine/editor/).
  2. **Boilerplate to start a code-first game:** [`examples/external-game/source/app.d`](../examples/external-game/source/app.d) requires ~96 lines of manual GPU/IBL/Sampler/Texture/Material/Light/loop wiring just to render one sphere, with no integrated `SceneWorld`, physics, or headless oracle.
  3. **No headless GPU path:** [`GpuContext.create`](../source/engine/gpu/context.d#L25-L92) fatals on `NativeSurfaceBackend.none`, and [`Renderer.resolvePost`](../source/engine/gpu/renderer.d#L602-L633) / [`endFrame`](../source/engine/gpu/renderer.d#L704-L708) unconditionally call `wgpuSurfaceGetCurrentTexture` / `wgpuSurfacePresent`. Even `--headless-frames --render` opens an OS window.
  4. **No offline WGSL validation:** [`source/engine/gpu/shader.d`](../source/engine/gpu/shader.d) requires a live windowed device; [`source/bindings/wgpu.d`](../source/bindings/wgpu.d) has `WGPUUncapturedErrorCallbackInfo` (line 692) but lacks `wgpuDevicePushErrorScope` / `wgpuDevicePopErrorScope`.
  5. **No deterministic RNG or synthetic input playback:** [`source/engine/core/`](../source/engine/core/) has no seeded PRNG module; [`InputState`](../source/engine/platform/input.d#L99-L280) only consumes `SDL_Event` structs and has no synthetic injection or `.inputs` replay script.
  6. **LLM-hostile scene authoring format:** [`source/engine/scene/scene_file.d`](../source/engine/scene/scene_file.d) writes single-line minified JSON with integer string-table indices (`"name": 0`, `"asset": 1`), raw `[x,y,z,w]` quaternions, and repeated defaults (see [`assets/scenes/arena_01.scene.json`](../assets/scenes/arena_01.scene.json)).
  7. **Oversized files & docs burn read tokens:** `source/demo/render_check.d` (5,178 lines), `source/engine/scene/scene3d_textured.d` (3,891 lines), `source/engine/assets/gltf.d` (2,070 lines), `source/engine/scene/streamer.d` (1,569 lines), `source/engine/scene/scene_file.d` (1,569 lines), `docs/graphics.md` (~30k tok), `docs/game-development-guide.md` (~15k tok), and root `AGENTS.md` (~2.5k tok paid on every turn).
  8. **Sparse prototyping presets:** [`source/engine/graphics/material_presets.d`](../source/engine/graphics/material_presets.d) only exposes 4 stone/water presets, and there are no lighting presets or architectural primitives (`stairs`, `ramp`, `hollowRoom`, `beveledBox`).
  9. **Verbose build/test output:** [`dub.json`](../dub.json) exposes ~35 configs whose raw DUB/DMD/SDL/WGPU banners consume context tokens on every test iteration.

## Out of Scope

- Implementing an MCP server (explicitly rejected: CLI + files achieves lower token overhead and universal compatibility).
- New visual editor panels, editor UX work, or removing the existing editor (the editor remains intact via thin re-export shims, treated as a secondary consumer).
- Replacing DUB, DMD, LDC2, WGPU-native, or SDL3, or adding external C/C++ dependencies or bindbc packages.
- Embedding LLM/AI inference SDKs or network calls inside the engine runtime.
- Breaking `.gesc` binary world chunk compatibility ([chunk-format.md](chunk-format.md)) or dropping read support for `*.scene.json` v1/v2.

## Dependencies

- No external packages or third-party C libraries are required.
- Phase ordering and dependencies:

```text
AI-0 (df CLI + dmd -X API index) ──┐
AI-1 (engine.runtime decoupling)  ─┼──► AI-4 (df sim + World Oracle) ──► AI-8 (optional df live IPC)
AI-2 (KDL .dfscene + validation)  ─┤
AI-3 (Headless GPU + RNG + Input) ─┘
AI-5 (Procedural shapes + presets)  ── independent after AI-1 (optional tie-in to AI-2 material presets)
AI-6 (Lint expansion)               ── independent; `no-editor-in-runtime` activates right after AI-1
AI-7 (God-file splits + Golden Ex.) ── after AI-1, AI-2, AI-4 (Golden Examples exercise the new runtime)
```

Phases `AI-0`, `AI-1`, `AI-2`, and `AI-3` are largely independent and can be executed sequentially or delegated to parallel agents working in isolated branches/worktrees.

## Architectural Principles

Every phase must obey these invariants:

1. **CLI over MCP:** Every capability is a subcommand of `df` (`dub build --config=df`, fast pure-D binary) with `--json` optional and concise plain text default.
2. **Silence on success, coordinates on failure:** `df check`, `df shader check`, `df scene validate`, and `df sim` print **1 summary line** on success and only `path:line: [code] message` lines on failure.
3. **Compiler is the single source of truth:** API docs (`df api`) come from `dmd -X`; scene component validation rules come from `engine.reflect`; architecture rules come from `tools/lint.d`. No manually maintained duplicate docs that drift.
4. **Text before pixels:** Spatial/physics/camera/render diagnostics always come out as compact text (<500 tokens). PNG capture is opt-in, defaults to compact resolution (`512x288`), and supports 2×2 contact sheets.
5. **Zero-GC frame path preserved:** All new runtime modules (`engine.runtime.*`, `engine.core.rng`, `InputState` injection, headless capture except readback allocation) stay `@safe:` and `@nogc` on the frame loop, verified by `--assert-no-gc`.
6. **Backward compatibility for existing engine tools:** `source/engine/editor/*.d` re-exports moved symbols from `engine.runtime.*`; `scene_file.d` continues reading v1 and v2 scenes; `.gesc` continues working unchanged.

---

## Phases

### Phase AI-0: Unified Quiet CLI (`df`) & Compiler-Driven API Index (`dmd -X`)

**Goal:** Cut agent context spend on codebase navigation and build/test loops by 70–90% via a single fast CLI binary (`df`) and an automatic public-API lookup index derived from DMD's JSON AST output.

**Files to create / modify:**

- Create `tools/df/main.d` — argument dispatcher (`check`, `api`, `scene`, `shader`, `sim`, `asset`, `live`, `help`).
- Create `tools/df/check.d` — quiet build + filtered unittest + lint runner.
- Create `tools/df/api_index.d` — `dmd -X` driver, `.engine/api.json` cache manager, compact query formatter.
- Create `tools/df/util.d` — process runner, stdout/stderr capture, compact error extractor (`file(line,col): Error:` → `file:line: message`), timing helper.
- Modify [`dub.json`](../dub.json) — add `"df"` configuration (`targetName: "df"`, `libs: []`, `versions: ["NoSDL", "NoWGPU"]`, `sourcePaths: ["tools/df"]`, `importPaths: ["tools/df", "source"]`).
- Modify [`source/engine/core/log.d`](../source/engine/core/log.d) — add `initLogLevelFromEnv()` (reads `DF_LOG=trace|info|warn|err|off`; default remains `info`) and call it at engine startup so CLI invocations can silence info banners cleanly.

**Design & CLI contract:**

1. **`df api <query> [--rebuild] [--full] [--json]`**
   - Generates `.engine/api.json` via:
     ```bash
     dmd -X -o- -Xf=.engine/api.json -Isource -Ivendor/zipd -Jassets/shaders <source/engine/**/*.d>
     ```
     (Check max mtime across `source/engine/**/*.d` vs `.engine/api.json` and only rebuild when stale, or on `--rebuild`. Add `.engine/api.json` to `.gitignore`.)
   - Query modes:
     - `df api` (no args): lists all `engine.*` packages with 1-line descriptions (~250 tokens).
     - `df api engine.physics`: lists modules in package + exported struct/enum/function names.
     - `df api engine.graphics.material` or `df api MaterialParams`: prints exact public struct fields (with types and default initializers), public methods (signature + attributes like `@nogc nothrow`), enums (member names + values), and first sentence of doc comment. Private/package members and unittest blocks are omitted.
     - `df api --search <substring>`: fuzzy/substring symbol search across all public engine symbols, capped at 25 matches (`module.Symbol (kind) — file:line`).
   - Output budget target: **50–300 tokens** per query.

2. **`df check [module_or_path] [--lint-only] [--all] [--json]`**
   - Default (no args): builds/runs `dawnforge-lint` (rebuilding only if `tools/lint.d` is newer than binary) + runs `dub test --config=library --quiet` (suppressing DUB fetch/build chatter).
   - With `module_or_path` (e.g. `df check engine.math.quat` or `df check source/engine/core/rng.d`): compiles and runs **only that module's unittests** via `dmd -unittest -main -i -preview=dip1000 -Isource -Ivendor/zipd -Jassets/shaders -version=NoSDL -version=NoWGPU` when the module has no native link deps, falling back to `dub test --config=library` otherwise. Cuts edit-test cycle from ~6–10s to <1.5s.
   - Output contract:
     - Success: `ok: <scope> (<N> tests, lint clean, <T>s)` (1 line, exit 0).
     - Failure: only normalized `path:line: message` lines + failing assertion stack frame (exit 1).

**Implementation steps:**

1. Add `DF_LOG` env parsing in `source/engine/core/log.d` (with `LogLevel.off` above `fatal`, or `silent` flag suppressing stderr while keeping `fatal` abort).
2. Implement `tools/df/util.d` with `runProcess` returning `(exitCode, stdout, stderr, elapsedMs)` and DMD error-line normalizer.
3. Implement `tools/df/api_index.d`: walk `source/engine/` (skipping `*.c` and tests), invoke `dmd -X -o- -Xf=.engine/api.json`, parse with `std.json`, filter `protection == "public"` (or omitted, which is public in D), format compact signatures with `file:line`.
4. Implement `tools/df/check.d` and `tools/df/main.d`, register `"df"` config in `dub.json`.
5. Add unit tests for the `dmd -X` JSON formatter and error-line parser.

**Verification:**

- `dub build --config=df` succeeds in <2s with zero native link dependencies.
- `./df api MaterialParams` prints `MaterialParams` fields + file/line in <300 tokens.
- `./df check engine.math.quat` passes with 1-line output.
- Deliberately introducing a syntax error in a scratch test produces compact `path:line: message` output with exit code 1.

**Definition of Done:** `df` builds standalone without SDL/WGPU, `df api` answers public symbol queries from `dmd -X` in <300 tokens, and `df check` executes targeted tests + lint with single-line output on pass.

---

### Phase AI-1: Canonical Code-First Runtime (`engine.runtime`) & Editor Decoupling

**Goal:** Establish `engine.runtime` as the single canonical way to build and run games in code, completely removing `engine.editor.*` from game/player dependency graphs while keeping the visual editor compiling through thin re-export shims.

**Files to create / modify:**

- Create `source/engine/runtime/package.d` — single ergonomic re-export (`import engine.runtime;`).
- Create `source/engine/runtime/components.d` — move `noParent`, `Name`, `Parent`, `MeshAssetDomain`, `VisualKind`, `Visual`, `MaterialOverride`, `PhysicsMotion`, `PhysicsShapeKind`, `PhysicsBody`, `PhysicsValidation`, `Camera3D`, `ReflectionProbe`, `MAX_REFLECTION_PROBES`, `worldMatrix`, and validation helpers from [`source/engine/editor/components.d`](../source/engine/editor/components.d).
- Create `source/engine/runtime/lighting.d` — move `SceneLightSettings`, `packLightsFromWorld`, `applyCascadeSettings` from [`source/engine/editor/light_panel.d`](../source/engine/editor/light_panel.d) (leaving ImGui/UI panel code in `engine.editor.light_panel`).
- Create `source/engine/runtime/scene_load.d` — move `loadSceneIntoWorld`, `loadSceneGravity`, `saveWorldToSceneFile` (or runtime loader helpers) from [`source/engine/editor/scene_load.d`](../source/engine/editor/scene_load.d).
- Create `source/engine/runtime/physics_sim.d` — move `PhysicsSimSession`, `TransformSnapshot`, `PhysicsAssetGeometry`, `PhysicsAssetResolver`, `makeAssetResolver` from [`source/engine/editor/physics_sim.d`](../source/engine/editor/physics_sim.d) and [`source/engine/editor/physics_panel.d`](../source/engine/editor/physics_panel.d).
- Create `source/engine/runtime/scene_renderer.d` — move `SceneRenderer`, `lightSetIsEmpty`, `defaultSunLight`, `overrideTint`, `findCurrentCamera`, `sceneCameraToGpu` from [`source/engine/editor/scene_renderer.d`](../source/engine/editor/scene_renderer.d) and [`source/engine/editor/demo_level.d`](../source/engine/editor/demo_level.d).
- Create `source/engine/runtime/builder.d` — fluent code-first ECS entity/scene builder (`WorldBuilder` / `EntityBuilder`); `spawn(name, string file = __FILE__, uint line = __LINE__)` optionally records dev-build source provenance (`SourceOrigin` POD component with interned `StringId` file + `uint line`) for the World Oracle (AI-4).
- Create `source/engine/runtime/game_app.d` — high-level `GameApp` struct wrapping `App` (windowed or headless), `SceneWorld`, `PhysicsWorld`, `PhysicsSimSession`, `SceneRenderer`, `SceneLightSettings`, `WorldStreamer`, `GameClock`, `AssetHotReloader`, and `TunableRegistry`.
- Modify `source/engine/editor/{components,light_panel,scene_load,physics_sim,physics_panel,scene_renderer,demo_level}.d` — replace moved definitions with `public import engine.runtime.*` so `dub build --config=editor` compiles with zero behavioral changes.
- Modify [`tools/player/player_main.d`](../tools/player/player_main.d) and [`examples/external-game/source/app.d`](../examples/external-game/source/app.d) — migrate to `engine.runtime` (zero `engine.editor.*` imports).

**API design (`engine.runtime.game_app` & `engine.runtime.builder`):**

```d
module engine.runtime.game_app;

struct GameConfig {
    string title = "Dawnforge Game";
    uint width = 1280;
    uint height = 720;
    bool headless = false;       // true = no SDL window (uses headless GpuContext in AI-3)
    bool enableGpu = true;       // false = pure CPU/physics headless simulation
    bool enablePhysics = true;
    bool enableWater = false;
    bool hotReload = false;
    float fixedDt = 1.0f / 60.0f;
    ulong rngSeed = 0x9E37_79B9_7F4A_7C15UL;
    string initialScene;         // optional *.dfscene or legacy *.scene.json
}

struct GameApp {
    SceneWorld world;
    PhysicsWorld physics;
    PhysicsSimSession sim;
    SceneLightSettings lights;
    // GPU/window handles active only when enableGpu == true
    // Fixed-step accumulator, deterministic Rng (AI-3), optional InputScript (AI-3)

    static GameApp create(GameConfig cfg);
    void loadScene(string path);
    void stepFixed(float dt);                          // deterministic single physics + system step
    void stepFrame(float dt, scope void delegate(ref GameApp, float) onUpdate = null);
    void run(scope void delegate(ref GameApp, float) onFixedUpdate = null,
             scope void delegate(ref GameApp, float) onUpdate = null);
    void destroy();
}
```

And the fluent code-first builder (`engine.runtime.builder`):

```d
auto b = worldBuilder(game.world);
b.spawn("floor")
    .at(0, -0.5f, 0)
    .cube(10, 0.5f, 10)
    .materialColor(0.35f, 0.37f, 0.40f, roughness: 0.85f)
    .staticBox();

b.spawn("hero")
    .at(0, 2.0f, 0)
    .rotDeg(0, 45, 0)
    .sphere(0.5f)
    .materialPreset("brushed_steel") // wired in AI-5; falls back to color before AI-5
    .dynamicSphere(mass: 1.5f);

b.spawnCamera("main_cam")
    .at(0, 4, 9)
    .lookAt(0, 0.5f, 0)
    .fovDeg(55)
    .current();

b.spawnDirLight("sun")
    .direction(0.4f, 1.0f, 0.3f)
    .intensity(2.5f)
    .shadows(true);
```

**Implementation steps:**

1. Move POD components and pure helpers first (`components.d`, `lighting.d`) and re-export from `engine.editor.*`; verify `dub test --config=library` and `dub build --config=editor`.
2. Move `scene_load.d`, `physics_sim.d`, `scene_renderer.d` and re-export from `engine.editor.*`; ensure `noSelection` sentinel lives in `engine.ecs.store` or `engine.runtime.components` (alias `noEntity = EntityId.max`).
3. Implement `engine.runtime.builder` with unit tests verifying spawned components, parent-child links, and Euler-to-Quat conversion.
4. Implement `engine.runtime.game_app` supporting `enableGpu = false` (CPU headless) and `enableGpu = true` (windowed; headless GPU hooks in AI-3).
5. Refactor `tools/player/player_main.d` to use `GameApp` (dropping all `engine.editor.*` imports) and update `examples/external-game/source/app.d` to a concise ~45-line `GameApp` + `worldBuilder` example.

**Verification:**

- `grep -rn "engine\.editor" tools/player/ examples/external-game/ source/engine/runtime/` returns **0 matches**.
- `dub test --config=library`, `dub build --config=editor`, `dub run --config=player -- --headless-frames=60 --assert-no-gc`, and `dub build --root=examples/external-game` all pass.

**Definition of Done:** `engine.runtime` owns all runtime scene/physics/rendering/builder APIs, `tools/player` and `examples/external-game` have zero `engine.editor.*` imports, and `editor` builds cleanly importing `engine.runtime.*` directly (shims removed).

---

### Phase AI-2: KDL Scene Format (`*.dfscene`) & Reflection-Driven Validation

> **Implementation note (`AI-2`):** During delivery (`8b552b8`, `ea2506a`), legacy `*.scene.json` read dispatch in `loadSceneFile` was intentionally removed in favor of KDL-only `*.dfscene` parsing, and `tools/df/scene_cmd.d` implemented `validate`, `fmt`, and `schema` (omitting `upgrade`).

**Goal:** Replace minified, string-table-indexed, quaternion-only `*.scene.json` authoring with a **strict KDL subset (`*.dfscene`)** that cuts scene token cost by ~45–50% vs JSON, eliminates trailing-comma `edit_file` failures, supports `//` comments and nested hierarchy, preserves exact `file:line:col` source locations, and guarantees deterministic round-trips for the future visual editor without requiring a D parser.

**Files to create / modify:**

- Create `source/engine/scene/kdl.d` — minimal pure-D `@safe` tokenizer + AST parser/writer (~300–350 lines, zero external deps) for the strict KDL subset (nodes, positional args, `key=value` properties, `(x, y, z)` vector tuples, nested `{ ... }` blocks, `"..."` strings, `//` comments), storing `SourceSpan(uint line, uint col)` on every node and property.
- Create `source/engine/scene/scene_kdl.d` — maps `KdlDocument` ↔ `SceneFile` (`parseSceneKdl`, `sceneToKdl`, with defaults omitted and Euler `rot=(pitch, yaw, roll)` via `Quat.fromEulerYXZ`), plus `SourceSpan` table per entity for diagnostics and the World Oracle (AI-4).
- Modify [`source/engine/scene/scene_file.d`](../source/engine/scene/scene_file.d) — dispatch `loadSceneFile(path)` by extension/content (`*.dfscene` → `parseSceneKdl`, `*.scene.json` → legacy v1/v2 JSON parser); add `string preset` to `SceneMaterialData`, `string lightingPreset` to `SceneSettingsData`, and optional `SourceSpan` metadata on `SceneValidationError`.
- Create `source/engine/reflect/schema.d` — emit compact human/LLM reference & machine validation tables from `engine.reflect.descriptor` (`TypeRegistry`, `ComponentDesc`, `FieldDesc`, `FieldAttrs` range/enum/tooltip metadata) used by `validateScene`.
- Create `tools/df/scene_cmd.d` — wire `df scene validate <path>`, `df scene fmt <path>`, `df scene upgrade <legacy.scene.json> [--out=<file.dfscene>]`, and `df scene schema` (prints concise KDL grammar + reflected component/field reference).
- Create `assets/scenes/arena_01.dfscene` (keep [`assets/scenes/arena_01.scene.json`](../assets/scenes/arena_01.scene.json) as v1 backward-compatibility fixture).
- Modify [`tools/blender_export_scene.py`](../tools/blender_export_scene.py) — add `--format=dfscene` writer (~40 lines of Python) alongside existing JSON and `.gesc` outputs.

**KDL (`*.dfscene`) Format Specification (compare against current 1-line `arena_01.scene.json`):**

```kdl
// arena_01.dfscene — Dawnforge declarative scene (KDL subset)
scene "arena_01" ibl="procedural_default"

entity "Crate" pos=(3.5, 3.75, -1.5) rot=(-15, 130, 0) {
    mesh "assets/models/crate.asset.json"
    physics static triangleMesh
}

entity "Box" pos=(0, 2, 0) {
    cube
    material preset="matte_white"
}

entity "Sun" pos=(0, 2, 0) {
    light directional intensity=2.5 shadows=true
}
```

Key rules:

- **Strict, tiny KDL grammar (~5 constructs):**
  1. Nodes: `<name> [positional args...] [key=value...] [{ child nodes... }]` terminated by newline or `;`.
  2. Values: string `"..."`, float/int number, `true`/`false`, bare enum identifier (`directional`, `static`, `triangleMesh`), or numeric vector tuple `(x, y)` / `(x, y, z)` / `(x, y, z, w)`.
  3. Comments: `//` to end of line (preserved as trivia or ignored cleanly by parser).
  4. Nested hierarchy: child entities nest directly inside their parent's `{ ... }` block (or reference `parent="Name"` for flat lists) — zero numeric ID bookkeeping needed.
  5. No commas between properties/blocks — surgical `edit_file` edits never break on trailing commas.
- **No `strings` table:** names, asset paths, and presets are inline; IDs are assigned deterministically in pre-order traversal (optional explicit `id=N` supported if needed).
- **Euler degrees by default:** `rot=(pitch, yaw, roll)` converts via existing `Quat.fromEulerYXZ`; raw `quat=(x, y, z, w)` is still accepted on read for precision exports (validation fails if both `rot` and `quat` appear on the same entity).
- **Defaults omitted on write:** every field equal to its `.init` default (`pos=(0,0,0)`, `rot=(0,0,0)`, `scale=(1,1,1)`, `gravity=(0,-9.81,0)`, `halfExtents=(0.5,0.5,0.5)`, `enabled=true`) is omitted, cutting token count by ~45–50% vs pretty JSON (~70% vs legacy v1).
- **Deterministic future editor round-trip:** the editor loads `.dfscene` into `SceneWorld` and writes canonical formatted `.dfscene` directly back to the same file — zero D AST rewriting, zero split override files, zero AI dependency.
- **Exact `file:line:col` validation diagnostics:** because `kdl.d` records `SourceSpan` per node/property, `df scene validate` reports exact coordinates (`arena_01.dfscene:11:14: entity "Box" material.specularRoughness=1.5: expected [0.0..1.0]`) and rejects unknown node/property names immediately (`strict` mode default) so typos like `roughnes=0.5` never fail silently.
- **Dual authoring harmony:** declarative levels live in `*.dfscene` (instant ~5ms hot-reload + future editor round-trip), while procedural/code-only levels use `WorldBuilder` in D (AI-1); both populate the exact same `SceneWorld`.

**Implementation steps:**

1. Implement `source/engine/scene/kdl.d` with thorough unit tests (lexer, spans, tuples, nested blocks, comments, error reporting with exact `line:col`, canonical formatter).
2. Implement `source/engine/scene/scene_kdl.d` (`parseSceneKdl` + `sceneToKdl`) and wire extension dispatch into `loadSceneFile` in `scene_file.d`, preserving full v1/v2 JSON read compatibility.
3. Implement `source/engine/reflect/schema.d` and connect unknown-key + range checks (using `FieldAttrs.rangeMin/Max`) to `validateScene`.
4. Wire `df scene validate|fmt|upgrade|schema` in `tools/df/scene_cmd.d`.
5. Verify `dawnforge-gesc` accepts `*.dfscene` input and compiles it to identical `.gesc` binary chunks, and add `--format=dfscene` to `tools/blender_export_scene.py`.

**Verification:**

- Round-trip test: `parseSceneKdl(sceneToKdl(sf))` equals `sf` (within `1e-4` for Euler↔Quat).
- Backward-compatibility test: legacy v1 and v2 `*.scene.json` fixtures still load identically.
- `df scene validate` catches syntax errors, unknown properties, out-of-range PBR floats, dynamic `triangleMesh` physics, broken parent refs, and missing asset paths with exact `file:line:col` in <100ms.
- `df scene upgrade assets/scenes/arena_01.scene.json --out=assets/scenes/arena_01.dfscene` produces a clean ~20-line `.dfscene` file that loads identically in `dawnforge-player`.

**Definition of Done:** Pure-D `@safe` KDL (`*.dfscene`) parses/writes scenes with omitted defaults, inline strings, `rot=(p,y,r)`, and `file:line:col` spans, validates strictly against `engine.reflect` via `df scene validate`, and preserves legacy `*.scene.json` v1/v2 and `.gesc` compatibility.

---

### Phase AI-3: Headless GPU Context, Offline WGSL Validation & Deterministic Simulation Core

**Goal:** Make GPU rendering, shader validation, RNG, and gameplay input 100% runnable headlessly and deterministically without touching a desktop window.

**Files to create / modify:**

- Modify [`source/bindings/wgpu.d`](../source/bindings/wgpu.d) — add `WGPUErrorFilter` enum, `WGPUPopErrorScopeStatus`, `WGPUPopErrorScopeCallbackInfo`, `wgpuDevicePushErrorScope`, and `wgpuDevicePopErrorScope` matching `webgpu.h` v29 exactly.
- Modify [`source/engine/gpu/context.d`](../source/engine/gpu/context.d) — add `static void createHeadless(ref GpuContext ctx, uint width, uint height, WGPUTextureFormat format = WGPUTextureFormat.rgba8Unorm)` and `bool isHeadless() const nothrow @nogc`. Share adapter/device/queue creation helper with `create(...)` to avoid duplicating lines 103–207.
- Modify [`source/engine/gpu/renderer.d`](../source/engine/gpu/renderer.d) — when `surface is null` (headless), allocate an owned offscreen `WGPUTexture` (`headlessTarget`, `WGPUTextureUsage.renderAttachment | WGPUTextureUsage.copySrc`) sized `(rtW, rtH)`; in `resolvePost` bind `headlessTarget` instead of calling `wgpuSurfaceGetCurrentTexture`, and in `endFrame` skip `wgpuSurfacePresent` while keeping `encodeCapture` / `readCapture` working identically.
- Modify [`source/engine/gpu/shader.d`](../source/engine/gpu/shader.d) — add `ShaderCheckResult validateWgsl(ref GpuContext gpu, scope const(char)[] wgslSlice, scope const(char)[] label)` using `wgpuDevicePushErrorScope(validation)` → `wgpuDeviceCreateShaderModule` → `wgpuDevicePopErrorScope` + `wgpuInstanceProcessEvents` to return exact WGSL validation errors without aborting.
- Create `source/engine/core/rng.d` — deterministic `@nogc pure nothrow` POD PRNG (`Pcg32` wrapped as `Rng`: `fromSeed(ulong)`, `nextU32()`, `nextF32()` in `[0,1)`, `range(float lo, float hi)`, `rangeInt(int lo, int hi)`, `chance(float p)`). Export from `source/engine/core/package.d`.
- Modify [`source/engine/platform/input.d`](../source/engine/platform/input.d) — add `@nogc` synthetic input methods (`injectKeyDown(Key)`, `injectKeyUp(Key)`, `injectMouseMove(float x, float y, float dx, float dy)`, `injectMouseButton(MouseButton, bool down)`, `injectWheel(float dx, float dy)`) reusing the exact edge-tracking logic of `processEvent`.
- Create `source/engine/platform/input_script.d` — parser/player/recorder for deterministic `.inputs` files.
- Create `tools/df/shader_cmd.d` — `df shader check [paths...]` (creates one headless `GpuContext`, preprocesses every `.wgsl` file under `assets/shaders/` using `engine.hotreload.shader_source.preprocessShader`, runs `validateWgsl`, prints 1-line summary or `shader.wgsl:line: error`).

**`.inputs` Script Format (compact, 1 event per line, `#` comments):**

```text
# frame  command      args
0        key_down     w
30       key_press    space      # down on frame 30, automatic up on frame 31
45       mouse_delta  120 -15
60       key_up       w
90       mouse_down   left
95       mouse_up     left
```

Key names map directly to `enum Key` members in [`source/engine/platform/input.d`](../source/engine/platform/input.d#L13-L90) via compile-time reflection (`__traits(allMembers, Key)`), so no manual string table can ever drift.

**Implementation steps:**

1. Add `wgpuDevicePushErrorScope` / `wgpuDevicePopErrorScope` bindings in `source/bindings/wgpu.d` (verify enum values and struct layout directly against `webgpu.h` v29).
2. Refactor `GpuContext` into shared `initAdapterAndDevice(ref GpuContext, WGPUSurface compatibleSurface)` called by both `create(...)` and `createHeadless(...)`.
3. Add headless offscreen target support to `Renderer` (`create`, `resize`, `resolvePost`, `endFrame`, `destroy`) and verify `requestCapture` + `readCapture` returns non-empty RGBA8 pixels with `surface is null`.
4. Implement `validateWgsl` in `source/engine/gpu/shader.d` and `df shader check` (either inside a small `dawnforge-shader-check` helper target linked with `wgpu_native` invoked by `df shader check`, keeping `df` itself link-free!).
5. Implement `source/engine/core/rng.d` with unit tests verifying known PCG32 test vectors and `static assert(isPod!Rng)`.
6. Add synthetic injection methods to `InputState` and implement `source/engine/platform/input_script.d` with unit tests verifying press/hold/release edges across frames.

**Architecture note on `df` binary size & build speed:** Keep `df` itself free of `wgpu_native` / `SDL3` so `dub build --config=df` stays <2s. GPU subcommands (`df shader check`, `df sim --render`) invoke cached engine helper binaries (`dawnforge-shader-check`, `dawnforge-player`) built lazily only when stale.

**Verification:**

- Headless GPU test: create headless `GpuContext` + `Renderer`, clear to a known color, render one mesh, `readCapture`, assert expected non-black pixels — **with `DISPLAY=""` and `WAYLAND_DISPLAY=""`** (or unset window env).
- `df shader check` validates every shader in `assets/shaders/` in <2s and catches an intentional WGSL syntax/type error with non-zero exit code.
- Determinism test: two headless runs with `--seed=1337` and the same `.inputs` script produce byte-identical final entity transforms.

**Definition of Done:** Headless `GpuContext` renders and reads back RGBA8 frames without a window, `df shader check` validates all WGSL shaders offline, and `Rng` + `InputScript` produce deterministic replays.

---

### Phase AI-4: `df sim` & The Textual World Oracle

**Goal:** Enable an agent to verify gameplay, camera framing, physics, lighting, and zero-GC compliance in a single CLI command using **compact text (~200–400 tokens)** first, falling back to compact PNG contact sheets only when visual aesthetics matter.

**Files to create / modify:**

- Create `source/engine/devtools/world_oracle.d` — `@safe` world inspection & anomaly detector.
- Create `source/engine/devtools/contact_sheet.d` — pure-D RGBA8 grid stitcher (2×2 contact sheet + nearest/bilinear downscale to target size, writing via existing `engine.assets.png.saveRgbaPng`).
- Create `source/engine/devtools/sim_harness.d` — reusable in-process `SimHarness` for D unit/integration tests (`harness.loadScene(...)`, `harness.feedInputs(...)`, `harness.stepFrames(120)`, `auto report = harness.inspect()`).
- Modify [`tools/player/player_main.d`](../tools/player/player_main.d) — expose simulation/oracle CLI flags (`--dt=`, `--seed=`, `--inputs=`, `--inspect-at=`, `--shot-at=`, `--shot-size=512x288`, `--shot-views=main,top`, `--out=`, `--json`, `--assert-no-warnings`, `--headless-gpu`).
- Create `tools/df/sim_cmd.d` — wire `df sim ...` delegating to `dawnforge-player` with quiet logging (`DF_LOG=warn`) and normalized exit codes.

**World Oracle Output Specification (default compact text, ~250–400 tokens):**

```text
[frame=180 t=3.00s dt=0.0167s seed=42]
cam: main_cam pos=(0.00, 4.00, 9.00) look=(0.00, 0.50, 0.00) fov=55deg aspect=1.78
metrics: entities=4 visible=3 draws=5 lights=1(dir=1,pt=0,sp=0) gc_bytes=0 frame_ms=1.42
entities:
  Crate      [arena_01.dfscene:4]  pos=(3.50, 3.75,-1.50) aabb=1.0x1.0x1.0  VIS screen=[0.66..0.77, 0.14..0.33] cov=2.1% dist=11.1m
  Box        [arena_01.dfscene:9]  pos=(0.00, 0.50, 0.00) aabb=1.0x1.0x1.0  VIS screen=[0.44..0.56, 0.41..0.60] cov=2.3% dist=9.7m
  Sphere     [arena_01.dfscene:14] pos=(2.00, 0.50, 0.00) aabb=1.0x1.0x1.0  VIS screen=[0.61..0.72, 0.42..0.60] cov=2.0% dist=9.9m
  HiddenBox  [arena_01.dfscene:19] pos=(0.00, 1.00,15.00) aabb=1.0x1.0x1.0  OFF(behind) dist=6.7m
warnings: none
```

*(When an entity was spawned from `.dfscene` or `WorldBuilder` with `__FILE__`/`__LINE__` default args, the oracle includes `[file:line]` so agents jump directly to the source line without running `grep`.)*

**Built-in anomaly detectors (`warnings` section):**

1. `NAN_TRANSFORM`: any entity `Transform` has `isNaN` or `isInfinity` in position, rotation, or scale.
2. `ZERO_SCALE`: any entity with `Visual` has any scale axis `<= 1e-5`.
3. `FELL_OUT_OF_WORLD`: dynamic `PhysicsBody` with `pos.y < -50.0f` (configurable threshold).
4. `MISSING_ASSET`: `VisualKind.mesh` whose `assetPath` failed to resolve or fell back to placeholder cube.
5. `NO_CAMERA` / `NO_LIGHTS`: scene lacks an active `Camera3D` or any enabled light.
6. `CAMERA_CLIPPING`: camera position lies inside an entity's world AABB.
7. `ALL_ENTITIES_OFFSCREEN`: zero renderable entities project inside NDC `[-1, 1]`.
8. `GC_ALLOCATION`: non-zero GC bytes allocated during the measured frame loop when `--assert-no-gc` is set.

**Multi-view contact sheet (`--shot-views`):**

- Supported views: `main` (active `Camera3D`), `top` (auto-fitted overhead camera covering scene bounds), `side` (auto-fitted `+X` elevation), `iso` (45° three-quarter overview).
- Default `--shot-size=512x288` (single view) or `768x432` (2×2 grid of `384x216` tiles) — small enough for minimal vision-token cost while still clearly showing silhouette, framing, shadows, and clipping.
- Every saved PNG path is printed as a single line: `shot: /tmp/df-sim/frame_0180.png (768x432 main,top,side,iso)`.

**Implementation steps:**

1. Implement `world_oracle.d`: compute world AABB per entity from `worldMatrix` + `Visual.localHalfExtents`, project all 8 AABB corners via `viewCam.viewProj()` to compute NDC bounds + clipped viewport coverage %, evaluate the 8 anomaly checks, and serialize both compact text and JSON.
2. Implement `contact_sheet.d`: pure-D `downscaleRgba` + `stitchGrid2x2` with unit tests.
3. Implement `sim_harness.d` wrapping `GameApp` (headless CPU or headless GPU) + `InputScript` + `WorldOracle`.
4. Wire CLI flags into `tools/player/player_main.d` and `tools/df/sim_cmd.d`.
5. Add regression unit test: load `arena_01.dfscene` in `SimHarness`, run 60 frames, assert `Box` settles onto ground, `warnings.length == 0`, and `visibleCount >= 2`.

**Verification:**

- `df sim --scene=assets/scenes/arena_01.dfscene --frames=120 --inspect-at=0,120 --assert-no-gc --assert-no-warnings` exits 0 with <400 tokens of output.
- `df sim ... --shot-at=120 --shot-views=main,top,side,iso --out=/tmp/df-test` writes a valid `768x432` PNG headlessly without opening a window.
- Intentional bug test (entity placed at `y = -100` or `NaN` pos) triggers warning and non-zero exit with `--assert-no-warnings`.

**Definition of Done:** `df sim` executes deterministic headless simulations with scripted inputs, prints compact Textual World Oracle reports (<500 tokens), writes optional low-res contact sheets, and fails CI/agent runs on warnings or GC allocations.

---

### Phase AI-5: Code-First Content Primitives & Named Presets

**Goal:** Eliminate binary asset bottlenecks and verbose 25-field OpenPBR/lighting boilerplate when agents prototype 3D scenes and gameplay spaces in D (`WorldBuilder`) or KDL (`*.dfscene`).

**Files to create / modify:**

- Modify [`source/engine/graphics/material_presets.d`](../source/engine/graphics/material_presets.d) — keep existing 4 water/stone functions intact; add `materialPresetByName(scope const(char)[] name, out MaterialParams outParams) @nogc`, `materialPresetNames()`, and ~20 general-purpose OpenPBR presets (`matte_white`, `clay_proto`, `concrete`, `concrete_wet`, `asphalt`, `brick`, `wood_oak`, `wood_painted`, `brushed_steel`, `chrome`, `copper`, `gold`, `plastic_matte`, `plastic_gloss`, `rubber`, `glass_clear`, `glass_frosted`, `foliage`, `emissive_warm`, `emissive_cyan`).
- Create `source/engine/graphics/arch_shapes.d` — parametric architectural/level-blockout builders returning `MeshData` (reusing [`engine.graphics.shapes.MeshData`](../source/engine/graphics/shapes.d#L17-L24)) plus exact bounding boxes / convex hull points for Box3D:
  - `beveledBox(Vec3 size, float bevel = 0.03f)`
  - `ramp(float width, float height, float length)`
  - `stairs(float width, float height, float depth, uint steps)`
  - `pillar(float radius, float height, uint segments = 16, float capHeight = 0.15f)`
  - `arch(float span, float height, float depth, float thickness, uint segments = 12)`
  - `hollowRoom(Vec3 innerSize, float wallThickness, float doorWidth = 1.4f, float doorHeight = 2.4f)`
- Create `source/engine/scene/lighting_presets.d` — named single-call lighting/sky/fog/IBL presets (`day_clear`, `golden_hour`, `overcast`, `night_moon`, `studio_neutral`) returning a `LightingPreset` POD struct (`LightSet`, `FogSettings`, sky zenith/horizon/ground RGB) applicable in 1 line to `GameApp` / `Scene3DTextured` / `.dfscene` `scene ... lighting="golden_hour"`.
- Create `tools/df/asset_cmd.d` — `df asset presets` (lists available material + lighting presets in 1 compact block) and `df asset blender <script.py> -- [args...]` (standardized headless `blender --background --python ...` wrapper matching existing `tools/blender_export_scene.py` and `tools/blender_generate_rocks.py`).
- Wire `materialPresetByName` into `engine.runtime.builder` (`EntityBuilder.materialPreset(name)`) and `engine.runtime.scene_load` (`.dfscene` `material preset="..."`).

**Implementation steps:**

1. Expand `material_presets.d` with `@nogc pure nothrow` preset table and unit tests checking every preset has finite, in-range OpenPBR fields (`roughness in [0..1]`, `metalness in [0..1]`, `ior >= 1.0`).
2. Implement `arch_shapes.d` with unit tests verifying valid triangle winding, unit-length normals, finite UVs, and non-zero vertex/index counts for every primitive.
3. Implement `lighting_presets.d` and hook `lightingPreset` into `SceneSettingsData` (`.dfscene` `lighting="..."`) and `GameApp.applyLightingPreset(name)`.
4. Wire `df asset presets` and `df asset blender` in `tools/df/asset_cmd.d`.

**Verification:**

- Unit tests pass for all presets and parametric shapes (`df check engine.graphics.material_presets`, `df check engine.graphics.arch_shapes`).
- A prototype room with stairs, ramp, pillars, and 3 named materials renders cleanly in `df sim --shot-at=5` using <60 lines of D (or <30 lines of `.dfscene`) and zero external `.glb` files.

**Definition of Done:** Named OpenPBR material presets, lighting presets, and parametric architectural `MeshData` builders work in both D (`WorldBuilder`) and KDL (`*.dfscene`), discoverable via `df asset presets`.

---

### Phase AI-6: Automated Guardrails (`tools/lint.d` Expansion)

**Goal:** Replace prose rules in `AGENTS.md` with fast, machine-checked rules in `tools/lint.d` so agents cannot violate engine invariants even with minimal prompt context.

**Files to modify:**

- Modify [`tools/lint.d`](../tools/lint.d) — refactor into clean rule functions with structured output (`path:line: [rule-id] message`) and inline suppression `// lint:allow(<rule-id>): <reason>`.

**Rules to add (alongside existing `gc-traced-field` and `no-direct-gc-control`):**

| Rule ID | Scope | Check |
|:---|:---|:---|
| `missing-safe` | `source/engine/**/*.d` | Top-level `@safe:` declaration must appear before first declaration (unless file carries `// lint:allow(missing-safe): ...`). |
| `no-editor-in-runtime` | `source/engine/**` (excl. `editor/`), `tools/player/**`, `examples/**` | Forbid `import engine.editor` anywhere outside editor code. |
| `binding-const-ptr` | `source/bindings/**/*.d` | Reject C-style `const*` syntax (must be `const(T)*`) and warn on `extern(C)` function pointers missing `nothrow @nogc`. |
| `no-format-in-hotpath` | `source/engine/**` (excl. load-time allowlist) | Flag `std.format` / `format(` calls inside engine runtime modules (suggest `FrameArena.fmt()`). |
| `max-file-lines` | `source/engine/**/*.d` | Fail on files > 650 lines unless listed in an explicit shrinking `LEGACY_LINE_LIMITS` map (each grandfathered file is capped at its *current* line count so god-files can never grow; entries are deleted as AI-7 splits them). |
| `docs-catalog-sync` | `docs/*.md` vs `docs/README.md` | Every `docs/*.md` (except `README.md`) appears in `docs/README.md`, and every `plan-*.md`'s `> **Status:**` matches its catalog row. |
| `meshopt-no-std-math` | `source/engine/meshopt/**/*.d` | Forbid `import std.math` and `std.algorithm.sort` (protects bit-exactness with upstream meshoptimizer). |

**Implementation steps:**

1. Add CLI flags to `tools/lint.d`: `--rule=<id>` (run single rule), `--quiet` (1-line ok), `--json`.
2. Implement each rule with focused self-tests (unittest blocks inside `tools/lint.d` testing positive and negative snippets).
3. Populate `LEGACY_LINE_LIMITS` from the current repository line counts (for files > 650 lines) so `dub run --config=lint` passes green immediately while locking out regression.
4. Integrate `lint` execution inside `df check`.

**Verification:**

- `dub run --config=lint` passes with 0 violations in <1s.
- Unit tests in `tools/lint.d` confirm every rule catches intentional violations and respects `// lint:allow(...)`.

**Definition of Done:** `tools/lint.d` enforces all 7 guardrail rules in <1s with zero false positives, locking file sizes against growth and verifying docs catalog sync automatically.

---

### Phase AI-7: God-File Decomposition, Scoped `AGENTS.md` & Golden Examples

**Goal:** Cut per-task context reads by breaking the largest engine/test/doc files into focused modules, moving subsystem rules to scoped `AGENTS.md` files, and providing 5 canonical compilable Golden Examples.

**Files to create / refactor:**

1. **Split [`source/engine/scene/scene3d_textured.d`](../source/engine/scene/scene3d_textured.d) (3,891 lines → ≤650 lines/file):**
   - `source/engine/scene/textured/types.d` — `FrameUniforms`, draw-list batch structs, render options.
   - `source/engine/scene/textured/pipelines.d` — bind group layouts, pipeline creation, surface-shader variant cache.
   - `source/engine/scene/textured/shadows.d` — directional/CSM/point/spot shadow passes and thin-wall/displaced casters.
   - `source/engine/scene/textured/culling.d` — frustum, distance, static-instance, and GPU-cull dispatch helpers.
   - `source/engine/scene/textured/draw.d` — `begin`, `drawMatrix`, `drawSkinned`, `end` submission path.
   - `source/engine/scene/scene3d_textured.d` — thin facade (~250 lines) re-exporting public types and forwarding methods; **zero public API breakage**.

2. **Split [`source/demo/render_check.d`](../source/demo/render_check.d) (5,178 lines → ≤600 lines/file):**
   - `source/demo/render_checks/harness.d` — `Shot`, `capture`, `timeZones`, CLI parser (`--check=`, `--dump=`, `--bench`).
   - `source/demo/render_checks/{pbr,shadows,post,water,vegetation,culling,skinning}.d` — grouped checks registered into a central table.
   - `source/demo/render_check.d` — thin `main()` entrypoint (~80 lines).

3. **Split [`source/engine/scene/scene_file.d`](../source/engine/scene/scene_file.d) (1,569 lines → ≤500 lines/file):**
   - `source/engine/scene/file/{types,parse,write,validate}.d` with `scene_file.d` as public re-export facade.

4. **Split [`docs/graphics.md`](graphics.md) (~30k tok):**
   - Break into 2–4k token files under `docs/graphics/`: `architecture.md`, `materials-openpbr.md`, `shadows-and-lights.md`, `post-processing.md`, `open-world-and-outdoor.md`, `surface-shaders.md`. Keep `docs/graphics.md` as a concise (~500 tok) topic map linking to each section. Update `docs/README.md`.

5. **Scoped `AGENTS.md` hierarchy:**
   - Trim root [`AGENTS.md`](../AGENTS.md) to **<900 tokens**: engine identity, `df` CLI commands (`df api`, `df check`, `df sim`, `df shader check`), top-level safety/GC/workflow rules, pointer to `docs/README.md` and `examples/golden/`.
   - Create scoped rule files loaded only when editing those subtrees:
     - `source/bindings/AGENTS.md` (C99 signature rules, `const(T)*`, webgpu.h v29 `BindingNotUsed = 0`, `wgpuCallStats` wrapper rule)
     - `source/engine/gpu/AGENTS.md` (RAII `Handle`, uniform 16-byte alignment, WGSL validation via `df shader check`)
     - `source/engine/meshopt/AGENTS.md` (upstream bit-exactness rules: `core.stdc.math`, internal sorts)
     - `source/engine/math/AGENTS.md` (DMD `-inline` SIMD struct return workaround)

6. **Golden Examples (`examples/golden/`, each ≤100 lines, compiled & tested in `df check`):**
   - `examples/golden/01_minimal_3d.d` — `GameApp` + `worldBuilder` + presets (~45 lines)
   - `examples/golden/02_ecs_physics.d` — `@component` POD struct + fixed-step system + Box3D collision (~75 lines)
   - `examples/golden/03_surface_shader.d` — custom WGSL surface shader + `surfaceParams` (~65 lines)
   - `examples/golden/04_headless_sim_test.d` — `SimHarness` + `.inputs` script + `WorldOracle` assertions (~60 lines)
   - `examples/golden/05_scene.dfscene` — canonical KDL scene with nested hierarchy, presets & lights (~25 lines, doubles as the complete syntax reference for LLMs)

**Implementation steps:**

1. Split `scene_file.d` first; run `dub test --config=library` + `dub test --config=test-scene` + `dub build --config=gesc`.
2. Split `scene3d_textured.d`; run `dub test --config=library` + `dub run --config=render-check` + `dub run --config=surface-shadow-check`.
3. Split `render_check.d`; verify `dub run --config=render-check` runs the exact same check list and passes 100%.
4. Remove the split files from `LEGACY_LINE_LIMITS` in `tools/lint.d`.
5. Split `docs/graphics.md`, create scoped `AGENTS.md` files, and shrink root `AGENTS.md`.
6. Write all 5 Golden Examples and register a `golden-check` build/test step in `df check --all`.

**Verification:**

- `wc -l` confirms no file under `source/engine/scene/` or `source/demo/render_checks/` exceeds 650 lines (excluding tests).
- Root `AGENTS.md` is <4,000 bytes (~1,000 tokens).
- `df check --all` builds and passes all 5 Golden Examples, full unit tests, and lint.
- `dub run --config=render-check` passes 100% unchanged.

**Definition of Done:** `scene3d_textured.d`, `render_check.d`, `scene_file.d`, and `docs/graphics.md` are decomposed into focused files, root `AGENTS.md` is <1,000 tokens with scoped sub-files, and all 5 Golden Examples pass headless checks.

---

### Phase AI-8: Optional Live Process IPC (`df live`) — Zero-MCP Runtime Control

**Goal:** Support live inspection, frame-stepping, screenshot capture, and reflected-property tweaking against an already-running game process using the same `df` CLI over a local Unix socket — still with zero MCP overhead and compiled out of release builds.

**Files to create / modify:**

- Create `source/engine/devtools/live_ipc.d` — non-blocking `AF_UNIX` domain socket server (`version (DawnforgeLiveIpc)` or dev builds; `0600` permissions; `@trusted` POSIX socket wrapper isolated in minimal blocks; no network ports).
- Create `tools/df/live_cmd.d` — `df live` client connecting to `--sock=/tmp/dawnforge.sock` (default).
- Modify `source/engine/runtime/game_app.d` and [`tools/player/player_main.d`](../tools/player/player_main.d) — accept `--ipc[=<path>]` flag; poll at most once per frame when enabled.
- Ensure [`dub.json`](../dub.json) `"player-static"` excludes or disables `DawnforgeLiveIpc`.

**Commands supported (`df live <cmd>`):**

- `df live inspect [--kdl]` — returns `WorldOracle` text report for the current frame.
- `df live shot <out.png> [--size=512x288]` — requests capture on next frame and blocks until PNG is written.
- `df live profile [frames=60]` — returns top CPU/GPU profiler zones + `wgpuCallStats` counts.
- `df live pause | resume | step [N=1]` — pauses fixed-step simulation or advances exactly `N` fixed steps.
- `df live set <entity> <component.field> <value>` — updates reflected field via `engine.reflect` or tunable key via `TunableRegistry`.

**Protocol:** Single-line KDL request → single-line KDL/text response terminated by `\n` over Unix stream socket. No persistent schema registration, no background threads required (polled via `MSG_DONTWAIT` / `poll(fd, 0)` on the main loop).

**Verification:**

- Integration test starts `dawnforge-player --headless-gpu --ipc=/tmp/df-test.sock`, executes `df live pause`, `df live step 10`, `df live inspect`, `df live shot /tmp/live.png`, and `df live quit`; verifies responses and clean socket teardown.
- `dub build --config=player-static --compiler=ldc2 --build=release` succeeds without IPC symbols linked in.

**Definition of Done:** `df live` inspects, steps, profiles, captures, and tweaks a running dev game over a local Unix socket, and release static builds exclude IPC completely.

---

## Acceptance Criteria

The initiative is complete when every criterion below holds simultaneously:

1. **Zero MCP, single CLI:** An agent can discover APIs (`df api`), validate scenes (`df scene validate`), validate shaders (`df shader check`), run lint+tests (`df check`), and simulate+verify gameplay (`df sim`) solely via `df` and file edits.
2. **Measurable token-cost reduction:**
   - Root `AGENTS.md` ≤ 1,000 tokens.
   - Any public `engine.*` symbol lookup via `df api` ≤ 300 tokens.
   - Passing `df check` output = 1 line (≤ 30 tokens).
   - `df sim` Textual World Oracle report for a standard scene ≤ 500 tokens.
3. **Code-first runtime isolation:** Zero imports of `engine.editor.*` in `source/engine/runtime/`, `tools/player/`, or `examples/`, automatically enforced by `tools/lint.d`.
4. **Headless autonomy:** `df shader check` and `df sim --shot-at=...` succeed with no OS window (`surface is null`) and exit non-zero on WGSL errors, scene warnings, or GC allocations (`--assert-no-gc`).
5. **Deterministic replay:** Running `df sim` twice with the same `--seed` and `--inputs` yields identical entity transforms and oracle output.
6. **Zero regressions:** `dub test --config=library`, `dub run --config=lint`, `dub build --config=editor`, `dub run --config=player -- --headless-frames=600 --assert-no-gc`, `dub run --config=render-check`, and `dub test --config=export` all pass.

## Handoff & Execution Protocol (For Delegated Agents)

When delegating any phase (`AI-0` through `AI-8`) to another agent:

1. **Assign one phase per handoff** (or split `AI-7` into two sub-handoffs: code splits vs docs/examples). Do not bundle multiple phases into one commit.
2. **Start prompt template for the receiving agent:**
   - Point to `docs/plan-ai-native.md` § `Phase AI-N` only (do not ask it to read the entire plan if working on one phase).
   - Require pre-flight check: `dub test --config=library` and `dub run --config=lint` green before starting.
3. **Commit discipline:**
   - One focused local commit per logical sub-step within the phase; never push unless asked; every commit leaves tests green.
   - Update the status line of `docs/plan-ai-native.md` and the matching row in `docs/README.md` (`In progress (AI-0..AI-K done)` → `Done`) plus `CHANGELOG.md` (`[Unreleased]`) at the end of each completed phase.
4. **Memory persistence:**
   - Record phase completion, deviations, and next unblocked phase in `ai-memory` before ending the session.

## Cross References

- [docs/README.md](README.md) — Documentation index, module map, and catalog
- [docs/roadmap.md](roadmap.md) — Engine backlog and priority ordering
- [AGENTS.md](../AGENTS.md) — Project safety, bindings, GC, and workflow rules
- [docs/gc-policy.md](gc-policy.md) — Two-layer GC policy and `Pod!T` / `Handle!T` / `FrameArena`
- [docs/world-pipeline-guide.md](world-pipeline-guide.md) — Hot-reload, prefabs, tunables, and Blender pipeline
- [docs/chunk-format.md](chunk-format.md) — Binary `.gesc` world chunks (preserved unchanged)
- [docs/scripting-guide.md](scripting-guide.md) — D scripting and reflection UDAs (`engine.reflect`)
- [docs/profiling.md](profiling.md) — CPU/GPU profiler and `wgpuCallStats` frame counters
