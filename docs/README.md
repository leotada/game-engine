# Documentation Index

Entry point for humans and agents. Every file in `docs/` is listed once in the [catalog](#catalog).
`~tok` is the approximate size in tokens (bytes / 4): for a doc of **8k or more**, read its outline first
(`grep -n '^##' docs/<doc>.md`) and then only the section you need.

Lookup order: [task routing](#task-routing) → [module map](#module-map) → [catalog](#catalog).
Source of truth: code > guides > `CHANGELOG.md` > plans. Project rules: [AGENTS.md](../AGENTS.md).

## Task routing

| To… | Read | Code |
|:---|:---|:---|
| AI-first / code-first game development (`df` CLI, `engine.runtime`, Oracle, presets) | [agentic-programming-guide.md](agentic-programming-guide.md) | `examples/external-game/`, `examples/golden/`, `engine/runtime/` |
| Start a game, game loop, `App` options | [game-development-guide.md](game-development-guide.md) §1–2, [examples/golden/](../examples/golden/) | `source/engine/app.d`, `source/engine/runtime/` |
| Render 3D: meshes, OpenPBR materials, lights, shadows | [graphics.md](graphics.md) (topic map), [materials-openpbr.md](graphics/materials-openpbr.md), [shadows-and-lights.md](graphics/shadows-and-lights.md) | `engine/gpu/`, `engine/graphics/`, `engine/scene/scene3d_textured.d` |
| Write or change a WGSL shader, surface shaders | [multiplatform-and-shaders.md](multiplatform-and-shaders.md), [surface-shaders.md](graphics/surface-shaders.md) | `assets/shaders/`, `engine/gpu/shader.d`, `engine/gpu/shaders.d` |
| Post-processing, AA, GTAO, volumetrics, exposure | [post-processing.md](graphics/post-processing.md), guide §4 | `engine/gpu/post*.d`, `gtao.d`, `volumetric.d`, `auto_exposure.d` |
| Open-world: culling, LOD, static instancing, streaming, pipeline warmup | [open-world-and-outdoor.md](graphics/open-world-and-outdoor.md), [world-pipeline-guide.md](world-pipeline-guide.md) | `engine/scene/` (`streamer.d`, `static_instances.d`, `pipeline_warmup.d`) |
| Outdoor: CSM, fog, sky, weather, decals | [shadows-and-lights.md](graphics/shadows-and-lights.md), [open-world-and-outdoor.md](graphics/open-world-and-outdoor.md), [decals.md](graphics/decals.md), guide §3.7 | `engine/scene/cascades.d`, `atmosphere.d`, `time_of_day.d`, `engine/gpu/sky.d`, `engine/graphics/decals.d` |
| Terrain | [terrain-guide.md](terrain-guide.md) | `engine/terrain/` |
| Water | [water-guide.md](water-guide.md) | `engine/water/` |
| 2D sprites, 2D camera | guide §5 | `engine/graphics/sprite.d` |
| UI widgets, fonts, docking | guide §6, [editor-guide.md](editor-guide.md) | `engine/ui/`, `engine/gpu/text.d` |
| ECS, components, systems | guide §7, [why-this-is-fast.md](why-this-is-fast.md) | `engine/ecs/` |
| GC rules & automated guardrails (9 rules), `Pod!T`, `Handle!T`, `StringId`, `FrameArena` | [gc-policy.md](gc-policy.md) | `engine/core/` (`pod.d`, `handle.d`, `strings.d`, `arena.d`), `tools/lint.d` |
| steadygc (`symgc`) collector | [symgc-multiplatform-integration.md](symgc-multiplatform-integration.md) | `engine/core/gc.d`, `vendor/symgc/` |
| Jobs, clock, tweens, timers | guide §7.3, §9 | `engine/core/jobs.d`, `clock.d`, `tween.d` |
| Input, gamepads, action maps | guide §8 | `engine/platform/` |
| Window size, scale, monitors, fullscreen modes | [window-and-displays.md](window-and-displays.md) | `engine/platform/window.d`, `display.d` |
| Load assets: images, glTF, KTX2, pak | guide §10, [export-guide.md](export-guide.md) (media formats) | `engine/assets/` |
| Mesh optimization, LODs, meshlets | guide §10, [plan-meshoptimizer.md](plan-meshoptimizer.md) (outline first) | `engine/meshopt/` |
| Physics (Box3D) | [physics-quickstart.md](physics-quickstart.md) | `engine/physics/`, `source/bindings/box3d/` |
| Skeletal animation, IK, ragdoll, GPU skinning | [animation-guide.md](animation-guide.md) | `engine/animation/`, `engine/gpu/skinned.d` |
| Audio: mixer, DSP, 3D, OGG streaming | [audio-guide.md](audio-guide.md) | `engine/audio/` |
| Navigation: navmesh, crowds, obstacles | [navigation-guide.md](navigation-guide.md) | `engine/nav/`, `source/bindings/recast/` |
| Scene files, prefabs, hot-reload, tunables, splines, Blender export | [world-pipeline-guide.md](world-pipeline-guide.md) | `engine/scene/`, `engine/hotreload/`, `tools/blender_export_scene.py` |
| Binary world chunks (`.gesc`) | [chunk-format.md](chunk-format.md) | `engine/scene/chunk_binary*.d`, `tools/gesc_main.d` |
| D scripting, reflection UDAs, script hot-reload | [scripting-guide.md](scripting-guide.md) | `engine/script/`, `engine/reflect/`, `engine/hotreload/` |
| Visual editor | [editor-guide.md](editor-guide.md) | `source/editor/`, `engine/editor/` |
| Export a release (Linux, Windows, macOS, Web) | [export-guide.md](export-guide.md) | `source/editor/build_export.d`, `tools/export_main.d`, `tools/build_sdl3_deps.sh` |
| Profile a slow frame / hitch | [profiling-guide.md](profiling-guide.md) (how-to), [profiling.md](profiling.md) (reference) | `engine/devtools/profiler.d`, `engine/gpu/gpu_profiler.d`, `engine/gpu/frame_stats.d` |
| Add a WGPU / SDL3 binding | [AGENTS.md](../AGENTS.md) "Bindings" | `source/bindings/` |
| DMD release build crashes (`-inline`) | [dmd-inline-crash.md](dmd-inline-crash.md) | — |
| Look up public `engine.*` APIs, run quiet CLI checks | `./df api`, `./df check`, `./df scene`, `./df shader check`, `./df asset`, `DF_LOG=off` | `tools/df/` |
| Run headless simulation, World Oracle, contact sheets, live IPC | `./df sim`, `./df live`, guide §14 | `engine/devtools/` (`world_oracle.d`, `sim_harness.d`, `live_ipc*.d`) |
| Check what is pending | [roadmap.md](roadmap.md) | — |
| Third-party licenses | [third-party-licenses.md](third-party-licenses.md) | `vendor/*/LICENSE*`, `engine/animation/LICENSE-ozz-animation.md` |

"guide §N" = [game-development-guide.md](game-development-guide.md), section N.

## Module map

`engine/` below means `source/engine/`. Each package has a `package.d` re-export (`import engine.<pkg>;`).

| Package | Contents | Doc |
|:---|:---|:---|
| `engine.app` (`app.d`) | `App`: window + GPU + input + run loop | guide §2 |
| `engine.runtime` | canonical code-first runtime: `GameApp`, `worldBuilder`, components, lighting, `scene_load`, `physics_sim`, `SceneRenderer` | guide §1–2 |
| `engine.core` | log, RAII `resource`, `pod`, `podbuf`, `handle`, `strings`, `arena`, `gc`, `jobs`, `clock`, `tween`, `rng`, `profiling`, `attrs` | [gc-policy.md](gc-policy.md), guide §7, §9 |
| `engine.ecs` | `World!(...)`, `ComponentStore`, `SceneWorld` | guide §7 |
| `engine.math` | vec, mat, mat3, quat, bounds, frustum, ray, spline, noise | — |
| `engine.platform` | window, display, input, input_map, input_script, gamepad | [window-and-displays.md](window-and-displays.md), guide §8 |
| `engine.gpu` | WGPU context, renderer, pipelines, buffers, shaders, shadow, sky, IBL, clustered lights, post / AA / GTAO / volumetric / exposure, skinning, static culling, text, profiler, frame stats | [graphics.md](graphics.md) |
| `engine.graphics` | mesh, texmesh, texture, material (+ pool, presets), model (glTF), LOD, decals, particles, sprites, primitives | [graphics.md](graphics.md) |
| `engine.scene` | camera, controllers, scene graph, lights, `Scene3D(Textured)`, KDL `*.dfscene` (`kdl`, `scene_kdl`, `scene_kdl_json`, `scene_file`), prefabs, streamer, spatial grid, static instances, cascades, atmosphere, time of day, splines, GESC chunks, pipeline warmup | [graphics.md](graphics.md), [world-pipeline-guide.md](world-pipeline-guide.md), [chunk-format.md](chunk-format.md) |
| `engine.assets` | image (SDL3_image), BMP, PNG, glTF (+ optimize), KTX2, BC, cube LUT, pak, zstd (pure-D) | guide §10, [export-guide.md](export-guide.md) |
| `engine.meshopt` | pure-D meshoptimizer v1.3: indexgen, vcache, overdraw, simplify, codecs, meshlets, tangents | [plan-meshoptimizer.md](plan-meshoptimizer.md) |
| `engine.terrain` | heightmap chunks, generation, splat, renderer, Box3D colliders | [terrain-guide.md](terrain-guide.md) |
| `engine.water` | `WaterRenderer`, `WaterBody`, waves, queries, buoyancy, `WaterSurface` | [water-guide.md](water-guide.md) |
| `engine.physics` | Box3D gameplay API: world, bodies, queries, joints, events, character | [physics-quickstart.md](physics-quickstart.md) |
| `engine.animation` | ozz-animation runtime port: sampling, blending, IK, tracks, skinning, ragdoll, glTF skins, ECS | [animation-guide.md](animation-guide.md) |
| `engine.audio` | mixer engine, DSP, spatial, OGG stream | [audio-guide.md](audio-guide.md) |
| `engine.nav` | Recast/Detour bake, navmesh, crowd, ECS, debug draw | [navigation-guide.md](navigation-guide.md) |
| `engine.ui` | retained UI tree, style/theme, flexbox layout, SDF text, widgets, docking | guide §6 |
| `engine.script` | `ScriptContext`, module entry | [scripting-guide.md](scripting-guide.md) |
| `engine.reflect` | UDAs (`@component`, `@export_`, `@range`, `@choices`), descriptors, schema & validation, serialize | [scripting-guide.md](scripting-guide.md) |
| `engine.hotreload` | inotify watcher, build runner, module loader, asset / shader / tunable reload | [world-pipeline-guide.md](world-pipeline-guide.md), [scripting-guide.md](scripting-guide.md) |
| `engine.project` | `project.kdl`, `AssetDatabase` (GUIDs + KDL `.meta`), asset refs | [editor-guide.md](editor-guide.md) |
| `engine.devtools` | gizmos, overlay, profiler, animation overlay, `world_oracle`, `contact_sheet`, `sim_harness`, `live_ipc` | [profiling.md](profiling.md), guide §14 |
| `engine.editor` | editor-side scene logic: picking, gizmo tool, inspector, commands, scene IO and renderer | [editor-guide.md](editor-guide.md) |

Outside `source/engine/`:

| Path | Contents |
|:---|:---|
| `source/bindings/` | `extern(C)` bindings: `wgpu.d`, `sdl3.d`, `sdl3_image.d`, `sdl3_ttf.d`, `box3d/`, `recast/` (C++ shim), `stb_vorbis/` |
| `source/editor/` | editor app: `editor_app.d`, `play_mode.d`, `build_export.d`, `shortcuts.d`, `panels/` |
| `source/demo/`, `tools/player/` | demos (one `dub.json` config each) and the standalone player |
| `tools/` | `df/` (`df` unified CLI: `api`, `check`, `scene`, `shader`, `sim`, `asset`, `live`), `shader_check/`, `lint.d`, `export_main.d`, `gesc_main.d`, `pak_main.d`, `texc_main.d`, `migrate_json_to_kdl.py`, Blender scripts, `build_sdl3_deps.sh`, `build_symgc.sh`, `web/`, `ozz/`, `meshopt-oracle/`, `benchmarks/` |
| `assets/shaders/` | WGSL shaders (`common/` holds shared includes) |
| `vendor/` | vendored sources (`symgc`, `zipd`, `box3d`, `recastnavigation`, `stb`) |
| `dub.json` | every build config: `grep -n '"name"' dub.json` |

## Catalog

### Guides and reference — current behavior

| Doc | ~tok | Covers |
|:---|---:|:---|
| [agentic-programming-guide.md](agentic-programming-guide.md) | 2k | Building games with Dawnforge using AI agents: `df` CLI loop, `engine.runtime`, KDL `.dfscene`, `SimHarness` + World Oracle, pitfalls, `v1.3.0` knobs |
| [game-development-guide.md](game-development-guide.md) | 15k | Practical overview of every subsystem (§1–15) with short examples; links to the deep dives |
| [graphics.md](graphics.md) | 0.5k | Topic map linking to the `docs/graphics/` deep-dive guides |
| [graphics/architecture.md](graphics/architecture.md) | 5k | 3-layer GPU architecture (WGPU), SDL3, core pipelines, shaders, library/build/render-check overview |
| [graphics/materials-openpbr.md](graphics/materials-openpbr.md) | 6k | OpenPBR Surface v1.1, alpha mask, anti-tiling, textures, BC7/BC5, vertex colors, thin geometry, glTF models |
| [graphics/surface-shaders.md](graphics/surface-shaders.md) | 4k | Custom surface shaders (`surface`, `displace`, `displaceEx`), foliage shadow batching, particles |
| [graphics/shadows-and-lights.md](graphics/shadows-and-lights.md) | 2k | `ShadowMap`, `FrameUniforms`, Clustered Forward Lighting, CSM, runtime HDR IBL, draw order |
| [graphics/post-processing.md](graphics/post-processing.md) | 3k | Antialiasing & sharpening, specular AA, `PostPassDesc`, GTAO, volumetric light, auto exposure & LUT |
| [graphics/open-world-and-outdoor.md](graphics/open-world-and-outdoor.md) | 7k | Zero-GC `Scene3DTextured`, culling & LOD, batch table, pipeline warmup, static instancing, fog, sky, weather |
| [graphics/decals.md](graphics/decals.md) | 4k | Material & object decals: `DecalStyle`, quotas, UV transform, trails, parallax, cutout holes |
| [multiplatform-and-shaders.md](multiplatform-and-shaders.md) | 2k | Wayland/X11, Win32, Android, Metal surfaces; WGSL preprocessor and shader hot-reload |
| [window-and-displays.md](window-and-displays.md) | 2k | Window pixel vs window-coordinate size, scale, focus; monitors, refresh rates, fullscreen modes |
| [terrain-guide.md](terrain-guide.md) | 4k | Chunked heightmap terrain: splat layers, LOD / geomorphing, shadows, Box3D colliders, generation |
| [water-guide.md](water-guide.md) | 4k | `WaterRenderer` / `WaterBody`, Gerstner waves, caustics, wet marks, queries, buoyancy, `WaterSurface` |
| [physics-quickstart.md](physics-quickstart.md) | 2k | Box3D API: world, shapes, mass, sensors, hit events, queries, joints, character |
| [animation-guide.md](animation-guide.md) | 4k | ozz-animation port, IK, ECS integration, GPU skinning |
| [audio-guide.md](audio-guide.md) | 2k | 8-bus mixer, `@nogc` DSP (VHF radio, biquads), 3D Doppler, OGG Vorbis streaming |
| [navigation-guide.md](navigation-guide.md) | 3k | Recast/Detour baking (`NavBakeConfig`), off-mesh links, `.navmesh` + `TileCache`, obstacles, `NavCrowd`, ECS |
| [world-pipeline-guide.md](world-pipeline-guide.md) | 7k | Asset / prefab / scene hot-reload, `*.tune.kdl` tunables, road splines, Blender chunk exporter |
| [chunk-format.md](chunk-format.md) | 3k | GESC binary chunks: columnar entities, zstd blocks, v2 component blocks, GC-free decode, `dawnforge-gesc` |
| [scripting-guide.md](scripting-guide.md) | 2k | D scripting API, reflection attributes, lifecycle, hot-reload rules |
| [editor-guide.md](editor-guide.md) | 4k | Editor architecture, panels, play mode, workflow |
| [export-guide.md](export-guide.md) | 7k | Release export (`--target=<id>`), CLI flags, static deps, media formats |
| [profiling-guide.md](profiling-guide.md) | 2k | How to profile: enable, instrument, recipes for slow frames, hitches, threads, comparisons |
| [profiling.md](profiling.md) | 5k | Profiler reference: CPU zones, workers, GPU timestamps, call counters, flight recorder, Perfetto |
| [gc-policy.md](gc-policy.md) | 2k | Two-layer GC model, `Pod!T` / `Handle!T` / `StringId` / `FrameArena`, measured numbers, steadygc tiers |
| [symgc-multiplatform-integration.md](symgc-multiplatform-integration.md) | 3k | steadygc (`symgc`) runtime hooks and compiler integration per platform |
| [why-this-is-fast.md](why-this-is-fast.md) | 1k | Why the ECS / SoA layout is fast |
| [dmd-inline-crash.md](dmd-inline-crash.md) | 1k | DMD 2.113 `-inline` SIGSEGV in the SIMD backend: cause, reproducer, workaround |
| [third-party-licenses.md](third-party-licenses.md) | 2k | Licenses of ported and vendored code |

### Plans — status

Plans follow the [conventions](#plan-conventions). Done plans are history: read the guide, not the plan.

| Doc | ~tok | Status | Scope |
|:---|---:|:---|:---|
| [roadmap.md](roadmap.md) | 3k | Active | Backlog, priorities, implementation order |
| [plan-ai-native.md](plan-ai-native.md) | 13k | Done (`AI-0`..`AI-8`) | Code-first, agentic-first engine architecture: `df` CLI, `dmd -X` API index, `engine.runtime`, KDL `.dfscene`, headless GPU, `df sim` World Oracle, presets & arch shapes, guardrails, god-file splits & Golden Examples, `df live` IPC (#15) |
| [plan-split-screen.md](plan-split-screen.md) | 8k | Pending | Split-screen co-op: multi-viewport rendering + gamepads (#11) |
| [plan-parallel-ecs.md](plan-parallel-ecs.md) | 1k | Pending | Parallel system scheduler (#9) |
| [plan-networking.md](plan-networking.md) | 2k | Pending | Multiplayer primitives, platform connectors (#10) |
| [plan-terrain-water.md](plan-terrain-water.md) | 1k | Pending (water part delivered) | Terrain and water editor tools (#7) |
| [plan-scripting-hot-reload.md](plan-scripting-hot-reload.md) | 1k | In progress (shaders done) | Asset, data and shader hot-reload (#8) |
| [plan-meshoptimizer.md](plan-meshoptimizer.md) | 19k | Done through M9; M10 not started | Pure-D meshoptimizer v1.3 port |
| [plan-openpbr.md](plan-openpbr.md) | 6k | Done (`PBR-0–5`, `OPBR-1–9`) | OpenPBR Surface v1.1, IBL, shadows, transmission, SSS, probes (#3) |
| [plan-physics-api.md](plan-physics-api.md) | 1k | Done (`P0–P6` + `OW-1`) | Gameplay physics API on Box3D (#1) |
| [gc-safe-architecture-plan.md](gc-safe-architecture-plan.md) | 4k | Done (#9 deferred) | GC-safe adoption + static lint (#2) |
| [plan-post-processing.md](plan-post-processing.md) | 1k | Done | Bloom, tone mapping, FXAA (#4) |
| [plan-animation.md](plan-animation.md) | 1k | Done (via the ozz port; AN-2 replaced by `.ozz`) | Skeletal animation + glTF skinning (#5) |
| [plan-ozz-animation-port.md](plan-ozz-animation-port.md) | 19k | Done: runtime (`OZ-0–14`) and glTF offline pipeline (`OZ-15–22`, §15) | ozz-animation runtime + glTF offline pipeline → pure D (`engine.animation`) |
| [plan-editor-ux.md](plan-editor-ux.md) | 3k | Done (v1) | Scene editor UX (#6) |
| [plan-water-realism.md](plan-water-realism.md) | 7k | Done (`WTR-0–6`) | Water optics: refraction, SSR, caustics, JONSWAP + foam sim, benchmarks |
| [plan-water-engine-port.md](plan-water-engine-port.md) | 4k | Done (`WP-0–10`) | Water demo → `engine.water` |
| [plan-sdl3-image-ttf-and-export.md](plan-sdl3-image-ttf-and-export.md) | 9k | Done | SDL3_image / SDL3_ttf + static multiplatform export (#12) |
| [plan-navigation-recast.md](plan-navigation-recast.md) | 14k | Done via C shim (`OW-6`); pure-D port deferred | NavMesh, TileCache obstacles, crowds (`engine.nav`) |
| [plan-open-world-readiness.md](plan-open-world-readiness.md) | 12k | Done (`OW-1..OW-8`) | 9 km² semi-open-world readiness (#13) |
| [plan-ow3-outdoor-rendering.md](plan-ow3-outdoor-rendering.md) | 6k | Done | OW-3: CSM, fog, sky / weather / IBL / wetness, terrain, decals |
| [plan-decals-v2.md](plan-decals-v2.md) | 3k | Done | Decal parallax, group quotas, trails, cutout holes |
| [plan-viatura-rendering.md](plan-viatura-rendering.md) | 2k | Done (Hi-Z evaluated, left out) | Opt-in rendering features requested by Viatura VI (#14) |

### Research and history

| Doc | ~tok | Status | Note |
|:---|---:|:---|:---|
| [incremental-gc-research.md](incremental-gc-research.md) | 7k | Research | GC pause research and benchmarks; rules derived from it are in [gc-policy.md](gc-policy.md) |
| [physics-box3d-benchmark.md](physics-box3d-benchmark.md) | 1k | History | JPH-D vs Box3D benchmark behind the physics migration |
| [jph-port-plan.md](jph-port-plan.md) | 3k | **Cancelled** | Jolt → D port, replaced by Box3D |

## Plan conventions

Every `plan-*.md` has: **Objective** · **Current State** (real repository paths, no overclaiming) · **Out of Scope** ·
**Dependencies** · **Phases** (each with a one-line Definition of Done) · **Acceptance Criteria** ·
**Cross References**. Its first lines carry a `> **Status:**` line that matches the catalog above.

Before marking anything done, verify the referenced code. All documentation is in English.
