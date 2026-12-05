# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project follows
[Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.0.0] - 2026-12-05

### Changed

- **Complete engine JSON-to-KDL migration (100% KDL for all engine-owned formats & internal serialization).**
  - Added `engine.scene.kdl_utils` (`formatKdlNode`, `parseKdlNode`, `dupNode`, `dupVal`, builders, and query helpers).
  - Migrated reflection serialization (`engine.reflect.serialize`), `SceneComponentData.data`, `engine.scene.prefab`, `engine.hotreload.reload` (`EntityScriptSnapshot`), and `.gesc` custom component blocks (`GescBlockKind.customKdl`) from `JSONValue` to `KdlNode` (removed `engine.scene.scene_kdl_json`).
  - Migrated all engine file formats and dropped JSON read/write fallbacks: `*.asset.kdl` (`engine.assets.asset_file`), `*.splines.kdl` (`engine.scene.splines`), `*.tune.kdl` (`engine.hotreload.tunables`), `*.prefab.kdl` (`engine.hotreload.asset_reload`), `project.kdl` & `projects.kdl` (`engine.project.project`), `*.meta` & animation import settings (`engine.project.asset_db`, `engine.animation.offline.settings`, `ozz_cache`), `input_map` (`engine.platform.input_map`), UI dock layout (`engine.ui.dock.layout_kdl`, replacing `layout_json`), and editor templates/export (`editor.project_manager`, `editor.build_export`, `editor.panels.project`).
  - Updated `tools/blender_export_scene.py`, `tools/test_blender_export_scene.py`, and migrated repository assets under `assets/` to KDL; replaced `tools/scene_kdl_writer.py` with the unified `tools/migrate_json_to_kdl.py` project migrator (`python3 tools/migrate_json_to_kdl.py <path> [--dry-run] [--keep-json]`, see `docs/world-pipeline-guide.md` §5.1.2; leaving external glTF, `dub.json`, `dmd -X`, and CLI `--json` outputs unchanged).

### Added

- **Agentic programming guide (`docs/agentic-programming-guide.md`) & external-repo `df` support (`tools/df/`).**
  - Added a concise (~2k-token) playbook for AI agents building games with Dawnforge: drop-in `AGENTS.md` template, task-driven `$DF` workflow, code-vs-data scaling architecture, Golden Examples index, high-cost pitfalls, and `v1.2.0`/`v1.3.0` runtime/export controls; registered in `docs/README.md` and cross-linked from `AGENTS.md` and `docs/game-development-guide.md`.
  - Updated `findRepoRoot()` (`tools/df/util.d`) to fall back to the `df` executable directory (`thisExePath()`) and added `resolveCommandWorkDir()` so `df api`, `df sim`, `df shader check`, and `df asset blender` work seamlessly when invoked from external game repositories (resolving relative scene/shader/blend paths against the caller's `cwd`).

## [1.3.0] - 2026-12-04

### Added

- **Windows backend fallback & GPU adapter query (`bindings.wgpu`, `engine.gpu.context`).**
  - Added `WGPUAdapterInfo` / `wgpuAdapterGetInfo` bindings and POD `AdapterInfo` (`GpuContext.adapterInfo()`).
  - Native Windows builds now try `DirectX 12 -> OpenGL -> Vulkan -> default` automatically (Wine keeps `Vulkan -> DX12 -> OpenGL`), avoiding broken pre-Skylake Intel Vulkan drivers.
- **Internal 3D resolution scaling (`engine.gpu.renderer`, `engine.gpu.post`, `engine.app`).**
  - Added `App.setRenderScale` / `Renderer.setRenderScale` (`0.5 .. 1.0`), scaling 3D scene/post targets while keeping UI/HUD and presentation at native output resolution.
- **Zero-snapshot water path (`engine.water.renderer`).**
  - `WaterRenderer.draw` now binds internal 1x1 dummy textures when neither `WaterFeature.refraction` nor `WaterFeature.ssr` is active, skipping `Renderer.snapshotOpaque`.
- **Runtime terrain quality controls (`engine.terrain.renderer`).**
  - Added `TerrainQuality` and `TerrainRenderer.setQuality` to toggle shadows, anti-tiling, triplanar mapping, macro variation, LOD distance scale, max distance, and sampler anisotropy at runtime.

## [1.2.0] - 2026-12-04

### Added

- **Legacy `.scene.json` → `.dfscene` converter (`tools/scene_kdl_writer.py`).**
  - Added Python converter/writer (`scene_dict_to_kdl`, `write_dfscene`, and CLI) for migrating `game-engine.scene` v1/v2 JSON files to KDL `.dfscene`, including nested `component` child blocks (`key { item ... }`).
- **Nested objects and arrays in KDL `component` blocks (`engine.scene.scene_kdl_json`).**
  - Extended `parseComponentNode` / `buildComponentNode` (`engine.scene.scene_kdl`) via
    `engine.scene.scene_kdl_json` to support nested JSON objects (`key prop=val ...`) and arrays
    (`key { item ... }`, including empty arrays, scalar arrays, object arrays, and nested arrays)
    while keeping top-level scalars and 2–4 numeric tuples inline.
- **Windows cross-compilation & Wine runtime fixes (`bindings.sdl3`, `bindings.wgpu`, `engine.gpu.context`, `engine.hotreload.shader_source`, `engine.meshopt.math_compat`).**
  - Fixed `SDL_PROP_WINDOW_WIN32_HINSTANCE_POINTER` (`"SDL.window.win32.instance"`), normalized `\\`
    separators in `getEmbeddedShaderSource`, added `engine.meshopt.math_compat.libmPtr` for
    DMD/Linux and LDC/Windows `core.stdc.math` parity, and added Windows `WGPU_BACKEND` / Wine
    Vulkan preference plus `WGPU_LOG` callback hooks (`wgpuSetLogCallback` / `wgpuSetLogLevel`).

### Changed

- **`.dfscene` defaults across export, CLI tools, and editor (`ExportPipeline`, `export_main`, `player_main`, `gesc_main`, `editor_app`, `project_manager`, `ProjectConfig`, `scene_picker`, `demo/editor`).**
  - Updated default scene paths and `isChunkPakPath` / `SCENE_SUFFIX` from `.scene.json` to
    `.dfscene` (with `export_main` usage text updated to `GEPK v2`).
- **`Light.range` `@attrRange` disambiguation (`engine.scene.light`).**
  - Aliased `engine.reflect.attrs : attrRange = range` so `@attrRange(...)` UDAs do not collide
    with `Light.range`.
- **`GEPK` v2 per-entry zstd asset pak compression (`engine.assets.pak`, `tools/pak_main.d`, `ExportPipeline`).**
  - Replaced `GEPK` v1 with `GEPK` v2 (`GEPK_VERSION = 2`, 40-byte `PakEntry` records storing
    `PakCompression.stored` / `PakCompression.zstd`, original `size`, and `packedSize`).
  - `buildAssetPak(..., compressionLevel = DEFAULT_PAK_COMPRESSION_LEVEL /* 3 */)` zstd-compresses
    entries before SplitMix64 XOR encryption when smaller (automatically skipping pre-compressed
    formats such as PNG, JPG, OGG, WebP, Zstd, Gzip, Zip, and supercompressed KTX2); `readAssetFromPak`
    and `@nogc` `readMountedAssetNoGc` transparently decompress `zstd` entries on read.
  - Added `PakStats` / `computePakStats`, `--level=<0..9>` in `dawnforge-pak`, pak size/savings
    summary + `gcReclaimToOs` in `ExportPipeline` (`source/editor/build_export.d`), and `GEPK` v2 /
    zstd streaming coverage in `source/engine/assets/pak_tests.d` and `engine.scene.streamer`.
  - Routed remaining direct-disk engine asset loaders (`loadGltfSkinnedCharacterCpu`, `loadGltfSkin`,
    `parseGltfContainer` external buffers, `engine.animation.ecs.assets` `.ozz` archives,
    `AudioClip.loadWav` via `SDL_LoadWAV_IO`, `AudioStream.openOggFile` via `readMountedAssetNoGc`,
    `loadCubeLut`, `loadSplineSetFile`, `loadSceneFile`/`loadPrefabFile`, `Texture.fromTgaFile`, and
    `loadNavMeshFile`) through the mounted `GEPK` VFS.

### Added

- **Off-hot-path GC memory reclamation (`gcReclaimToOs`, `engine.core.gc`).**
  - Added `gcReclaimToOs()` (`GC.collect()` + `GC.minimize()`), returning unused GC pages/pools to the OS
    on both stock druntime GC and `steadygc` (`__sd_gc_defrag`), wired into `GameApp.loadScene`
    (`source/engine/runtime/game_app.d`), `PlayMode.stop` (`source/editor/play_mode.d`), and
    `ExportPipeline` (`source/editor/build_export.d`).

- **Optional live process IPC (`df live`, `AI-8`).**
  - Added `engine.devtools.live_ipc` (`LiveIpcServer`, `pollGameAppIpc`), `live_ipc_cmd`, and
    `live_ipc_set`: a non-blocking, zero-thread local `AF_UNIX` stream socket server (`0600`
    permissions, stale-socket check, single-line KDL request/response protocol) compiled only into
    dev/`DawnforgeLiveIpc` POSIX builds and excluded from release/`StaticSDLDeps`/`NoLiveIpc` builds.
  - Added `df live` (`tools/df/live_cmd.d`) supporting `inspect [--kdl]`, `shot <out.png> [--size=WxH]`,
    `profile [frames=60]`, `pause`, `resume`, `step [N]`, `set <entity> <component.field> <value>`
    (via `engine.reflect` or `TunableRegistry`), and `quit` against `--sock=/tmp/dawnforge.sock`.
  - Wired `GameConfig.ipcPath`, `GameApp.simPaused`/`pendingStepCount`/`frameCounter`, and
    `dawnforge-player --ipc[=<path>]` (`tools/player/player_main.d`), plus `TunableRegistry.setBool`/
    `setVector`, and excluded IPC modules (`NoLiveIpc`) from `dub.json`'s `"player-static"` config.

- **God-file decomposition, scoped `AGENTS.md` & Golden Examples (`AI-7`).**
  - Decomposed `source/engine/scene/scene_file.d` (`1,091` lines) into `engine.scene.file.*`
    (`types`, `validate_fields`, `validate`, `parse`, `write`, `tests`), `scene3d_textured.d`
    (`3,891` lines) into `engine.scene.textured.*` (`types`, `state`, `lifecycle`, `lights`,
    `pipelines`, `culling`, `shadows`, `batching`, `draw`, `tests`), and `source/demo/render_check.d`
    (`5,182` lines) into `demo.render_checks.*` (`13` focused modules), keeping thin public
    re-export facades and removing `scene_file.d` / `scene3d_textured.d` from `LEGACY_LINE_LIMITS`
    in `tools/lint.d`.
  - Split `docs/graphics.md` (~30k tokens) into 7 focused guides under `docs/graphics/`
    (`architecture.md`, `materials-openpbr.md`, `surface-shaders.md`, `shadows-and-lights.md`,
    `post-processing.md`, `open-world-and-outdoor.md`, `decals.md`) with `docs/graphics.md`
    retained as a ~500-token topic map; updated `docs/README.md` and guide links.
  - Trimmed root `AGENTS.md` to `<900` tokens (`2,820` bytes) and added scoped `AGENTS.md` files
    for `source/bindings/`, `source/engine/gpu/`, `source/engine/meshopt/`, and `source/engine/math/`.
  - Added 5 Golden Examples (`examples/golden/01_minimal_3d.d`, `02_ecs_physics.d`,
    `03_surface_shader.d`, `04_headless_sim_test.d`, `05_scene.dfscene`, each `<=80` lines) and
    integrated `golden-check` into `df check --all` (and `--golden-only`).

- **Automated guardrails (`tools/lint.d` expansion, `AI-6`).**
  - Refactored `tools/lint.d` into a structured 9-rule static guardrail runner emitting
    `path:line: [rule-id] message` diagnostics with `--rule=<id>`, `--list-rules`, `--quiet`/`-q`,
    `--json`, `--strict`, `// lint:allow(<rule-id>): <reason>` suppressions, and self-tests.
  - Added 7 new rules alongside `gc-traced-field` and `no-direct-gc-control`: `missing-safe`,
    `no-editor-in-runtime`, `binding-const-ptr`, `no-format-in-hotpath`, `max-file-lines` (with
    grandfathered `LEGACY_LINE_LIMITS` caps for 39 existing >650-line files), `docs-catalog-sync`
    (respecting `.gitignore` / `.git/info/exclude`), and `meshopt-no-std-math`.
  - Integrated structured `[rule-id]` diagnostics and `--rule=<id>` passthrough into `df check`.

- **Code-first content primitives & named presets (`AI-5`).**
  - Extracted pure-CPU `MaterialFlags` and `MaterialParams` into `engine.graphics.material_params`
    (re-exported by `engine.graphics.material`) and expanded `engine.graphics.material_presets`
    with 24 named OpenPBR presets (`matte_white`, `clay_proto`, `concrete`, `concrete_wet`,
    `asphalt`, `brick`, `wood_oak`, `wood_painted`, `brushed_steel`, `chrome`, `copper`, `gold`,
    `plastic_matte`, `plastic_gloss`, `rubber`, `glass_clear`, `glass_frosted`, `foliage`,
    `emissive_warm`, `emissive_cyan`, plus `dry_stone`, `wet_stone`, `moss_stone`,
    `submerged_stone`) and `@nogc pure nothrow` lookup (`materialPresetByName`,
    `materialPresetNames`, `allMaterialPresets`).
  - Added `engine.graphics.arch_shape_spec` (`proc://` URI codec + analytic `Aabb` bounds) and
    `engine.graphics.arch_shapes` (`beveledBox`, `ramp`, `stairs`, `pillar`, `arch`, `hollowRoom`
    returning `MeshData`, `Aabb`, and Box3D convex hull points).
  - Added `engine.scene.lighting_presets` (`day_clear`, `golden_hour`, `overcast`, `night_moon`,
    `studio_neutral`) with `LightingPreset` POD, `lightingPresetByName`, and
    `applyLightingPresetToScene`.
  - Wired named material/lighting presets and `proc://` architectural shapes into
    `WorldBuilder` / `EntityBuilder`, `SceneRenderer` (OpenPBR `MaterialOverride` cache,
    `proc://` `TexMesh` cache, gradient IBL), `PhysicsSimSession` (`triangleMesh`/`convexHull`
    for `proc://`), `GameApp.applyLightingPreset`, `scene_kdl.d` / `scene_file.d` / `scene_load.d`,
    and `WorldOracle` (validating `proc://` URIs and ignoring `hollowRoom` open interiors).
  - Added `df asset presets` and `df asset blender` (`tools/df/asset_cmd.d`) plus
    `assets/scenes/proto_room.dfscene` demonstrating a zero-GLB architectural room in `df sim`.

- **Headless simulation & Textual World Oracle (`AI-4`).**
  - Added `engine.devtools.world_oracle` (`inspectWorld`, `formatOracleText`, `formatOracleJson`,
    `buildShotCamera`) computing world AABBs, near-plane-clipped frustum visibility & viewport
    coverage %, `[file:line]` `SourceOrigin` provenance (both from `WorldBuilder` and KDL
    `*.dfscene` loads via `scene_load.d` / `GameApp.loadScene`), and 8 anomaly detectors
    (`NAN_TRANSFORM`, `ZERO_SCALE`, `FELL_OUT_OF_WORLD`, `MISSING_ASSET`, `NO_CAMERA` /
    `NO_LIGHTS`, `CAMERA_CLIPPING`, `ALL_ENTITIES_OFFSCREEN`, `GC_ALLOCATION`).
  - Added `engine.devtools.contact_sheet` (`downscaleRgba`, `stitchGrid2x2`, `saveContactSheetPng`)
    for pure-D area/bilinear downscaling and 2×2 RGBA8 contact sheet PNG stitching.
  - Added `engine.devtools.sim_harness` (`SimHarness`, `SimConfig`, `ShotResult`) wrapping
    `GameApp`, `InputScript`, `WorldOracle`, and multi-view headless GPU capture (`main`, `top`,
    `side`, `iso`), re-exported from `engine.devtools`.
  - Wired AI-4 simulation/oracle CLI flags into `tools/player/player_main.d` (`--frames=`,
    `--dt=`, `--seed=`, `--inputs=`, `--inspect-at=`, `--shot-at=`, `--shot-size=`,
    `--shot-views=`, `--out=`, `--fall-out-y=`, `--headless-gpu`, `--assert-no-warnings`, `--json`)
    and added `df sim` (`tools/df/sim_cmd.d`) with lazy `dawnforge-player` build and `DF_LOG=warn`.

- **Headless GPU context, offline WGSL validation & deterministic simulation core (`AI-3`).**
  - Added WGPU `WGPUErrorFilter`, `WGPUPopErrorScopeStatus`, `WGPUPopErrorScopeCallbackInfo`,
    `wgpuDevicePushErrorScope`, and `wgpuDevicePopErrorScope` bindings in `bindings.wgpu`.
  - Added `GpuContext.createHeadless`, `GpuContext.isHeadless`, offscreen `Renderer` target
    (`headlessTarget` when `surface is null` with `requestCapture` / `readCapture` intact),
    `App.createHeadless`, `GameApp` headless GPU wiring, and `render-check --headless`.
  - Added `engine.gpu.shader.validateWgsl` (`ShaderCheckResult`) and `df shader check` (backed by
    lazy-built `dawnforge-shader-check` linked only against `wgpu_native` + `SDL3`), validating all
    32 `assets/shaders/*.wgsl` shaders offline in ~0.13s with zero display server.
  - Added deterministic `@nogc pure nothrow` POD `Rng` / `Pcg32` (`engine.core.rng`) wired to
    `GameApp.rng`, `@nogc` synthetic `InputState` injection (`injectKeyDown`/`Up`,
    `injectMouseMove`/`Delta`/`Button`, `injectWheel`), `.inputs` script parser/player/recorder
    (`engine.platform.input_script`), and `dawnforge-player --seed=` / `--inputs=` support.

- **KDL scene format (`*.dfscene`) & reflection-driven validation (`AI-2`).** Added pure-D
  `@safe` KDL subset parser/formatter (`engine.scene.kdl`) with exact 1-based `SourceSpan`
  tracking, `SceneFile` ↔ KDL mapper (`engine.scene.scene_kdl`) with inline strings, nested
  hierarchy, Euler `rot=(p,y,r)` ↔ `Quat.fromEulerYXZ` conversion, and omitted defaults, plus
  reflection schema extractor (`engine.reflect.schema`) and `@choices` UDA
  (`engine.reflect.attrs`). Switched `engine.scene.scene_file`, `chunk_binary`, `gesc`,
  `player_main`, and `asset_reload`/`asset_db` to `.dfscene` (removing legacy `scene.json`
  v1/v2 compatibility per user direction), wired `df scene validate|fmt|schema`, created
  `assets/scenes/arena_01.dfscene`, and added `--format=dfscene` to
  `tools/blender_export_scene.py`.
- **Canonical code-first runtime `engine.runtime` & editor decoupling (`AI-1`).** Extracted
  runtime components (`Name`, `Parent`, `Visual`, `MaterialOverride`, `PhysicsBody`, `Camera3D`,
  `MeshLod`, `ReflectionProbe`, `SourceOrigin`, `worldMatrix`), lighting (`SceneLightSettings`,
  `packLightsFromWorld`), scene loading (`loadSceneIntoWorld`, `loadSceneAdditive`,
  `worldToSceneFile`), physics simulation (`PhysicsSimSession`, `makeAssetResolver`), and
  rendering (`SceneRenderer`, `findCurrentCamera`, `sceneCameraToGpu`) out of `engine.editor.*`
  into `engine.runtime.*` (re-exported by `engine.runtime` and `engine`). Added fluent
  `WorldBuilder` / `EntityBuilder` (`engine.runtime.builder`) with dev-build `SourceOrigin`
  provenance and `GameApp` / `GameConfig` (`engine.runtime.game_app`) supporting both
  windowed and CPU headless (`enableGpu = false`) execution. Removed the old editor definitions
  from `source/engine/editor/*.d`, updated all editor and non-editor callers to import
  `engine.runtime.*` directly, and refactored `tools/player/player_main.d` and
  `examples/external-game/source/app.d` to use `GameApp` + `worldBuilder` with zero
  `engine.editor.*` imports.
- **Unified quiet CLI (`df`) & compiler-driven API index (`AI-0`).** Added `tools/df/`
  (`dub build --config=df`, zero native link dependencies) with `df api` (caches `dmd -X -D`
  AST + docstrings in `.engine/api.json`, decodes mangled types via `core.demangle`, and answers
  package/module/symbol/`--search` queries in <300 tokens) and `df check` (runs `dawnforge-lint`
  plus fast standalone `dmd -unittest -main -i` for targeted modules with automatic fallback to
  `dub test --config=library`, emitting 1 line on pass and normalized `path:line: message` errors
  on failure). Also added `LogLevel.off` and `DF_LOG=trace|info|warn|err|fatal|off` environment
  filtering in `engine.core.log` (`initLogLevelFromEnv()` at startup).
- **AI-native, code-first engine architecture plan (`AI-0..AI-8`).** Added
  [plan-ai-native.md](docs/plan-ai-native.md) (#15 in [roadmap.md](docs/roadmap.md)): a 9-phase,
  handoff-ready blueprint to optimize Dawnforge for agentic programming at minimum token cost
  without MCP (`df` quiet CLI + `dmd -X` API index, `engine.runtime` decoupling from
  `engine.editor`, pure-D KDL `*.dfscene` + reflection validation, headless GPU + offline
  WGSL validation + deterministic `Rng`/`InputScript`, `df sim` Textual World Oracle, procedural
  presets/shapes, expanded `tools/lint.d`, god-file splits + Golden Examples, and optional
  `df live` Unix-socket IPC).
- **ozz archive writing (OZ-15).** `engine.animation.io.archive_writer.OutputArchive`,
  `saveSkeleton`, `saveAnimation`, `saveTrack!T`, `encodeGV4Stream` and `floatToHalf`: the write
  side the native glTF → `.ozz` pipeline needs. Loading then saving any vendored archive is
  byte-identical. The offline oracle (`tools/ozz/golden/offline_gen.cc`, upstream `gltf2ozz` runs
  over four Khronos samples) and its fixtures are committed under `assets/animation/test/`.
- **Offline skeleton building (OZ-16).** `engine.animation.offline`: `RawSkeleton` (joint tree) and
  `buildSkeleton`, byte-identical to upstream's `SkeletonBuilder`.
- **Offline animation building (OZ-17).** `RawAnimation` and `buildAnimation` (key fix-up, sorting,
  compression, iframes), byte-identical to upstream's `AnimationBuilder`.
- **Offline keyframe reduction (OZ-18).** `AnimationOptimizer` (hierarchy-aware RDP decimation with
  per-joint overrides) and raw-animation sampling helpers, byte-identical to upstream.
- **Native glTF animation importer (OZ-19).** `engine.animation.offline.importGltf` /
  `importGltfAnimations` turn a `.gltf`/`.glb` into skeleton and clip `.ozz` archives without the
  C++ `gltf2ozz` (LINEAR/STEP/CUBICSPLINE channels, matrix nodes, clip wildcards, optimizer
  overrides), byte-identical to upstream. glTF parsing helpers now live in
  `engine.animation.gltf_common`.
- **glTF animations import without external tools (OZ-20).** The asset database converts animated
  glTFs under `assets/` to `<stem>_skeleton.ozz` / `<stem>_<clip>.ozz` (settings in the `.meta`
  sidecar, re-import when stale); `dawnforge-animc` (`dub build --config=animc`) does it from the
  shell; the editor's **Import animations** button uses the native importer.
- **Additive animation import (OZ-21).** `buildAdditive` (delta to the first key or to the skeleton
  rest pose), the `additive` / `additiveReference` import settings and `dawnforge-animc
  --additive[=skeleton]`, byte-identical to upstream.
- **Offline tracks and root-motion extraction (OZ-22).** `RawTrack!T` with sampling, keyframe
  reduction and `buildTrack`, plus `MotionExtractor`; glTF imports can write
  `<stem>_<clip>_motion_track.ozz` (`motion` settings, `dawnforge-animc --motion…`). This completes
  the pure-D glTF offline pipeline (plan §15), byte-identical to upstream `gltf2ozz`.
- **`.ozz` as an automatic cache of the glTF.** `engine.animation.offline.ozz_cache`: development
  (`debug`) builds regenerate a stale `<stem>_*.ozz` from its glTF when `loadSkeletonFile` /
  `loadAnimationFile` read it (no editor needed), and the exporter regenerates every stale cache
  before bundling, failing the export on a broken glTF. Release builds only read `.ozz`.

### Changed

- **Animation offline pipeline planned.** [plan-ozz-animation-port.md](docs/plan-ozz-animation-port.md)
  gains §15 (OZ-15 … OZ-22): a pure-D, byte-exact port of the glTF half of ozz-animation's offline
  pipeline (archive writing, skeleton / animation builders, optimizer, `gltf2ozz` importer, additive
  clips, root-motion tracks) to drop the external `gltf2ozz` tool. `fbx2ozz` and the JSON config
  front end stay out of scope.

### Removed

- `engine.animation.gltf2ozz` (wrapper around upstream's external `gltf2ozz`), replaced by the
  native importer (OZ-20).

## [1.1.1] - 2026-12-02

### Changed

- **Leaner agent instructions.** [AGENTS.md](AGENTS.md) shrinks from ~22 KB to ~10 KB: the GC policy reference
  (primitives, measured numbers, steadygc tiers) moves to [docs/gc-policy.md](docs/gc-policy.md), and the stale
  directory tree gives way to the module map of the docs index. Every rule is kept.
- **Docs index.** [docs/README.md](docs/README.md) is now a lookup index: task → doc → code routing, an
  `engine.*` module map, and a catalog of every doc with its size in tokens and its status (four docs were
  missing from it).
- **Plan status lines.** [plan-navigation-recast.md](docs/plan-navigation-recast.md) (delivered via the C shim),
  [plan-ozz-animation-port.md](docs/plan-ozz-animation-port.md) (done) and roadmap item #5 (done) no longer
  claim pending work.

### Removed

- A non-English planning document from `docs/`; all documentation is in English.

## [1.1.0] - 2026-12-01

### Added

- **Pipeline warmup** (`engine.scene.pipeline_warmup`, [graphics.md](docs/graphics.md#pipeline-warmup-enginescenepipeline_warmup)).
  `PipelineWarmup` builds behind a loading screen the render pipelines that `Scene3DTextured`, the terrain and
  the post effects otherwise build on the first draw that needs them (a 5-15 ms hitch each). The game adds what
  it draws (`add` for static buffers, batches and particles, `addSkinned`, `addTerrain`, `addEffects`) and the
  engine derives the variants from the draw code itself: material render state, mesh layout and vertex colors,
  closed meshes, attached decals and parallax, GTAO and the materials it covers, the SSR prepass and depth-equal
  redraw, shadow casters (stock, masked, displaced, batched table), GPU culling, and the GTAO / volumetric / tone
  map / auto exposure / SMAA / CMAA2 / FXAA quality / sharpening / opaque snapshot passes of the current
  settings. `step(scene, renderer, budgetMs)` builds within a time budget and `progress` drives a loading bar.
  Existing pipelines are skipped, so running it again after a graphics options change builds only the new
  variants.
- **On-demand pipeline reports.** Each pipeline `Scene3DTextured` builds while encoding a frame is logged with
  the code path, CPU time and variant (`Pipeline created on demand in scene.end.opaque (6.9 ms): color shader=0
  layout=48 ... decals=1 ...`), counted in `RenderStats.pipelinesOnDemand`, `pipelinesOnDemandTotal()` and the
  profiler counter `scene.count.pipelinesOnDemand`, and passed to the optional `onPipelineCreated` hook
  (`PipelineCreateInfo`: `PipelineKey`, `CreateSite`, time, `duringWarmup`, `onDemand`).
- `render-check --check=pipelinewarmup`: after the warmup of a scene using every lazy path, 90 frames build no
  pipeline; a second warmup queues nothing and an options change queues only the new variants.

### Changed

- A missing pipeline variant now builds only the vertex layout the draw needs, instead of the stride-32 and
  stride-48 pipelines together: each on-demand creation costs one pipeline instead of two.
- A full variant table (128 entries) is warned about once, instead of on every draw.

## [1.0.1] - 2026-11-30

### Changed

- **Renamed to Dawnforge.** The DUB package is `dawnforge` (was `game-engine`) and the binaries and tools are
  `dawnforge-*` (`dawnforge-editor`, `dawnforge-player`, `dawnforge-gesc`, `dawnforge-texc`, `dawnforge-pak`, ...).
  Games that depend on the engine must change the dependency key in their `dub.json`. File format ids
  (`game-engine.scene`, `.asset`, `.splines`, `.project`) and `~/.config/game-engine` are unchanged, so existing
  content keeps loading. The repository moved to `leotada/dawnforge`.

## [1.0.0] - 2026-11-30

First tagged release. It covers all the work in the repository up to this date: the OpenPBR renderer with
clustered lighting, shadows, outdoor rendering, water and decals; the ECS; Box3D physics; skeletal animation;
Recast navigation; audio; the visual editor; world chunks and streaming; hot reload; the profiler; and release
export for Linux, Windows, macOS and the Web. The README is rewritten for the release.

The sections below list the changes made since the earlier development milestones, which follow them.

### Profiler (`docs/profiling.md`)

- **Worker threads:** `registerProfilerThread(name)` / `unregisterProfilerThread()` send a thread's
  `profileZone`s to the frame thread through a lock-free ring per thread. `profilerEndFrame` drains them into
  `"<thread>.<zone>"` sample rows (report, `profilerVisit`, overlay) and into the trace on a track per thread.
  `JobQueue` workers register themselves; `JobQueue.start` takes an optional `name` ("jobs").
  `ProfileEvent.thread` and `profilerThreadDropped()` are new.
- **Flight recorder:** `startProfilerRing(frames = 30, maxEventsPerFrame = 4096)` keeps the last N frames of
  events in a preallocated ring; `profilerRingJson()` dumps them as Chrome Trace JSON with a `"frame N"` marker
  per frame, `profilerRingVisit` walks them without allocating (`stopProfilerRing`, `profilerRingFrameCount`,
  `profilerRingOverflow`).
- **First-use creation zones:** lazy pipeline, bind group and target creation inside the frame now has its own
  zone (`scene.create.pipeline`, `shadow.create.pipeline`, `post.create.*`, `sprite.create.bindGroup`,
  `ui.create.bindGroup`, ...), so first-use spikes are named.
- **GPU frame counters** (`engine.gpu.frame_stats`): `gpuFrameStats()` returns what the last frame asked of wgpu
  (passes, draws, multi-draws, dispatches, pipeline / bind group / buffer binds, queue writes and bytes, objects
  created), counted by inlined wrappers in `bindings.wgpu` (`wgpuCallStats`). With the profiler on they are pushed as
  `gpu.count.*` rows of the new `ZoneKind.counter` (`profileCount!"name"(n)`). `openworld-bench --gpu-profile`
  prints them.
- **Profiling guide** (`docs/profiling-guide.md`): turning the profiler on, instrumenting game code, and recipes for
  slow frames, hitches (flight recorder), worker threads and build comparisons.
- **`RenderStats.staticMultiDraws`** counts the GPU-culled static multi-draws; the `drawCalls` and
  `staticRangesDrawn` comments now say that a multi-draw is one `drawCalls` entry and its indirect records go to
  `staticRangesDrawn`.

### Window and display queries (`docs/window-and-displays.md`)

- **`engine.platform.display`**: `listDisplays`, `queryDisplay`, `displayCount`, `primaryDisplayId`, `displayIds`
  and `listFullscreenModes` expose each monitor's name, bounds, usable bounds, content scale, orientation and its
  desktop / current `DisplayMode` (resolution, pixel density, refresh rate with the exact fraction). All
  `nothrow @nogc`, filling caller-provided buffers.
- **`Window.info()`** returns a `WindowInfo` snapshot (pixel and window-coordinate size, position, pixel density,
  display scale, display id, refresh rate, state flags). New getters: `logicalSize`, `position`, `pixelDensity`,
  `displayScale`, `displayId`, `display`, `refreshRate`, `isMinimized`, `isMaximized`, `isBorderless`,
  `isResizable`, `isHidden`, `hasInputFocus`, `hasMouseFocus`.
- **HDR info**: `Window.hdr()` / `WindowInfo.hdr` (`WindowHdr`: enabled, SDR white level, headroom, `peakLevel`),
  `Window.hdrEnabled()` and `DisplayInfo.hdrEnabled`. Informational: the swapchain stays SDR.
- SDL3 bindings for the display API (`SDL_GetDisplays`, `SDL_GetCurrentDisplayMode`, `SDL_GetFullscreenDisplayModes`,
  ...) and `SDL_DisplayMode`.

### Material decals (`docs/graphics.md`, "Material decals")

- **Decals are applied by the lit shaders before lighting**, culled into the light clusters, instead of being drawn
  as a screen-space pass. They now show on SSR materials and glass, which that pass ran before (Viatura VI: bullet
  holes and scratches vanished on car paint, chrome and windows), and are lit like the rest of the surface.
- **Material response** (`DecalStyle`): `normalBlend`, `coatRemoval`, `transmissionBlock`; `wetness` now scales the
  surface's rain response. `DecalRenderer.create` takes optional per-texel ORM layers.
- **Receiver channels:** `DecalStyle.channels` against `MaterialParams.decalChannels` and
  `TerrainRenderSettings.decalChannels`.
- **Breaking:** `DecalRenderer.attach(scene)` replaces `attach(scene, renderer, system)`. `decal_pbr.wgsl` and the
  decal post-opaque draw are gone. Decals look different (full surface lighting). Custom hook geometry no longer
  receives them unless it includes `common/decals.wgsl`. `MaterialParams._pad15` is now `decalChannels`.
- `render-check` gains `decals`.
- **Object decals**: `DecalSystem.spawnOn` / `spawnOnWorld` bind a decal to a `DecalTarget` (`createTargets`),
  in the mesh-local space of the instances drawn with it (bind pose when skinned). Marks follow rigid motion,
  moving pieces and animation with no per-frame update and never paint a neighbour. `clearTarget`,
  `releaseTargets`, `perTargetLimit` (64). `DecalSystem.create` and `DecalRenderer.create` take the object
  decal capacity and the target count; `DecalSystem.clear` now also removes object decals. Frame binding 21
  holds the per-target ranges. WGSL: `applyDecalsEx` (object and world decals); `applyDecals` keeps its
  signature and handles world decals only.
- **Decal normal frame from screen derivatives** for world decals too, instead of the decal X axis projected on
  the surface: the normal map follows the texture as it lies on the surface. Same image on surfaces facing the
  projection; up to 10 levels apart on steep ones hit by a vertical projection. `render-check` gains a normal
  frame case (rotated world and object decals against authored tangents).
- **Per-instance receiver mask:** `DecalReceiver.channels`, ANDed with `MaterialParams.decalChannels`. It is the
  last argument of `drawMatrix` (after `lod`), `drawSkinned`, `drawSkinnedCharacter` and `drawSubMesh`, and is
  set by `ModelInstance.decalChannels` and `StaticInstanceDesc.decals`. Draw characters and cars without the
  channel of ground marks.
- **`TexInstanceData` is 112 bytes** (was 96): `decalTarget`, `decalChannels` and two reserved words, at
  vertex location 13. No measurable GPU cost in `openworld-bench` (RX 6600). `StaticInstanceBuffer.updateInstance`
  now rewrites only the transform and tint; `custom` keeps its build value instead of resetting.
- **Fix:** `proceduralDecalLayers` wrote the normal map Y flipped (bumps lit as dents along the texture's V axis).
  New `decalNormalFromHeight` builds a decal normal map from a height field, with the height in alpha.
- **Decal record is 240 bytes** (was 192): `uvXform`, `params5`, `params6` for the coming parallax, trails and cutout
  (defaults change nothing). The bounding radius moved from `params2.w` to `model[3].w`, next to the centre, so the
  cluster cull's sphere test reads one cache line per decal: 0.306 → 0.174 ms at 2048 decals (`render-check --bench`,
  RX 6600).
- **Decal parallax:** `DecalStyle.depthScale` turns on parallax occlusion mapping over the height field in the
  normal map alpha, for world and object decals; it fades out with distance. The decal shaders compile it in
  only when a normal layer has a height field (`DECAL_PARALLAX` override, `RenderState.decalParallax`).
  `proceduralDecalLayers` now carries heights; `outdoor` carves its impact cracks. `render-check` gains a
  parallax case and a parallax stack benchmark. WGSL: `accumulateDecal` takes the world position.
- **World decal groups:** `DecalSystem.create(groupCapacities[])` and `DecalStyle.group` give each kind of mark its
  own ring (quota); a full group overwrites only its own oldest decal. `groupLiveCount`, `clearGroup`. Breaking:
  `DecalSystem.head` is gone (`groups[g].head`).
- **Decal UV transform and edge fade:** `DecalStyle.uvScale`, `uvOffset` and per-axis `edgeFade` (0 = hard edge);
  the decal sampler now repeats. `spawnAligned` orients a decal by a forward direction; `buildBasis` builds its
  matrices from a basis. `render-check` gains a seam check (two half decals vs one).
- **`DecalTrail`:** continuous marks along a path from world decals, with a texture that runs on and mitered joints
  (the shader clips each box by the joint bisectors, `params6`). `render-check` compares a straight trail with one
  long decal (identical) and checks a half-transparent curve for gaps and double cover.
- **Decal cutout:** `DecalStyle.cutout` discards the surface where the decal's alpha reaches it (holes through glass
  or sheet metal); the terrain ignores it. **Breaking (WGSL):** `DecalSurface` gains a last field `cut`; custom
  shaders that construct it must pass `0.0`. `render-check` checks a hole on an opaque panel and on glass.

### Background jobs (`docs/game-development-guide.md` §7.3, `docs/profiling.md`)

- **`engine.core.jobs.JobQueue`**: a fixed-capacity queue of `@safe nothrow` jobs run by worker threads.
  `submit!fn(&ctx)` returns a ticket at once (null when full), `isDone` polls, and `finish` waits, frees the
  ticket and returns the run time for `profileSample`. `start(0)` and WebAssembly run jobs inline.
- `docs/profiling.md` "GPU clocks and CPU spikes": a CPU spike lets the GPU drop its clock, so the next GPU
  frame is slow in every pass. Measured with Viatura VI's crash deformation on an RX 6600.

### Mesh uploads (`docs/graphics.md`, "Deformable meshes")

- **Linear closed-mesh test**: `isClosedMesh` uses a hash and per-vertex buckets instead of sorting, and is
  `nothrow @nogc` with one reused scratch block per thread. It gives the same answers and is 8 to 9 times faster
  (65,536 triangles: 13.3 to 1.55 ms). `closed-mesh-bench` compares it with the old version.
- **Known closedness**: `TexMesh.fromData(..., shadowIndices, Closedness.closed / .open)` skips the test (default
  `Closedness.detect`). Built-in primitives declare theirs. LOD chains test only their full level: object LOD parts
  used to run the test twice, glTF LOD chains on every level at once.
- **`TexMesh.derive(gpu, source, verts)`**: a deformable copy that uploads only its vertices and shares the index,
  shadow index and color buffers by reference count (`retainBuffer` / `releaseBuffer`). `nothrow @nogc`. Meshes can
  be destroyed in any order, and `setVertexColors` on a shared mesh gives it its own buffer. Viatura VI's first crash
  of each car used to cost 19.2 ms in `deform.upload`, 17.7 ms of it in the closed-mesh test.
- `render-check` gains `derive`.

### Vegetation cost (`docs/graphics.md`, "Cheap trees and foliage")

- **Closed meshes draw front faces only** (default on): `TexMesh.closed` is tested at upload, and double-sided
  materials cull back faces on closed meshes in color and shadow passes. Opt-out `Material.drawClosedBackFaces`.
- **One shadow tap for thin walls** (default on): thin-walled subsurface no longer runs a second 3×3 PCF and a
  shadow-map thickness read. Opt-out `MaterialFlags.fullBackShadow` (bit 24).
- **Batched displaced shadow casters** (default on): static GPU-culled casters with the same surface shader draw in one
  multi-draw per shadow view when the vertex hook reads only `surfaceParams`. Opt-out `Scene3DTextured.batchShadowCasters`.
- **Shared surface parameters**: every material's `surfaceParams` live in shared chunk buffers uploaded once per frame
  (`engine.graphics.surface_params`); `updateSurfaceParams` no longer issues its own queue write.
- **Whole-object LOD** (opt-in): `buildObjectLod` / `uploadObjectLodPart` (`engine.graphics.object_lod`) give every part
  of an object one LOD chain with shared errors, part dropping and an optional merged vertex-colored far level;
  `StaticInstanceDesc.objectId` culls and picks the level of all parts from the whole object's sphere.
- **Faster GPU culling**: the per-group LOD sum is a workgroup scan, groups are split into 64-block parts instead of 16.
  `gpu.staticCull` in Viatura VI: 0.31 to 0.20 ms.
- Viatura VI at 1080p: plants from 2.05 to 0.88 ms of GPU, frame from 9.24 to 7.71 ms.
- `render-check` gains `shadowbatch`, `backfaces`, `thinwall` and `objectlod`.

### Rendering features (opt-in, `docs/plan-viatura-rendering.md`)

- **Foundation**: bindings for indirect / multi-draw-indirect draws, indirect dispatch, BC formats and WGSL override
  constants; optional device features requested only when available (`GpuContext.hasFeature`); `MaterialParams` grows
  to 240 bytes (surface options block); new `render-check` config with GPU pixel checks.
- **Stars** (default on): the night sky draws round stars with a jittered center and a smooth falloff, at least one
  pixel wide (`SkyInputs.pixelAngle`). The only default image change. They were hard-edged voxel slivers.
- **sRGB color textures** (`TextureDesc.srgb`, `TextureDesc.mippedSrgb()`, `GltfImportOptions.srgbColor`, `srgbAlbedo` for
  terrain and decals): hardware decode and mips averaged in linear light. `PostSettings.outputTransfer = srgb` selects
  the exact display curve. Defaults are unchanged.
- **Quality FXAA and sharpening** (`PostSettings.aaMode = AaMode.fxaaQuality`, `fxaaSubpix`, `sharpness`): edge-end
  search FXAA (0.09 ms at 1080p) and contrast adaptive sharpening after any AA mode (0.05 ms). Defaults unchanged.
- **Alpha mask** (`RenderState.alphaMask`, `MaterialParams.alphaCutoff`): discard in color and in every shadow map
  (dynamic, skinned, static, `displaceEx`), coverage-preserving mips (`TextureDesc.alphaCoverage`) and glTF
  `alphaMode` import (`GltfImportOptions.alphaModes`). Off by default.
- **GPU culling for static instances** (`StaticBuildOptions.gpuCull`): per-instance culling and LOD in compute, indirect
  multi-draws for the camera and the directional shadows, CPU fallback. `Material.displacementBound`. Off by default.
  16-bit index buffers with an odd index count are now padded on upload.
- **Post pass inputs** (`PostPassDesc`): custom passes can read scene depth, camera matrices, rebuilt normals and named
  targets at reduced resolution. Custom passes keep insertion order after a removal. Existing `addPostPass` is unchanged.
- **Ambient occlusion (GTAO)**: `Renderer.ambientOcclusion()`, off by default. Ambient light only, no depth prepass, no
  temporal data; radius, intensity, quality and half resolution. Outdoor demo: `--ao`.
- **GTAO on SSR materials** (`AoSettings.ssrMaterials`, on by default): car paint, chrome and puddles occlude and are darkened;
  their color also reaches the opaque snapshot, so reflections and refraction see them. One extra draw of those batches.
- **Anti-tiling** (`MaterialFlags.antiTiling`, `MaterialFlags.objectUvOffset`, `TerrainLayer.antiTiling`,
  `TerrainRenderSettings.macro*`): hex-tiling (Mikkelsen 2022) reads albedo, metal-roughness, normal and occlusion three
  times with random offsets and rotations, so a tiling texture shows no period; normals are rotated back into the
  tangent frame. Meshes can also shift their UV per object, from their position. The terrain adds a world-space macro
  noise on brightness, saturation and roughness. `MaterialParams` grows to 256 bytes. All off by default.
  Cost: about +0.45 ms of GPU on a 1600×900 terrain with five hex layers.
- **SMAA 1x and CMAA2** (`AaMode.smaa`, `AaMode.cmaa2`) and **specular antialiasing** (`GltfImportOptions.specularAa`,
  `specularAaTexture`, `MaterialFlags.geometricSpecularAa`). Off by default.
- **Vertex color**: `TexMesh.setVertexColors`, `SkinnedMesh.setVertexColors`, `GltfImportOptions.vertexColors` (`COLOR_0`),
  `SurfaceIn.vertexColor`. Separate stream: meshes without colors are unchanged. An empty color list is a no-op (debug builds
  asserted when loading a skinned character without `COLOR_0`).
- **Volumetric light** of the sun and the clustered lights (`Renderer.volumetrics`, `VolumetricSettings`), at half or quarter
  resolution. Off by default. Outdoor demo: `--volumetric`.
- **Auto exposure** (`PostSettings.autoExposure`, `Renderer.resetAutoExposure`) and **3D color tables** (`Renderer.setColorLut`,
  `clearColorLut`, `loadCubeLut`, `PostSettings.lutStrength`). Off by default.
- **Soft, lit and animated particles** (`MaterialFlags.soft`, `litParticle`, `flipbook`; `MaterialParams.softDistance`, `lightWrap`,
  `flipbookGrid`, `flipbookBlend`; `flipbookFrames`, `flipbookFps` and start frame in `ParticleDesc` / `ParticleEmitter`). Off by default.
- **BC7 / BC5 textures** (`game-engine-texc`, `Texture.fromKtx2Bytes`, `TextureDesc.compressed`,
  `GltfImportOptions.compressedTextures`): KTX2 files with mips and optional zstd, a quarter of the memory, RGBA8 fallback on the
  CPU. BC5 normal maps rebuild Z (`MaterialFlags.normalXy`). Off by default.
- **Thin geometry** (`MaterialFlags.thin`, `MaterialParams.thinRadius`, `thinPixels`): wires keep a minimum width on screen, with
  dithered or blended coverage. Off by default. Shadow maps draw the original geometry.
- **GPU culling** splits groups above 1,024 instances, so `gpu.staticCull` no longer grows with the largest group
  (0.81 to 0.30 ms in a city with 205,000 instances). Hi-Z occlusion was built and measured, and left out because it cost more
  than it saved (`docs/graphics.md`).
- **Compatibility**: `MaterialParams` is 240 bytes (was 208) and its uniform buffer is visible to the vertex stage, so code that
  copies the material layout or builds its own bind group layout must follow (`MATERIAL_PARAMS_SIZE`). Particles with
  `flipbookFrames` use the instance `custom.w` as the frame number instead of the rain shelter, and draw the top of the frame up.
  New function parameters (`parseGltfMesh`, `uploadOptimizedMesh`, `composeCustomPostShader`, ...) are optional.
- **Licenses**: SMAA (MIT, with its tables), CMAA2 (Apache-2.0) and the CAS formulation (MIT) are listed in
  `docs/third-party-licenses.md`.

### Engine bug fixes

- **Log formatting** (`engine.core.log`): `%s`/`%d`/`%08x`/`%.3f` placeholders are now substituted (they were printed
  literally); arguments without a placeholder are still appended. Floats, `bool`, `long.min` and `ensure()` messages
  print correctly.
- **`FrameArena.fmt`** returns `null` on overflow instead of aborting with a `RangeError`.
- **`Timers`**: a timer created by a callback that canceled its own timer is no longer deactivated, and a repeating
  timer with a tiny interval no longer stalls on a large `dt`.
- **`FlyCamera.right()`** follows yaw at any pitch (it jumped to +X near the poles).
- **`InputMap`**: names longer than 32 bytes no longer leak a slot per `bind` (limit 64, longer names are rejected);
  invalid kinds/codes are rejected (also from JSON); names are JSON-escaped; axis bindings report press/release edges;
  axis bindings add no second deadzone by default; `bindingAt` leaves its output untouched on failure.
- **Input pumped before present** (`App.pumpEvents`): key/mouse/gamepad edges, motion, wheel and text are delivered by
  the next `pollEvents` instead of being dropped (`InputState.beginLateEvents`).
- **Component serialization** (`engine.reflect.serialize`): enums are read/written with their real size (a `ubyte` enum
  overwrote its neighbours), nested structs and fixed arrays are serialized (they were dropped, e.g.
  `PrefabInstance.prefabGuid`), and unsigned integers above `long.max` load. Registering two different structs with the
  same name is an error instead of silent memory corruption.
- **Hot reload with a changed component layout**: `SceneWorld.unregisterType` forgets the old layout, so a reloaded
  component gets its new size, fields and defaults (they stayed those of the first load).
- **Script lifecycle**: methods not marked `nothrow` were silently never called (no attributes are needed now,
  unsupported signatures do not compile, exceptions are logged); `onLateUpdate` runs; `onStart` runs for components added
  during play; systems run by `order`; spawning or destroying entities inside a callback no longer skips or corrupts
  components; a module that fails to load no longer loses the script state. Script ABI bumped: rebuild game modules.
- **Parent cycles** in a scene file are a validation error (`parentCycle`), and `worldMatrix` no longer recurses forever
  on a cycle made at run time.
- **Scene save/load**: `@entityRef` fields are stored as file ids and remapped on load (they kept the ids of the saving
  session); `PrefabInstance` is no longer dropped in a fresh world; a load that fails midway leaves no entities behind;
  loaded entities get ascending ids in file order.
- **Prefab overrides**: every field of Transform, Name, material, light, physics and custom components is diffed and
  re-applied on prefab hot reload (most were lost), and entities are matched by hierarchy and name, so recycled ids,
  deleted children or ids other than 1..n no longer move overrides to the wrong entity.
- **`CharacterController`**: jumps reach their full height (the ground probe canceled them after one frame), falling near
  the ground no longer hovers, and ground friction does not apply in the air.
- **Physics bodies**: cylinder bodies are centered on their position (the base was there), hull/cylinder bodies with
  unusable input return a null body instead of one without shapes, and body getters/setters accept destroyed bodies.
- **Scene physics** (`PhysicsSimSession`, player and Simulate): colliders use the entity's world pose and scale (parents
  and scale were ignored), and the body of a destroyed entity is removed instead of driving whoever reuses its id.
- **Static ECS `World`**: `set` on a dead entity is ignored (the component leaked into the next entity with that id) and
  `ComponentStore.add` overwrites instead of adding a duplicate entry.
- **Player**: physics steps at a fixed 60 Hz independently of the display rate and uses the scene's gravity; a scene that
  fails validation on hot reload really keeps the running one.
- **`AudioMixer`**: the `VoiceId` of a voice that ended no longer controls the next one in its slot, the last chunk of a
  voice with DSP is heard, a stream's last frames are not dropped at end of file, and DSP supports up to 8 channels.
- **`WorldStreamer`**: a load canceled after its asset step releases its assets, internal arrays stay bounded while
  travelling, unloading a chunk does not destroy entities that reuse its ids, and a released navmesh tile is loaded again
  on the next visit.
- **Renderer**: a screenshot requested on a frame that cannot be presented (or that is resized) waits for the next one
  instead of saving garbage, and `setViewport` keeps its scissor inside the target.
- **Physics events**: contact/sensor end events of a destroyed body keep its entity id.
- **Small fixes**: `PodBuffer.put` of one of its own elements while growing, `Mat4.inverse` of very small scales, and a
  32-bit overflow in the BMP size check.

### Other changes

- **`Font.loadFromFileCached`**: keeps the pre-baked glyph atlas in a file, so later loads skip the ~0.85 s of SDF
  rasterization. The cache is keyed by font bytes, size, mode, hinting and SDL3_ttf version, and rebuilt when damaged.
- **Baked BRDF LUT**: the 128² IBL lookup table is embedded (`assets/shaders/common/brdf_lut_128.bin`) instead of
  integrated on the CPU by every `IblEnvironment` and `DynamicIbl` (~0.9 s each in a debug build). A unittest compares
  it with the integrator; rebake with `dub test --config=library --d-version=BakeBrdfLut`.
- **`optimizeMesh` no longer measures by default**: the `before`/`after` ratios (ACMR, ATVR, overfetch, overdraw) are
  filled only with `MeshOptSettings.stats`. The overdraw figure rasterized every imported mesh twice.
- **Web export rework** (`docs/export-guide.md` 4.7): `--target=web` now builds with one LDC 1.43+ command linking
  through `emcc` (emdawnwebgpu, JSPI), supports `--project`, asset paks, `--scene` and `--link-flag`, and writes
  `index.html`. `App.pollEvents` paces frames on web, streaming decodes without threads, and the player sources
  compile for 32-bit targets. Not yet verified with a real Emscripten toolchain or in a browser.
- **Native frame profiler** (`docs/profiling.md`): `engine.devtools.profiler` adds hierarchical CPU zones
  (`profileZone!"name"()`, `@nogc`, off by default), external samples (`profileSample`), mean/p50/p95/p99/max per zone
  (`profilerReport`, `profilerVisit`, `DebugOverlay.addProfiler`) and Chrome Trace Event export (`startProfilerTrace`,
  `profilerTraceJson`, opens in Perfetto). `engine.gpu.gpu_profiler` measures GPU passes with timestamp queries
  (`gpuScope`, `gpuPassScope`, `gpuComputeScope`, `gpuFrameScope`), resolved into async readback buffers, no stalls.
  `GpuContext` now requests `TimestampQuery` + the native in-encoder / in-pass features when available
  (`timestampsSupported()`; `ENGINE_NO_GPU_TIMESTAMPS=1` opts out). The renderer, `Scene3DTextured` (shadows, every
  scene pass and segment), post, terrain, decals, water, IBL, UI and `PhysicsWorld.step` (Box3D `b3World_GetProfile`
  as `box3d.*` samples) are instrumented. New bindings: timestamp queries, `ResolveQuerySet`, `CopyBufferToBuffer`,
  `HasFeature`, `QueueGetTimestampPeriod`, `b3World_GetProfileD`.
- **Static props: fewer redundant state changes.** `drawStatic` and `encodeStaticShadow` bind pipeline, material,
  vertex and index buffers once per (mesh × material) group instead of once per visible cell run, and the shared
  instance buffer once per pass. Same draw count, same image; in viatura-VI (~2,500 draws/frame)
  `renderer.submit.finish` dropped from 2.61 to 1.96 ms and the frame from 10.0 to 9.15 ms.
- **Static props: cell-level culling.** `StaticInstanceBuffer` keeps per-cell bounds; each view (camera and every
  shadow cascade) tests the cells first (`markVisibleCells`) and skips the ranges of invisible cells in
  `collectVisibleRuns`. Same runs, same order. viatura-VI (25k ranges): `scene.shadows.encode` 1.08 → 0.49 ms,
  `scene.end.opaque.static` 0.34 → 0.20 ms.
- **Dynamic batches share one per-frame instance buffer.**
  - Previously every (mesh, material, lod) batch owned a vertex buffer and uploaded it with its own
    `wgpuQueueWriteBuffer`, about 300 per frame in viatura-VI. Each write costs a staging allocation in wgpu.
  - Batches now get regions of one buffer, written once per upload phase (shadows, `end`). The transparent re-sort
    rewrites its region in place.
  - `scene.shadows.prepare` 0.58 → 0.30 ms, same image.
- **Partial opaque snapshots** (`Renderer.snapshotOpaque(frame, SnapshotParts)`): decals copy only depth, and water
  copies color level 0 and depth, without the mip pyramid. `gpu.snapshotOpaque` 1.05 → 0.78 ms (debug), same image.
- **Receiver-aware cascade caster culling** (`CascadeSettings.receiverCulling`, on by default; `receiverDrop` = 30 m):
  - Casters go into a cascade only if their bounds, swept along the shadow direction, reach the camera slice that
    cascade shades. This covers static ranges and cells and dynamic instances.
  - viatura-VI: shadow draws 1512 → 751, static shadow instances 25.2k → 4.1k, cascade GPU 1.44 → 0.74 ms.
    The image is pixel-identical.
- **Fix: foliage SSS thickness past the shadow range.** `sampleDirShadowBackAndThickness` read the last cascade even
  beyond `fadeEnd`, where shadows are already off. Distant foliage translucency therefore depended on how far that
  cascade's light box happened to reach, and changed as the camera turned. It now fades out with the shadow.
- **Shadow diagnostics:** `RenderStats.shadowStaticInstancesDrawn` and per-cascade `cascadeDrawCalls` /
  `cascadeDynamicInstances` / `cascadeStaticInstances`; profiler zones `scene.shadows.encode.cascadeN` and GPU scopes
  `gpu.shadows.cascades.cN`.
- **LDC 1.43.0 verified** (`docs/dmd-inline-crash.md` › Installing a newer LDC than the distro ships): release builds of
  `player` / `gesc`, `dub test --config=library` and `--assert-no-gc` pass. The editor must be linked against the shared
  druntime (`-link-defaultlib-shared`) because the static druntime of 1.43 has no `rt_loadLibrary` (hot reload).
- **DMD 2.114.0 support** (`docs/dmd-inline-crash.md` › Status on DMD 2.114.0): the debug build segfaulted (backend
  stack overflow) in `engine.gpu.sky`, `engine.graphics.decals` and `engine.terrain.renderer`. The preprocessed shader
  sources in `engine.gpu.shaders` are now `immutable string` globals instead of `enum`s. **Rebuild
  `libsymgc-cards.a`** (`tools/build_symgc.sh dmd`) after upgrading DMD: the 2.113 build does not link against the
  2.114 druntime. The 2.113 `-inline` SIMD crash is still present in 2.114; keep its workaround.
- **`Scene3DTextured` batch table grows on demand** (`docs/graphics.md` › Batch table): a full `(mesh, material, lod)`
  table used to drop extra draws for the rest of the frame and warned only once per scene. It now doubles (`@nogc`,
  malloc) up to `Scene3DTextured.MAX_BATCHES_HARD` (65,536). `create(gpu, maxBatches, createIbl)` keeps its signature;
  `maxBatches` is now the initial capacity. The new `batchStats()` returns `BatchStats { used, peak, capacity, growths,
  droppedDraws }`. Drops past the ceiling are counted in `RenderStats.droppedDraws` and warned on every frame that drops.
  Per-batch GPU instance buffers are now created on first upload instead of in `create`.
- **Multithreaded NavMesh bake** (`NavBakeConfig.threads`, `docs/navigation-guide.md`): tiles are built on worker
  threads and committed serially in tile order, so the `.navmesh` is byte-identical to the serial bake (tested on the
  direct and TileCache paths). `1` = serial (default), `0` = all hardware threads. ~6-8x faster on a 16-thread machine
  in the test terrain. `NavBakeConfig` (C) gains a trailing `threads` field: **rebuild `librecast_shim.a`**
  (`tools/build_sdl3_deps.sh`) after pulling.
- **Restore the `NavTileCache` from a `.navmesh`** (`saveNavMeshToBytes(mesh, tc, out)`, `saveNavMeshFile(mesh, tc, path)`,
  `loadNavMeshAndCacheFromBytes`, `navSaveMeshAndTileCacheToBuffer` / `navLoadMeshAndTileCacheFromBuffer` in the shim):
  format v2 appends the cache params, compressed layers and off-mesh links, so dynamic obstacles work after loading
  without a re-bake. v1 files and the mesh-only readers are unchanged; truncated data is rejected.
  **Rebuild `librecast_shim.a`** (`tools/build_sdl3_deps.sh`) after pulling.
- **Navigation off-mesh links** (`engine.nav.types.NavOffMeshConnection`, `bakeNavMesh(..., triAreas, links)`,
  `navBakeGeometryEx` in the Recast shim, `docs/navigation-guide.md`): bake jump / ladder / drop connections into the
  navmesh. They are stored in the tile data (kept by `.navmesh` save/load) and in the `NavTileCache` (kept across
  obstacle tile rebuilds). **Rebuild `librecast_shim.a`** (`tools/build_sdl3_deps.sh`) after pulling.
- **Physics mass data and calibrated hit impulse** (`engine.physics.body`, `engine.physics.events`, `docs/physics-quickstart.md`):
  `getMassData` / `setMassData` / `resetMassFromShapes` / `getLocalCenterOfMass` / `getLocalInertiaDiagonal` and the
  `BodyMassData` POD (`BodyMassData.diagonal`) expose and override mass, center of mass and inertia through the Box3D
  `b3Body_*MassData` bindings. `PhysicsHitEvent.approachImpulse` (= `approachSpeed` x reduced mass, kg*m/s) is a
  sub-step independent impact measure; `normalImpulse` is documented as Box3D's sub-step-accumulated total.
- **`Scene3DTextured.create(gpu, maxBatches, createIbl)`**: `createIbl = false` skips the procedural sky + IBL prefilter
  (~1 s in debug builds) and uses `IblEnvironment.createSolid` (flat grey) until the game binds its own environment with
  `setEnvironment` / `setEnvironmentBindGroup`. Default `true` keeps existing behavior. See `docs/graphics.md`.
- **`App.setSize(w, h)` / `Window.setSize`** (`engine.app`, `engine.platform.window`, `bindings.sdl3.SDL_SetWindowSize`): request a
  new windowed size at runtime and reconfigure the swapchain and post targets immediately, like `setFullscreen`.
  Returns false for a zero size, while fullscreen, or when SDL refuses. See `docs/game-development-guide.md`.
- **`InputMap` read-back** (`engine.platform.input_map`): `numActions`, `actionName(i)`, `bindingCount(action)` and
  `bindingAt(action, i, out binding)` (all `nothrow @nogc`) expose the bindings of an action so remap UIs no longer need
  a parallel table. See `docs/game-development-guide.md` section 8.
- **Export: pure-D zstd codec on the direct compile commands** (`source/editor/build_export.d`): the external-project
  compile (`buildProjectCompileArgs`), the LDC `-i` command and the web command now pass `-I vendor/zipd`, and the
  project compile also lists the `vendor/zipd` sources. Fixes `unable to read module scratch` (`zipd.compressor.scratch`)
  when exporting a game after the zstd -> zipd migration. Covered by unit tests in `build_export.d`.
- **LDC fix** (`engine.scene.chunk_components`): `sameLayout` no longer uses a local `ref` variable (only valid for
  parameters and `foreach`), so the engine compiles with LDC 1.40.1 again.
- **GESC soak and export tests** (`engine.scene.gesc_soak_tests`, `engine.scene.world_export_tests`): 100-cycle streaming soak
  for `.gesc` chunks (v1 and v2 binary components) compared against the JSON soak, the same soak from a mounted pak, a
  corrupt-chunk robustness soak, and an export -> GESC -> streamer round trip. `GESC_SOAK_FULL=1` selects the full 9 km2 size.
- **GC-free GESC decoding on the streamer worker** (`engine.scene.chunk_binary_nogc`, `docs/chunk-format.md`,
  `docs/world-pipeline-guide.md`): `readChunkNoGc` validates, CRC-checks, inflates and decodes a `.gesc` into a
  malloc-owned, move-only `GescChunkNoGc` on the GC-excluded worker; the main thread only runs `applyChunkNoGc`.
  `decodeChunk` is unchanged and equivalent. Chunks are freed on spawn, cancel, failure and streamer destruction
  (allocation counters in tests). `StreamerStats` gains `workerDecodeUsecs` / `mainPrepareUsecs` / `mainApplyUsecs`.
  JSON chunks and non-cooked custom-component JSON still parse on the main thread.
- **Blender exporter `--format=gesc`** (`tools/blender_export_scene.py`, `docs/world-pipeline-guide.md` 5.1.1): also encodes each
  chunk to a verified `.gesc` through `game-engine-gesc` (located via `--gesc-tool`, `$GAME_ENGINE_GESC`, project/repo root or
  `PATH`, with a clear error if missing); `.scene.json` stays the editable default and the manifest points at the `.gesc` files.
- **Surface-shader `displace` in shadow passes + `displaceEx`**: materials with a `displace` / `displaceEx` hook now
  get a depth-only `vs_shadow` pipeline (cascades, point, spot; dynamic and static instances) that reuses the composed
  surface shader, so cast shadows follow animated geometry. New optional `fn displaceEx(d: DisplaceIn)` exposes the
  per-instance `custom` vec4, instance translation / scale and mesh UV; the original `displace(localPos, localNormal)`
  is unchanged. `composeSurfaceShader` now emits an `engineDisplace` wrapper (`surfaceDisplaceKind`, `DisplaceKind`).
  New `surface-shadow-check` GPU regression config. See `docs/graphics.md`.
- **GESC binary chunks** (`engine.scene.chunk_binary`, `docs/chunk-format.md`): columnar, zstd-compressed,
  CRC-checked scene chunks with game-defined user blocks; `WorldStreamer` loads GESC or JSON chunks by content
  and calls `GescBlockHandler`s on load/unload. `game-engine-gesc` tool (`encode`, `decode`, `info`, `verify`,
  `split`, `bench`).
- **Chunk streaming from the asset pak**: `WorldStreamer` reads chunk bytes from a mounted GEPK pak (new `@nogc`
  `readMountedAssetNoGc` in `engine.assets.pak`) with disk fallback; the exporter verifies and counts packed
  chunks and gains `--pak-dir=<dir>` (extra directories in the pak, e.g. chunk folders outside `Assets`).
- `engine.assets.zstd`: `@nogc` one-shot zstd. Backed by the pure-D zipd codec vendored in `vendor/zipd` (levels
  clamped to 1..9, standard frames interoperable with `zstd`/libzstd); the C zstd 1.5.7 (`vendor/zstd`,
  `libzstd_engine.a`, `bindings.zstd`) was removed along with its build step.
- **Batched ECS insertion** (`engine.ecs.scene_world`, `engine.ecs.store`): `SceneWorld.spawnBatch`,
  `rawAddBatch` / `setBatch`, `RawComponentStore.addBatch` / `reserve`, `ComponentStore.addBatch`; `loadSceneAdditive`
  uses them for the Transform and Name columns.
- **GESC v2 binary component blocks** (`engine.scene.chunk_components`, `docs/chunk-format.md`): `types` + per-type
  `component` blocks mapped by type name, memcpy when the layout matches and field-by-field (with `@formerlyNamed`
  and numeric conversion) when it differs, `StringId` and `@entityRef` remapping; `applyChunk` separates decode from
  apply. Chunks without the blocks stay version 1 and still load; JSON remains the fallback. Adds
  `TypeRegistry.registerRuntime` and `@entityRef`. Decode + apply of the 55 k-entity map: ~540 ms to ~105 ms (debug).

## Earlier development (before 1.0.0)

Entries from the first development milestones, grouped by kind. They are part of the 1.0.0 release.

### Fixed

- **DMD release build crash (`dmd -inline` SIGSEGV)**: `SimdFloat4.opBinary` (`engine.animation.math.simd_backend`) builds its result in a local to avoid a DMD 2.113 inliner bug that crashed `dub build --build=release` (gesc, editor, player, games); details and reproducer in `docs/dmd-inline-crash.md`.
- **Normal transformation under non-uniform scale (`2026-11-22`)**: `textured3d_pbr.wgsl`, `colored3d.wgsl`, and `cube3d.wgsl` now transform normals using the $3 \times 3$ adjugate (cofactor transpose) of the model matrix (and re-orthogonalize tangents against the corrected normal) so scaled objects shade accurately; added `Mat4.transformNormal` / `transformNormalAdjugate` (`engine.math.mat`).
- **glTF 2.0 `doubleSided` and material names (`2026-11-22`)**: `parseGltfMaterialAt` (`engine.assets.gltf`) now parses `materials[i].doubleSided` and `name`, propagating `doubleSided` to `Material.renderState.doubleSided` in `loadGltfPbr` and `loadGltfAsset`; `GltfAsset` exposes `findMaterial(name)` and `materialName(index)`.
- **Script hot-reload skipped components on high entity IDs (`2026-11-21`)**: `HotReloadManager.snapshotScriptData` scanned IDs `0 .. entityCount() + 1000`, so components on recycled or late entities were lost on reload. It now walks the component's dense store.
- **Fullscreen toggle crashed with a wgpu scissor validation error (`2026-11-20`)**:
  - `Window.setFullscreen` refreshed the window size itself, so the next `App.handleResize()` saw no change and never reconfigured the swapchain. The UI then drew at the new size onto the old-size target (`Scissor Rect ... is not contained in the render target`) and wgpu aborted.
  - `Window.setFullscreen` no longer touches `width()/height()`; the new `App.setFullscreen(bool)` toggles it and reconfigures the swapchain and post targets immediately. Games should call the `App` method.

### Added

- **Clustered Forward Rendering & Light Scaling (`2026-11-22`)**:
  - **WGPU Compute Light Culling (`engine.gpu.clustered`, `assets/shaders/clustered_cull_cs.wgsl`, `assets/shaders/common/light_types.wgsl`):** Added `ClusteredLightCuller` dispatching `cs_reset` + `cs_cull` (`16 × 9 × 24 = 3,456` frustum clusters, logarithmic Z slicing, 64-thread workgroup-per-cluster cooperative culling up to `1024` point / `256` spot hits per tile, exact minimum spotlight cone bounding spheres + behind-apex half-space rejection, and compacted atomic index storage).
  - **1,024 Point + 256 Spot Lights (`engine.scene.light`, `engine.scene.scene_file`, `engine.editor.light_panel`, `engine.editor.scene_renderer`, `engine.scene.scene3d_textured`):** Raised active local light caps from `32/4` to `1,024` point lights and `256` spot lights while keeping shadow caster limits deterministic (`1 / 4 / 2`); moved spot lights into a GPU storage buffer (`@group(0) @binding(13)`), expanded `@group(0)` to `FRAME_BINDING_COUNT = 16` (cluster grid @ `14`, index pool @ `15`), shrank `FrameUniforms` to `1024` bytes with active sub-viewport `viewportRect` mapping (`FrameContext.activeViewportRect`), and added `@nogc` `LightList` + `Scene3DTextured.addPointLight()` / `addSpotLight()` / `setClusteredCulling()` APIs with generation-tracked buffer rebinding.
  - **Full Scene Shader Coverage & Benchmark (`shadows.wgsl`, `textured3d_pbr.wgsl`, `common/simple_pbr.wgsl`, `terrain_pbr.wgsl`, `decal_pbr.wgsl`, `water_surface.wgsl`, `demo/clustered_bench.d`):** Wired clustered point + spot shading across OpenPBR meshes, terrain, projected decals, and water using explicit-LOD `textureSampleCompareLevel` for WGSL uniformity; added `dub run --config=clustered-bench` (1,024 point + 128 spot lights: `6.39 ms` p50 vs `15.71 ms` linear, **2.46× faster**, `0 B` GC allocations).

- **OpenPBR Phase 2 Completed: Subsurface Scattering, Thin-Walled Translucency, Reflection Probes & SSR (`OPBR-8` & `OPBR-9`, `2026-11-22`)**:
  - **208-byte `MaterialParams`, glTF diffuse transmission & zero-lint fixes (`OPBR-8`, `engine.graphics.material`, `engine.gpu.pipeline`, `engine.assets.gltf`, `engine.meshopt.cluster`, `tools/lint.d`):** Expanded `MaterialParams` to **208 bytes** (`13 × vec4f`) with `subsurfaceWeight`, `subsurfaceColor`, `subsurfaceRadius`, `subsurfaceRadiusScale`, `subsurfaceAnisotropy`, and `MaterialFlags.{thinWalled, subsurface, ssr}`; added `sampleDirShadowBackAndThickness` (`shadows.wgsl`), Henyey-Greenstein thin-walled back-face translucency + Penner RGB wrap subsurface scattering (`pbr_brdf.wgsl`, `textured3d_pbr.wgsl`), back-hemisphere IBL wrapping, `KHR_materials_diffuse_transmission` parsing and channel-B packing (`gltf.d`), `AssetMaterialSlot`/`SceneMaterialData`/`MaterialOverride`/Inspector support, DMD 2.113 module-level shader immutables (`shaders.d`, `pipeline.d`), and zero-violation `dub run --config=lint` cleanup.
  - **Local parallax reflection probes & Screen-Space Reflections (`OPBR-9`, `engine.editor.components`, `engine.editor.scene_renderer`, `engine.scene.scene3d_textured`, `textured3d_pbr.wgsl`, `source/demo/pbr.d`):** Added `@component ReflectionProbe` (`MAX_REFLECTION_PROBES = 4`), `SceneRenderer` ECS probe upload, `FRAME_UNIFORMS_SIZE = 1504` (`FRAME_BINDING_COUNT = 13` with `@binding(12) opaqueSceneDepthMap`), 4-pass `Scene3DTextured.end()` (0 opaque → 1 SSR opaque + water → 2 transmissive/alpha → 3 additive), `Scene3DTextured.setSsr` / `setReflectionProbes`, parallax-corrected box/sphere probe sampling (`evalLocalReflectionProbes`), and 16-step + 3-step binary raymarched SSR (`evalScreenSpaceReflection`) blended into base and coat specular IBL; expanded `demo/pbr.d` to a 6×5 showcase grid.

- **OpenPBR Phase 2: Per-pixel Layer Maps & Refractive Transmission (`OPBR-6` & `OPBR-7`, `2026-11-22`)**:
  - **WebGPU limits & 176-byte OpenPBR UBO (`source/bindings/wgpu.d`, `engine.gpu.context`, `engine.gpu.pipeline`, `engine.graphics.material`):** Added `WGPULimits` / `wgpuAdapterGetLimits` / `wgpuDeviceGetLimits` and requested `maxSampledTexturesPerShaderStage = 32` at device creation; expanded `MaterialParams` from 144 to **176 bytes** (`11 × vec4f`) with `anisotropyRotation`, `thinFilmThicknessMin`, `transmissionColor`, `transmissionWeight`, `transmissionDepth`, `transmissionDispersion`, `transmissionThickness`, and `MaterialFlags.{coat, coatNormal, fuzz, anisotropy, thinFilm, transmission}`; added `MaterialLayerMaps` at `@group(1) @binding(8..12)` (`MATERIAL_BINDING_COUNT = 13`) and `Material.transmissive`.
  - **5-mip opaque HDR pyramid & multi-pass transmission (`engine.gpu.renderer`, `engine.scene.scene3d_textured`):** `Renderer.snapshotOpaque` downsamples the `rgba16Float` HDR color buffer across 5 mip levels (`OPAQUE_COLOR_MIPS = 5`) via `post_bloom_down.wgsl`; bumped `@group(0)` `FRAME_BINDING_COUNT` to 12 with `@binding(11) opaqueSceneColorMap`; `Scene3DTextured.end()` routes `Material.transmissive` batches into back-to-front Pass 1 (`renderPassOf`), snapshots and binds the opaque pyramid on demand, and restores the 1×1 placeholder outside Pass 1.
  - **Shaders, glTF packing, serialization & showcase (`textured3d_pbr.wgsl`, `common/pbr_brdf.wgsl`, `engine.assets.gltf`, `engine.graphics.model`, `engine.graphics.skinned_model`, `source/demo/pbr.d`):** Added per-pixel clearcoat/coat-normal/fuzz/anisotropy/thin-film evaluation (with `textureSampleLevel` for WGSL uniform control flow), IOR screen-space refraction with roughness-driven mip selection, Beer-Lambert volume absorption, RGB dispersion, and coat/fuzz transmittance; parsed and packed `clearcoat{,Roughness,Normal}Texture`, `sheen{Color,Roughness}Texture`, `anisotropyTexture`, `anisotropyRotation`, `iridescenceThicknessMinimum`, `iridescenceThicknessTexture`, `KHR_materials_transmission`, `KHR_materials_volume`, and `KHR_materials_dispersion`; added serialization/Inspector controls and expanded `demo/pbr.d` to a 5×5 showcase.

- **Instanced OpenPBR GPU skinning, shadow casting & multi-mesh character glTF import (`2026-11-22`)**:
  - `SkinnedVertex` (`engine.graphics.types`, 80 bytes) now includes `uv` and `tangent` alongside `position`, `normal`, `joints`, and `weights`; added `SkinnedMesh` (`engine.gpu.skinned`).
  - `Scene3DTextured.drawSkinned` renders skinned meshes through the full OpenPBR pipeline (`textured3d_pbr.wgsl` `SKINNED` + `MESH_TANGENT`, IBL, CSM, point/spot lights, fog, rain wetness, bloom) and shadow passes (`shadow_depth.wgsl` `SKINNED`), batching multiple characters per `(SkinnedMesh, Material)` using a concatenated `@group(3)` palette storage buffer and culling via the live `poseBoundingSphere`.
  - `loadGltfSkinnedCharacterCpu` (`engine.animation.gltf_skin`) and `loadGltfSkinnedCharacter` / `SkinnedCharacterAsset` / `drawSkinnedCharacter` / `setCharacterMaterialOverride` (`engine.graphics.skinned_model`) import all skinned meshes and primitives from `.gltf`/`.glb` files with material names, `doubleSided`, `byteStride`, normalized weights, and auto-generated tangents.
  - Added `poseBoundingSphere` and `jointWorldMatrix` (`engine.animation.ecs.systems`), plus `--pbr`, `--crowd=N`, and `--bench=FRAMES` modes in `anim-viewer` (`40` animated characters + ground in `2` color draw calls with `0` GC allocations).

- **Water demo is game code only (WP-10, `2026-11-22`)**: the water demo uses the engine `OrbitCamera` and automatic `renderShadows` instead of its own camera and shadow passes; `--no-hud` also hides the F1 hint. `OrbitCamera` gains `minPitch` / `maxPitch`, `wheelZoomSpeed` and `dragToRotate`. The water engine port (`plan-water-engine-port.md`) is complete.

- **Water in scenes and the editor (WP-9, `2026-11-22`)**: `engine.water.component.WaterSurface` (`@component`, flat POD saved in scene files) and `toWaterBody`; the editor's **Criar > Água** and inspector section **Água**; `SceneRenderer.enableWater` draws `WaterSurface` entities in the editor and the player and shows the engine sky while water exists. Undo snapshots keep the component.

- **Wet material presets (WP-8, `2026-11-22`)**: `engine.graphics.material_presets` — `dryStoneParams`, `wetSurfaceParams`, `mossSurfaceParams`, `submergedSurfaceParams` (OpenPBR water coat / moss fuzz, with a non-OpenPBR fallback). The water demo uses them instead of its own builders.

- **Water gameplay queries and buoyancy (WP-7, `2026-11-22`)**: `engine.water.query` (`waterSurfaceAt` / `waterSurfaceHeight` → height, normal and river current; `WaterRenderer.surfaceAt`; `WaterQuery`) and `engine.water.buoyancy` (`applyBuoyancy` with spherical `BuoyancyProbe`s, `sphereProbes`, `BuoyancySettings`). Physics: `applyForce` (at a world point), `getMass`, `getRotation`. The water demo's buoys are now Box3D bodies.

- **Generic underwater caustics (WP-5, `2026-11-22`)**: `assets/shaders/common/caustics.wgsl` (`waterCausticsAt`) lights every PBR mesh, terrain and decal fragment below a water body's level with animated sun caustics (strength `WaterBody.causticsStrength`, river flow and channel fade from the shared water data). **Removed:** `caustics_bed.wgsl` / `causticsBedShaderSource`, `evalCausticsRgb` / `voronoiCausticLayer` (`common/water_env.wgsl`) and the water surface's screen-space prop caustics. The water demo's seabed is now a PBR mesh.

- **`WaterRenderer` + `WaterBody` (WP-3/WP-4 of [plan-water-engine-port.md](docs/plan-water-engine-port.md), `2026-11-22`)**:
  - `engine.water.water_body`: POD `WaterBody` (center, half extent, level, grid resolution, `WaterStyle` ocean/river, `WaveSet`, `WaterOptics`, `WaterFeature` bits, current, bed depth, wet-mark and caustics settings) with `ocean()` / `river()` presets; `WaterObstacle`.
  - `engine.water.renderer`: `WaterRenderer` draws up to 4 bodies after the sky (transparent hook, one shared opaque snapshot), steps a 256² compute wave/foam simulation per body, takes up to 16 obstacles per body and fills the shared water data. `water_surface.wgsl` / `water_sim_cs.wgsl` take per-body uniforms (`WaterSurfaceUniforms`) instead of assuming water at the origin and Y = 0.
  - `common/sky_eval.wgsl` splits `evalSky` into `evalSkyBase` + `evalSkySun` (same result) so water evaluates clouds once and the sun glitter per exact direction.
  - Wave constants (`k`, `omega`, warp scale) are precomputed on the CPU, and the PBR wetline loads a body's waves once per fragment (`WaterPoint`): wetline history ~2× cheaper.
  - The water demo now uses `WaterRenderer` and builds with DMD again. Root cause of the DMD 2.113 crash: a CTFE-built shader `enum` used directly inside a function; use a module-level `immutable string`.

- **Water reflects the engine sky (WP-6, `2026-11-22`)**: new `assets/shaders/common/sky_frame.wgsl` (`frameSkyInputs`, `frameSky`) shared by `sky.wgsl` and `water_surface.wgsl`. **Removed:** `assets/shaders/sky_dome.wgsl`, `skyDomeShaderSource` and `evalWaterSky` (`common/water_env.wgsl`); `WaterUniforms.flags0.w` (low sun) is unused. The water demo now uses `scene.setSkyEnabled(true)`.

- **Shared GPU water data (WP-2 of [plan-water-engine-port.md](docs/plan-water-engine-port.md), `2026-11-22`)**:
  - Frame bind group gains `@binding(10)`: `GpuWaterData` (`engine.water.gpu_data`), up to 4 water bodies with XZ bounds, level and their own `WaveSet`; `Scene3DTextured.setWaterData`; WGSL side in `assets/shaders/common/waves.wgsl` (`waterBodyAt`, `waterWaveY`, `waterSurfaceY`, …). `FRAME_BINDING_COUNT` = 11.
  - The PBR wetline and the water surface read waves, time (`frame.time`), contact chop and recent peak scale from it, so the wave tables are no longer duplicated in `textured3d_pbr.wgsl` and the water UBO.
  - `Scene3DTextured.addTransparentHook`: draw stage after the sky and before alpha batches (for refractive water).
  - **Breaking:** `MaterialFlags.waterRiverMode` removed (bit 5 reserved); river vs ocean waves come from the body's `WaveSet`. `waterWetCaustics` no longer reads `MaterialParams._pad0/_pad1`.

- **Water wave model (`engine.water.waves`, WP-1 of [plan-water-engine-port.md](docs/plan-water-engine-port.md), `2026-11-22`)**:
  - `WaveSet` (POD, up to 8 Gerstner `WaveComponent`s) with `WaveModulation` (wave-group envelope + phase warp), `WaveChannel` (river bank taper) and `amplitudeScale`; presets `WaveSet.ocean()` / `WaveSet.river()`.
  - `sampleWaves` (displaced point, normal, tangent, crest factor with Jacobian folding) and `waveHeightAt` (world-XZ height via fixed-point pullback; 1 iteration matches the PBR wetline).
  - The water demo now uses them instead of its own wave tables and `sampleGerstner`; captures are pixel-identical. `--capture` uses a fixed 1/60 s step so captures are reproducible.
  - Guide: [docs/water-guide.md](docs/water-guide.md).

- **Productivity Multipliers: Asset/Tunable Hot-Reload, Splines & Blender Export (`OW-8`, `2026-11-21`):**
  - **P8.1 watcher & hot-reload** (`engine.hotreload`, `engine.editor.scene_renderer`, `engine.scene.prefab`, editor, player):
    - `FileWatcher` now reports `changedPaths()` per debounced batch, watches subdirectories created after `init`, and adds a portable mtime polling backend (`WatchBackend`) for Windows/macOS/Web and as the Linux fallback;
    - **HR-1** `AssetHotReloader` routes edits to their owners: `SceneRenderer.reloadChangedFiles` (models via `assetDependencies` / `gltfFileDependencies`), `watchTexture`, `watchSurfaceShader`, `reloadPrefabInstances` (live instances rebuilt with per-instance overrides kept), a scene callback, and registered tunables. All swaps are transactional;
    - **HR-2** `TunableRegistry`: `*.tune.json` flattened to dotted `StringId` keys, `@nogc` reads, `applyTo` / `applyToComponents`, `onReloaded`, `generation`, `FrameArena` labels;
    - wired into the editor (always, except headless) and the player (`--hot-reload`); `applyPropertyOverrides` now restores Transform rotation and Light color.
  - **P8.2 splines & Blender pipeline** (`engine.math.spline`, `engine.scene.splines`, `tools/blender_export_scene.py`):
    - `Spline3`: centripetal Catmull-Rom / cubic Bézier, open or closed, arc-length LUT, `upVector` / rotation-minimizing frames, `closestPoint` with lateral offset, `extrudeRibbon` road meshes (all `@nogc` after `rebuild`);
    - `*.splines.json` spline sets linked from root scenes (`assetLinks` kind `splines`, ignored by `WorldStreamer`);
    - Blender exporter: GLB + `*.asset.json` per unique mesh, per-cell v2 chunk scenes, root `ChunkManifest`, curve → spline export, `ge_*` custom properties, deterministic GUIDs, and `--build-test-level`;
    - `assets/world/ow8_test_level` (forest/desert/snow, 3 × 3 cells, road/traffic/river) is validated and streamed through `WorldStreamer` in `engine.scene.world_export_tests`.
  - Guide: [docs/world-pipeline-guide.md](docs/world-pipeline-guide.md).

- **World Chunk Streaming (9 km²), ECS/Prefab Fixes & `steadygc` Windows (`OW-7`, `2026-11-21`):**
  - **P7.1 `EntityId` recycling, generations & additive scene/prefabs** (`engine.ecs`, `engine.editor.scene_load`, `engine.scene.prefab`): added `EntityHandle`, free-list `EntityId` recycling, generation counters (`generation`, `handle`, `aliveHandle`, `capacity`, `freeCount`, `clearEntities`), `loadSceneAdditive`, `collectSubtreeEntities`, `subtreeToSceneFile`, additive `instantiatePrefab`, full-hierarchy `revertPrefab`, subtree-scoped `applyPrefabOverrides`, and `diffPrefabOverrides`/`applyPropertyOverrides`.
  - **P7.2 `SceneFile` v2, `WorldStreamer` & standalone player** (`engine.scene.scene_file`, `engine.scene.streamer`, `engine.editor.scene_renderer`, `tools/player/player_main.d`): extended `SceneFile` to v2 (`ChunkManifest`, `SceneCellBounds`, `SceneAssetLink`, `visual.assetGuid`, per-chunk light validation); implemented `WorldStreamer` with hysteresis (`unloaded → loading → active → unloading`), GC-excluded background worker I/O/decode (`ScopedGcExcludedThread`), frame-budgeted upload queue, `SceneRenderer.unloadAsset`, reference-counted unloading of `GltfAsset`/`Texture`/`CookedMesh`/`NavMesh` tiles, and a 100-cycle 9 km² soak test; wired `makeAssetResolver` and `WorldStreamer` into the standalone player and `PlayMode`.
  - **P7.3 Windows `steadygc` & cross-compile parity** (`dub.json`, `tools/build_symgc.sh`, `source/editor/build_export.d`, `vendor/symgc`): moved Linux-only libs to `libs-linux` and added `libs-windows`/`lflags-windows`; updated `build_symgc.sh` to emit `symgc-cards.lib` for `windows-x86_64` without `-fPIC` or clobbering the host symlink; updated `ExportPipeline` to pass `-i`, C import files, `synchronization.lib`, and `/EXPORT:__sd_gc_card_*`; cached thread-local `CreateWaitableTimerExW` handles in `d.gc.time`; implemented Windows Tier 2 `MEM_WRITE_WATCH` + `GetWriteWatch`/`ResetWriteWatch` dirty-page tracking in `d.gc.dirty` and `d.gc.memmap`.

- **Animation (`ozz`) ↔ Physics Bridge & Minimap/Compass UI (`OW-5`, `2026-11-21`):**
  - **P5.1 math helpers & world-space bone sockets** (`engine.math`, `engine.animation.ecs`): added `Quat.fromMat4`, `decomposeAffine` / `Mat4.decompose`, POD `BoneSocket` component, and `@nogc` `boneSocketSystem` attaching entity `Transform`s to skeleton joints in world space.
  - **P5.2 partial bone masks & ECS wiring** (`engine.animation.blending`, `ecs.assets`, `ecs.components`, `ecs.systems`): added `fillJointWeights`, `setJointWeight`, `getJointWeight`, `setSubtreeWeights`, `buildSubtreeMask`, `JointMaskStore` (`AnimAssets.jointMasks`), `maskA`/`maskB` on `AnimBlend2`, `mask` on `AnimAdditive`, and `AnimLayerOverride` processed by `advancePlaybackSystem` / `sampleSystem` / `blendSystem`.
  - **P5.3 bidirectional ragdoll ↔ skeleton bridge** (`engine.animation.ragdoll`, `ecs.pose_pool`): added `Pose.ragdollPose`, `modelToLocalSoa`, POD `RagdollAsset` / `RagdollAssetStore` / `RagdollComponent` (`animated` / `ragdoll` / `blendingToAnim`), `spawnRagdollBodies` / `destroyRagdollBodies` (Box3D spherical joints + negative `collisionGroupIndex` filtering), `activateRagdoll` (linear/angular velocity inheritance), `beginRagdollGetUp` (pelvis alignment + face-up/face-down clip selection + `BlendingJob` crossfade), `syncSkeletonToPhysics`, `syncPhysicsToSkeleton`, and `ragdollSystem`.
  - **P5.4 UI analytical circular clipping & image rotation** (`assets/shaders/ui2d.wgsl`, `engine.ui`, `engine.graphics.texture`, `demo.ui_gallery`): added `pushCircleClip` / `popCircleClip` with 1 px smoothstep AA via 256-byte strided dynamic uniform offsets, `drawImageRotated`, `drawImageUvRotated`, `UiStyle` (`clipCircle`, `imageRotation`, `rotateImageUv`), `UiNode` (`imageUvRect`, `imageTint`), `imageRotated` / `minimapImage` widgets, `Texture.createRenderTarget`, and a rotating circular minimap + clipped POI marker showcase in `ui-gallery`.

- **Configurable terrain colliders & generic procedural PBR texture toolkit (`2026-11-21`):**
  - `engine.terrain.physics`: added `TerrainColliderDesc` (`tileCells`, `filter`, `entityId`, `enableHitEvents`), `terrainColliderTileCount`, and `buildTerrainColliders` overloads accepting `TerrainColliderDesc` and an optional `b3BodyId[] outBodies` buffer (backwards-compatible with the original signature).
  - `engine.math.noise`: added tileable 2D `@nogc` primitives (`valueNoiseTiled2D`, `fbmTiled2D`, `ridgedTiled2D`, `VoronoiSample`/`voronoiTiled2D`, `BrickSample`/`brickPatternTiled2D`).
  - `engine.terrain.generate`: added `ProcNoiseBasis` (`fbm`, `ridged`, `voronoi`, `brick`), POD `ProcLayerDesc`, `biomeLayerDesc`, `evaluateProcLayer`, `generateLayerTextures` / `@nogc` `generateLayerTexturesInto`, and low-level heightfield bakers (`bakeNormalsFromHeightField`, `bakePbrMapsFromHeightField`, `bakePbrMapsFromHeightFieldInto`).

- **Outdoor rendering: CSM, fog, sky, day/night, runtime IBL, wetness, terrain and decals (`OW-3`, `2026-11-21`):**
  - **P3.1 cascaded shadows** (`engine.scene.cascades`, `shadows.wgsl`):
    - 4 PSSM cascades, sphere-fitted and texel-snapped, in one `depth32Float` array (frame binding 2 is now `texture_depth_2d_array`);
    - per-cascade caster culling, cascade blending, max-distance fade, `GpuDirLight.cascades` / `debugCascades`;
    - `Scene3DTextured.addShadowCasterHook`.
  - **P3.3 linear HDR height fog** (`engine.scene.atmosphere`, `common/atmosphere.wgsl`):
    - `FogSettings`, `scene.setFog`, sun in-scattering;
    - applied in PBR, water, terrain, decals and sky;
    - `settings.fog` in scene files and editor controls.
  - **P3.4 engine sky** (`engine.gpu.sky`, `sky.wgsl`, `common/sky_eval.wgsl`, `scene.setSkyEnabled`) and **day/night + weather** (`engine.scene.time_of_day`: `TimeOfDay`, `Weather`, `evaluateEnvironment`, `applyEnvironment`, `applyEnvironmentToScene`).
  - **P3.4 runtime HDR IBL** (`engine.gpu.ibl_dynamic.DynamicIbl`, `ibl_sky_cs.wgsl`):
    - compute sky → `rgba16Float` cube → irradiance + GGX mips;
    - one step per frame, double-buffered.
  - **P3.4 global rain wetness:** `scene.setWeather`, coat darkening and gloss in `textured3d_pbr.wgsl`, `custom.w = 1` shelters an instance.
  - **P3.2 chunked terrain** (`engine.terrain`, `terrain_pbr.wgsl`, `terrain_shadow.wgsl`):
    - Box3D-identical 16-bit heights and cell diagonal;
    - vertex-buffer-less grid template with per-LOD index ranges, skirts and geomorphing, so at most 5 instanced draws;
    - top-4 height-blended layers out of 8, triplanar cliffs, distance de-tiling, wetness;
    - casts into every cascade;
    - `buildTerrainColliders` heightfield tiles with dominant-layer surface materials;
    - procedural heights, 4-biome splat and layer textures. See `docs/terrain-guide.md`.
  - **P3.5 projected decals** (`engine.graphics.decals`, `decal_pbr.wgsl`):
    - `DecalSystem` ring buffer with lifetime fades;
    - `DecalRenderer` reconstructs from the opaque depth snapshot, lit with CSM, IBL, fog and wetness;
    - `Scene3DTextured.addPostOpaqueHook`.
  - **Renderer and API additions:**
    - `FrameUniforms` grew to 1280 bytes (camera, cascade, fog, sky and weather fields);
    - `Scene3DTextured.addOpaqueHook`, `setEnvironmentBindGroup`, `setSkyState`, `setSkySun`, `setWeather`;
    - `FrameContext.draw`;
    - `common/simple_pbr.wgsl`.
  - **Demos:**
    - new `outdoor` config (3 km terrain, 12k rocks, day/night, rain, dynamic IBL, 500 decals; `--headless-frames --assert-no-gc --time-scale --tod --rain --debug-cascades --decals --view`);
    - `openworld-bench` gains `--debug-cascades --fog --tod --rain --wetness --decals --screenshot`.
  - **Deviations from the plan:**
    - the terrain heightmap texture is `r32Float` (exact physics surface, no 16-bit-norm feature needed);
    - the CPU-prefiltered `IblEnvironment` stays `rgba8Unorm`, while `DynamicIbl` is HDR.

- **3D Navigation & Dynamic Obstacles (`OW-6`, `2026-11-20`):**
  - Vendored `recastnavigation` `v1.6.0` (`Recast`, `Detour`, `DetourTileCache`, `DetourCrowd`, `fastlz`) in `vendor/recastnavigation/` compiled with `-DDT_POLYREF64` into `libs/librecast_shim.a`, wrapped via `source/bindings/recast/` (`recast_shim.h`/`.cpp`, `recast_import.c`, `package.d`) and wired into `dub.json`, `tools/build_sdl3_deps.sh`, and `source/editor/build_export.d`.
  - Implemented `@safe nothrow @nogc` `Pod!T` `engine.nav` (`types.d`, `mesh.d`, `bake.d`, `ecs.d`, `debugdraw.d`): RAII `NavMesh`, `NavTileCache` (cylinder, AABB, OBB dynamic obstacles), `NavQuery` (`findNearestPoly`, `findPath`, `findStraightPath`, `raycast`), `NavCrowd` (50-agent `@nogc` update verified), binary `.navmesh` serialization + `AssetDatabase` `.navmesh` importer, and POD ECS components (`NavMeshSurface`, `NavAgent`, `NavMoveRequest`, `NavObstacle`, `NavOffMeshLink`, `NavModifierVolume`, `stepNavAgents`).
  - Added alpha-blended filled `trianglelist` pipeline (`GizmoRenderer.triangle`) to `source/engine/devtools/gizmos.d` and `drawNavMesh` helper.

- **3D Spatial Audio, Doppler, Real-Time VHF DSP & OGG Vorbis Streaming (`OW-4`, `2026-11-20`):**
  - Completed `P4.1` in `source/engine/audio/spatial.d` and `engine.d`: POD `AudioListener3D` and `AudioSource3D`, relative radial `dopplerPitch`, `play3D` / `playStream3D` / `updateSource3D`, `spatialBlend` mono downmix, per-chunk parameter smoothing (volume, pitch, pan), and `excludeAudioThreadFromGc()` on SDL3 audio callback startup.
  - Added 8-bus routing (`sfx`, `music`, `voice`, `radio`, `ambient`, `ui`, `custom0`, `custom1`) with independent per-bus accumulation buffers and `@nogc` POD `DspEffectSlot` / `DspChain` (`source/engine/audio/dsp.d`: biquad HPF/LPF/BPF, waveshaper, squelch-gated `staticHiss`, and `DspChain.vhfRadio()` preset) attachable per bus (`setBusDsp`) or per voice (`setVoiceDsp`).
  - Added compressed OGG Vorbis streaming (`vendor/stb/stb_vorbis.c`, `source/bindings/stb_vorbis/`, `source/engine/audio/stream.d`): lock-free SPSC `PcmRingBuffer`, `AudioStream` (`openOggFile`, `openOggMemory`, `pump`, `seekStart`), and `AudioMixer.playStream`, wired into `dub.json` and `source/editor/build_export.d`.

- **Audio: per-voice panning and 3D one-shot SFX (`2026-11-19`)**:
  - `AudioMixer.setPan(VoiceId, float)` and a `pan` argument on `AudioMixer.play` (`-1` left … `+1` right; mono sources panned, stereo sources balanced, unity at center).
  - `engine.audio.spatial`: `Listener3D`, `SpatialParams`, `distanceGain` (logarithmic inverse-distance model with smooth max-distance taper), `emitterPan`, `play3D` and `updateVoice3D`. Panning is applied in the mixer per voice, so no pre-panned clip pool is required.

- **Editor: Abrir cena (`Ctrl+O`) (`2026-11-19`)**:
  - Cena → Abrir cena... and `Ctrl+O` open a centered picker listing every `*.scene.json` under `assets/` (`engine.editor.scene_picker`, `findScenePaths`). `Ctrl+O` previously only showed the Project panel.
  - Opening a scene over unsaved changes now logs a warning naming the scene whose changes are discarded.
  - The Cena menu lists its seven items; it previously reported two, which clipped the export entries.

- **Editor: scene objects that were invisible after opening (`2026-11-19`)**:
  - `loadSceneIntoWorld` reports custom components whose type is not registered (`SceneLoadResult.unresolvedComponents`). It used to skip them silently, so a scene with game-defined components showed only entity names.
  - The editor logs one warning per scene naming those component types, and draws each one as an orange wireframe box at its world position (positions are stored, not entity ids, so Play/Stop keeps them).
  - Opening a scene frames the camera on its entities (`engine.editor.scene_frame`, `framePose`) instead of the fixed default pose.
  - Scene-open messages now format their arguments correctly; they printed `%s` literally before.

- **Open-World Rendering Foundation & Multi-Node glTF (`OW-2`, `2026-11-19`)** — commits `1629ea4`, `cb53446`, `3067572`, `ad31363`:
  - Textures: opt-in CPU mip chains (`TextureDesc`), `SamplerDesc` anisotropy, `TextureArray`, `Texture.fromR16` / `fromR32F`, and `r16Unorm`/`r32Float`/`r16Float`/`rg16Float`/`rgba32Float` formats in `source/bindings/wgpu.d`.
  - Zero-GC `Scene3DTextured`: malloc-backed `PodBuffer` instance lists, open-addressed `BatchMap` keyed by `(mesh, material, lod)`, cached frame bind group, and the full `FrameContext.drawIndexed(indexCount, instanceCount, firstIndex, baseVertex, firstInstance)` signature (the color pass now draws only the batch's LOD range).
  - glTF: `.glb` containers, `data:` buffers, embedded images, all meshes/primitives/materials and the node tree (`parseGltfDocument`, `parseGltfScene`); `GltfAsset`, POD `ModelInstance` (visibility, `MaterialHandle` overrides, transform overrides), `MaterialPool`, `drawModel`, `detachSubMesh` and `loadGltfAsset` in `engine.graphics.model`.
  - Culling: `Aabb`/`BoundingSphere` (`engine.math.bounds`), `Frustum` (`engine.math.frustum`), mesh bounds, per-instance frustum and distance/min-pixel culling partitioned for the color and directional shadow passes, `SpatialGrid` (`engine.scene.spatial_grid`), `RenderStats`.
  - LOD: shared `selectLod` (`engine.graphics.lod`), `uploadLodMesh` load-time LOD chains, `LOD_AUTO` per-instance selection in `drawMatrix`.
  - Point-light faces and spot shadow views cull dynamic casters per view (light range sphere + view frustum) into one shared per-frame caster buffer (`gatherLightCasters`, `RenderStats.shadowInstancesDrawn`); `openworld-bench` adds a shadowed point + spot light and `--no-cull` for comparison (~11,600 → ~110 dynamic casters per frame).
  - Editor and player render through the shared `SceneRenderer` (`engine.editor.scene_renderer`) on `Scene3DTextured`: `*.asset.json` mesh entities load their glTF/GLB as cached `GltfAsset`s (previously drawn as cubes), scene `Light`s render with shadows (default sun when none), `MaterialOverride` tint, culling and LOD. `FrameContext.resumeScenePass` re-applies the last viewport. `.meta` `settings.lod` builds LOD chains in every glTF loader (`lodImportFor`, `uploadImportedMesh`). Player `--render` runs headless frames with real rendering (0 GC bytes over 600 frames).
  - `StaticInstanceBuffer` (`engine.scene.static_instances`) with per-cell culling, per-cell LOD and run merging; `Scene3DTextured.submitStatic`.
  - `openworld-bench` demo (`source/demo/openworld_bench.d`): 12,000 props over 3 km × 3 km + 200 multi-node vehicles, **0 GC bytes** over 600 frames with LOD0/1/2 in use.
  - `Mat4`, `Quat` and `Camera` members are now `pure nothrow @nogc`; the editor picking `Aabb` is now `engine.math.bounds.Aabb`.

- **Encrypted Asset Packs (`engine.assets.pak`) & External Static Project Export (`2026-11-19`):**
  - Added `source/engine/assets/pak.d` (re-exported by `engine.assets`) implementing the `GEPK` v1 container format with FNV-1a 64-bit normalized path hashing, SplitMix64 XOR stream encryption for both TOC (with 64-bit verification tag) and payloads, and a mounted VFS (`mountAssetPak`, `mountAssetPakFile`, `readAssetBytes`, `assetExists`, `packDirectoryToPak`).
  - Integrated transparent VFS asset loading into `Font.loadFromFile` (`source/engine/ui/text/font.d`), `Texture.fromImageFile` (`source/engine/graphics/texture.d`), and `source/engine/assets/gltf.d` (`parseGltfMaterial`, `parseGltfMesh`, `loadImageTexture`).
  - Added standalone `game-engine-pak` CLI (`tools/pak_main.d`, DUB config `pak`) with `--verify` round-trip and header-obfuscation validation.
  - Fixed `player-static` in `dub.json` to link Phobos statically under DMD (`-defaultlib=libphobos2.a`), pass `-link-defaultlib-shared=false` under LDC, exclude `hotreload/loader.d` & `hotreload/reload.d`, and link static `libwgpu_native.a` / `libbox3d.a`.
  - Extended `ExportPipeline` (`source/editor/build_export.d`) and `tools/export_main.d` with external project static export (`--project`, `--engine`, `--source`, `--assets`, `--protect-assets`, `--embed-pak`, `--pak-key`, `--version`), compiler auto-detection (`hasLdcStaticPhobos()`), `verifyPakObfuscation()`, and post-build ELF verification (`verifyStaticBinary()` checking `readelf -d` and `ldd`).

- **Complete Box3D Physics API (`OW-1`, `2026-11-19`):**
  - Expanded `source/bindings/box3d/functions.d` with native Box3D C99 bindings for heightfields, per-shape/mesh surface materials, collision filters, contact manifold data (`b3Contact_GetData`, `b3Body_GetContactData`), body type/CCD/sleep/mass controls, and spherical/wheel/prismatic/filter joints plus constraint force/torque queries and joint events.
  - Replaced the fixed `retainedMeshes[256]` leak in `source/engine/physics/body.d` with move-only RAII `CookedMesh` and `CookedHeightField` handles plus world-owned cleanup in `PhysicsWorld.~this()` (`source/engine/physics/world.d`), and added `createHeightField` (with `heightFieldHole` and per-cell `PhysicsSurfaceMaterial[]`).
  - Added POD descriptors (`BodyDesc`, `CollisionFilter`, `PhysicsSurfaceMaterial`, `PhysicsBodyType`) and `@nogc` runtime helpers (`setBodyType`, `setBodyDensity`, `isBodyAwake`/`setBodyAwake`, `setBodyBullet`, `setBodyFilter`, `setShapeSurfaceMaterial`, `applyLinearImpulse`, `applyAngularImpulse`, `PhysicsWorld.awakeBodyCount`).
  - Extended `RayCastHit` (`source/engine/physics/queries.d`) with `entityId` and `surfaceMaterialId` + `makeQueryFilter`, and `PhysicsHitEvent` (`source/engine/physics/events.d`) with `materialIdA`, `materialIdB`, `normalImpulse`, and `frictionImpulse`.
  - Added `createSphericalJoint`, `createWheelJoint`, `createPrismaticJoint`, `createFilterJoint`, joint config structs, runtime joint motor/angle/reaction helpers, and `@nogc` `BreakableJointTracker` in `source/engine/physics/joints.d`.
  - Fixed the `test-physics-box3d` DUB configuration in `dub.json` and expanded `source/demo/test_physics_box3d.d` with headless tests covering heightfields, surface materials, hit impulses, breakable weld joints, spherical ragdoll chains, filter joints, dynamic type toggles, sleeping/wake, and CCD.

- **2D Instanced `SpriteRenderer`, `Camera2D`, `SpriteRegion` & `SpriteAnim` (`2026-11-19`)** — commit `f614d28`:
  - Created `source/engine/graphics/sprite.d` (re-exported by `engine.graphics`) and `assets/shaders/sprite2d.wgsl` (`sprite2dShaderSource` in `source/engine/gpu/shaders.d`).
  - Added POD 2D primitives (`Camera2D`, `Transform2D`, `SpriteRegion`, `SpriteAnim`, `Sprite`, `SpriteBlendMode`) and instanced `@nogc` `SpriteRenderer` supporting both the HDR scene pass (pre-`resolvePost`) and the LDR present pass (post-`resolvePost`), `(layer, zOrder, sequence)` sorting, draw-call coalescing, `nearest`/`linear` sampling, `drawRect`, and transactional `reloadShader`.
- **Multiplatform Static Release Exporter (`EXPORT-NATIVE`, `EXPORT-WEB`, `2026-11-18`)** — commits `751c1fd`, `ea382cb`, `ade89b7`, `2efdc97`:
  - Dependency build script `tools/build_sdl3_deps.sh` to clone and compile static `SDL3` (`release-3.4.0`), `SDL3_image` (`release-3.2.4`), `SDL3_ttf` (`release-3.2.2`), and `FreeType 2` (`VER-2-13-3`) archives under `libs/<target>/` (with host `linux-x86_64` build and dev `.so` symlinks).
  - Dual-mode C linkage (`version (StaticSDLDeps)` static release linkage vs. lazy `SDL_LoadObject` dynamic loading during local development) in `source/bindings/sdl3_image.d` and `source/bindings/sdl3_ttf.d`.
  - DUB configurations `player-static` (`StaticSDLDeps`, `--as-needed`, static `SDL3`/`SDL3_image`/`SDL3_ttf`/`FreeType` archives) and `export` (`tools/export_main.d`) in `dub.json`.
  - Expanded `source/editor/build_export.d` (`ExportPipeline`, `ExportTarget`, `ToolchainCheck`, `BuildExportOptions`) supporting 7 targets (`linux-x86_64`, `linux-arm64`, `windows-x86_64`, `macos-arm64`, `macos-x86_64`, `macos-universal`, `web-wasm32`), preflight checks (`--check-toolchains`), bundle packaging (`.tar.gz`, `.zip`, macOS `.app` with `Info.plist`, `lipo`, ad-hoc `codesign`), and `THIRD-PARTY-LICENSES.txt` generation.
  - Emscripten WebGPU canvas support via `WGPUSurfaceSourceCanvasHTMLSelector` (`WGPUSType.surfaceSourceCanvasHTMLSelector = 0x0004_0000` in `source/bindings/wgpu.d`), `NativeSurfaceBackend.webCanvas` (`source/engine/platform/window.d`), async `emscripten_sleep(1)` adapter/device polling (`source/engine/gpu/context.d`), and `tools/web/shell.html`.
  - Export release actions wired into the Editor File menu (`MenuAction.exportLinux`, `exportWindows`, `exportMacOS`, `exportWeb`) in `source/editor/editor_app.d`.
- **Standalone Player 3D Scene Loop & `App.run` (`PLAYER-RENDER`, `2026-11-18`)** — commit `3f32b46`:
  - `App.run(scope void delegate(float dt) frameFn)` in `source/engine/app.d` with native `MonoTime` delta-time loop on desktop and `emscripten_set_main_loop_arg` thunk on `WebAssembly`.
  - `tools/player/player_main.d` upgraded to render loaded `.scene.json` entities (`Transform`, `Visual`, `MaterialOverride`, `Camera3D`) through `Scene3D` and post-processing inside `App.run`, while preserving `0 bytes` GC allocation in `--headless-frames=600 --assert-no-gc`.
- **Unified Image Pipeline (`SDL3_image`, `SDL-IMG`, `2026-11-18`)** — commit `bfbc2ab`:
  - Expanded `source/bindings/sdl3.d` with `SDL_Surface`, `SDL_Color`, `SDL_IOStream`, `SDL_SharedObject`, `SDL_ConvertSurface`, `SDL_LoadPNG_IO`, `SDL_LoadBMP_IO`, `SDL_LoadSurface_IO`, and `SDL_SetWindowIcon`.
  - Created `source/engine/assets/image.d` (`surfaceToRgba8`, `decodeImageBytes`, `decodeImageFile`, `decodeSvgBytesSized`, `saveRgbaJpg`), `Texture.fromSurface` / `fromSvgBytes` in `source/engine/graphics/texture.d`, and `Window.setIcon` in `source/engine/platform/window.d`.
  - Updated `source/engine/assets/gltf.d` (`loadImageTexture`) to load `.png`, `.jpg`, `.jpeg`, `.webp`, `.qoi`, `.gif`, `.avif`, `.svg`, `.tga`, and `.bmp` textures via `Texture.fromImageFile`.
- **Gameplay Utilities, Audio Mixer, Window Controls, Noise & Shapes (`2026-11-16`–`2026-11-17`)** — commits `4421e67`, `759f3a4`, `24d8882`, `bc57a23`:
  - `GameClock`, `Tweens`, `Timers`, SDL3 PNG screenshots (`app.saveScreenshot`), and external DUB dependency support (`examples/external-game`).
  - Window/VSync runtime controls, polyphonic `AudioMixer`, and action `InputMap`.
  - Procedural noise (`engine.math.noise`), `Mat4.trs`, and procedural 3D shape builders (`engine.graphics.shapes`).
  - 2D UI SDF font atlas, `UiBatchRenderer` 2D primitives, and `Font` fallback chain support.
- **Post-Processing, Particles, Batch Shadows & PBR Water Showcase (`2026-11-13`–`2026-11-16`)** — commits `c20749b`..`f22e616`:
  - AgX tonemapper, configurable `bloomRadius`, saturation/contrast controls, and custom post-processing passes (`PostStage`).
  - 32 point lights storage buffer, gradient IBL, custom PBR surface shaders, automatic batch shadow pass (`Scene3DTextured.renderShadows`), and billboard `ParticleSystem` / `ParticleEmitter`.
  - Interactive OpenPBR ocean & mountain river water showcase (`dub run --config=water`) with Gerstner waves, compute foam simulation (`WTR-6`), refraction, SSR, submerged caustics, wave-contact rock wetness, and SDL3 Xbox gamepad/haptics (`dub run --config=gamepad`).
- **Pure-D `meshoptimizer` v1.3 Port** — commits `353670f`..`1d46612`:
  - Cache/overdraw/fetch/strip optimizers, scalar & SSSE3 vertex/index codecs, `EXT_meshopt_compression` glTF decode, MikkTSpace-style tangent generation, LOD simplification, shadow LODs, collision proxies, and meshlet clustering (`source/engine/meshopt/`).
- **Skeletal Animation Runtime (`ozz-animation` Port)** — commits `4bbbe7f`..`083457f`:
  - Core runtime, SIMD math (`core.simd`), keyframe/track evaluation, IK, blending, CPU & GPU skinning, glTF skin importer (`gltf2ozz`), ECS pose pool & systems, and animation bench/viewer tools (`docs/animation-guide.md`).
- **Optional `steadygc` (`symgc`) Concurrent Card-Marking GC** — commits `da8cf8a`..`0e13fd0`:
  - 3-tier GC model (`source/engine/core/gc.d`, `vendor/symgc/`, `tools/build_symgc.sh`), `symgc` DUB configurations, adaptive frame-slack stepping, and zero-overhead compatibility with stock DMD/LDC GC.
- **OpenPBR Surface v1.1 Shading & Modular Shader Hot-Reload** — commits `7711b08`, `5426464`:
  - Single-pass OpenPBR Surface v1.1 pipeline (`assets/shaders/textured3d_pbr.wgsl`, `common/pbr_brdf.wgsl`) with 3-channel GGX + Charlie BRDF LUT and PCF multi-light shadows (`assets/shaders/common/shadows.wgsl`).
  - Modular WGSL preprocessor (`#include`, `#define`, `#ifdef`), CTFE shader embedding, and transactional `inotify` shader hot-reloading (`source/engine/hotreload/`).
- **Visual Scene Editor UX v1 & Physics (`Box3D`)** — commits `19b00af`..`6dcfb6b`:
  - Retained-mode UI and docking system (`engine.ui`), Unity/Godot-style scene editor (`dub run --config=editor`), raycast picking, TRS gizmos, undo/redo command stack, inspector reflection (`engine.reflect`), non-destructive Play/Pause/Step mode, `*.scene.json` / `*.asset.json` / `*.prefab.json` I/O, and rigid-body physics via Box3D (`engine.physics`).

### Changed

- **Font Rasterization Migrated to `SDL3_ttf` (`SDL-TTF`, `2026-11-18`)** — commit `70b51fd`:
  - Refactored `Font` (`source/engine/ui/text/font.d`) onto `TTF_Font*` (`TTF_OpenFontIO`, `TTF_SetFontSDF`, `TTF_SetFontHinting`, `TTF_AddFallbackFont`, `TTF_GetGlyphMetrics`, `TTF_GetGlyphImage`, `TTF_GetGlyphKerning`, `loadFromFile`, `destroy()`).
  - Updated `assets/shaders/ui2d.wgsl` Mode 1 SDF math to calibrated FreeType SDF parameters (`(alphaMask - 0.50196078) * 15.9375 * in.rectParams.x`, `SDF_PADDING = 8`).
  - Integrated glyph kerning into `Font.measure`, `shaping.truncateWithEllipsis`, and `UiBatchRenderer.drawText`.
- **Cross-Platform Guards for Windows, macOS & WebAssembly (`2026-11-18`)** — commits `3f32b46`, `ea382cb`:
  - Guarded Linux-only `inotify` (`watcher.d`), POSIX `dlfcn` / Windows `GetProcAddress` (`loader.d`), and subprocess shell runners (`build_runner.d`) for multi-target builds.
  - Added compile-time `hasSteadyGcSymbols` guard in `source/engine/core/gc.d` so `LDC`, `StaticSDLDeps`, and `WebAssembly` builds avoid referencing DMD-compiled `libsymgc-cards.a` symbols.
  - Replaced `std.math.cbrt` with `@safe pure` `pow` in `source/engine/graphics/particles.d` so `ldc2 --build=release` compiles cleanly.
- **Physics Backend Migration & MIT Licensing** — commits `a3357d8`, `8015568`:
  - Replaced native Jolt (`engine.jph`) port with Box3D (`vendor/box3d`, ImportC bindings) and relicensed repository under MIT (`LICENSE`).

### Removed

- **`stb` Legacy Code & Archive (`2026-11-18`)** — commits `bfbc2ab`, `70b51fd`:
  - Deleted `source/bindings/stb_image.d`, `source/bindings/stb_truetype.d`, `vendor/stb/` (`stb_image.h`, `stb_truetype.h`, `stb_impl.c`), `libs/libstb.a`, and removed `"stb"` from `dub.json`.

### Documentation

- Revised [docs/game-development-guide.md](docs/game-development-guide.md) to follow the concise, practical overview + deep-dive link structure defined in [AGENTS.md](AGENTS.md), covering all 2D/3D rendering, OpenPBR/IBL/shadows, post-processing, UI/fonts, ECS/scripting/GC-safe primitives, input/gamepads, clock/tweens, assets/meshopt, Box3D physics, skeletal animation, audio, hot-reload/editor, and multiplatform release export while fixing stale API examples (`Scene3DTextured`, `Sampler.create`, `loadGltfPbr`, `DebugOverlay.beginFrame`, `GizmoRenderer.grid`, `Timers`).
- Updated [docs/README.md](docs/README.md) guide index (updated `game-development-guide.md` summary and added [docs/animation-guide.md](docs/animation-guide.md)).
- Added [docs/export-guide.md](docs/export-guide.md) detailing every export target (`linux-x86_64`, `linux-arm64`, `windows-x86_64`, `macos-arm64`, `macos-x86_64`, `macos-universal`, `web-wasm32`), CLI options, static libraries, bundle layouts, and `SDL3_image`/`SDL3_ttf` formats (`2efdc97`).
- Updated [README.md](README.md), [AGENTS.md](AGENTS.md), [docs/README.md](docs/README.md), [docs/roadmap.md](docs/roadmap.md), [docs/editor-guide.md](docs/editor-guide.md), [docs/game-development-guide.md](docs/game-development-guide.md), [docs/multiplatform-and-shaders.md](docs/multiplatform-and-shaders.md), [docs/third-party-licenses.md](docs/third-party-licenses.md), and [docs/plan-sdl3-image-ttf-and-export.md](docs/plan-sdl3-image-ttf-and-export.md) (`cb565cc`, `2efdc97`).

[Unreleased]: https://github.com/leotada/dawnforge/compare/v1.3.0...HEAD
[1.3.0]: https://github.com/leotada/dawnforge/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/leotada/dawnforge/compare/v1.1.1...v1.2.0
[1.1.1]: https://github.com/leotada/dawnforge/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/leotada/dawnforge/compare/v1.0.1...v1.1.0
[1.0.1]: https://github.com/leotada/dawnforge/compare/v1.0.0...v1.0.1
[1.0.0]: https://github.com/leotada/dawnforge/releases/tag/v1.0.0
