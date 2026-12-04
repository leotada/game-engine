# Dawnforge

Dawnforge is a 3D game engine written in **D**, built on **WebGPU (wgpu-native)** and **SDL3**.

It ships a physically based renderer, an ECS, physics, skeletal animation, navigation, audio, a visual editor and
a release exporter. The engine core is `@safe` by default and keeps the garbage collector out of the frame loop,
while game code stays free to use the full D language.

![OpenPBR demo: multiple shadowed lights, image-based lighting, bloom and FXAA](assets/screenshots/pbr-demo.png)

**Version 1.0** · MIT license · Linux (primary) and Windows · export to Linux, Windows, macOS and the Web

---

## Contents

- [Features](#features)
- [Why D](#why-d)
- [Getting started](#getting-started)
- [Your first game](#your-first-game)
- [Demos](#demos)
- [Tools](#tools)
- [Platforms](#platforms)
- [Project layout](#project-layout)
- [Documentation](#documentation)
- [What is not in 1.0](#what-is-not-in-10)
- [License](#license)

## Features

### Rendering

- **OpenPBR Surface v1.1** materials in a single pass: coat, fuzz, thin film, anisotropy, transmission with
  refraction and dispersion, subsurface scattering, layer maps, and glTF `KHR_materials_*` support.
- **Clustered forward lighting** with up to 1,024 point and 256 spot lights, shadows for directional, point and
  spot lights, and four-cascade shadow maps for the sun.
- **Image-based lighting** (procedural, HDR and runtime-captured), local reflection probes and screen-space
  reflections.
- **Outdoor scenes:** sky with day/night cycle, weather and rain wetness, height fog, volumetric light, chunked
  splat-mapped terrain with LOD, and an ocean/river water system with Gerstner waves, caustics and buoyancy queries.
- **Decals** applied before lighting, on the world or bound to moving and skinned objects, with trails and holes.
- **Post-processing:** HDR target, bloom, ACES tone mapping, auto exposure, 3D LUTs, GTAO, and FXAA / SMAA / CMAA2.
- **Scale:** frustum and distance culling, GPU culling with multi-draw, static instance buffers, mesh and
  whole-object LODs, BC7/BC5 textures (KTX2), billboard and flipbook particles.
- **Custom surface shaders** with a WGSL preprocessor (`#include`, `#define`, `#ifdef`) and shader hot reload.
- **2D:** sprite renderer and 2D cameras, vector shapes, and SDF text through SDL3_ttf / FreeType.

### Gameplay

- **ECS:** sparse-set component stores generated at compile time by `World!(Components...)`. Entities are plain
  `uint` IDs; lookup is two array reads, iteration walks dense arrays.
- **Physics** through [Box3D](https://github.com/erincatto/box3d): rigid bodies, convex hulls, triangle meshes,
  heightfields, per-triangle surface materials, sensors, ray and shape queries, distance / revolute / weld /
  spherical / wheel / prismatic / filter joints, breakable joints, CCD and a character controller.
- **Skeletal animation:** a D port of [ozz-animation](https://github.com/guillaumeblanc/ozz-animation) with
  blending, additive layers, IK, ragdolls, sockets and GPU skinning from glTF skins.
- **Navigation:** Recast/Detour navmesh baking (multithreaded), off-mesh links, dynamic obstacles through a tile
  cache, crowd steering and ECS integration.
- **Audio:** 8-bus mixer, 3D spatial sound with Doppler, real-time `@nogc` DSP and OGG Vorbis streaming.
- **Input:** keyboard, mouse and gamepads (with rumble) behind action maps.
- **Utilities:** game clock, tweens and timers, background job queue, noise, splines.
- **Scripting:** D scripts with reflection attributes (`@component`, `@export_`) and hot reload of game code.

### Content and tooling

- **Code-first workflow & `df` CLI:** single fast CLI (`dub build --config=df`) with zero MCP overhead: compiler-driven public API lookup (`./df api` via `dmd -X`), 9-rule static guardrails + targeted/full unit tests (`./df check`), KDL `*.dfscene` validation/formatting/schema (`./df scene`), offline WGSL validation (`./df shader check`), deterministic headless simulation with the Textual World Oracle and contact sheets (`./df sim`), procedural material/lighting/arch-shape presets (`./df asset`), and optional Unix-socket live process IPC (`./df live`).
- **Visual editor** with hierarchy, inspector, scene view, gizmos, undo/redo, multi-selection, prefabs, and a
  non-destructive play mode.
- **Asset pipeline:** glTF 2.0 (`.gltf` / `.glb`), PNG / JPG / WEBP / QOI / SVG and more through SDL3_image,
  asset database with GUID `.meta` files, and import-time mesh optimization with a pure-D port of
  [meshoptimizer](https://github.com/zeux/meshoptimizer) (vertex cache, overdraw, LODs, meshlets, compression).
- **Open worlds:** KDL `*.dfscene` scenes, binary world chunks (`.gesc`) decoded on worker threads without GC, a world streamer, a
  spatial grid, a Blender scene exporter, and hot reload for assets, prefabs and `*.tune.json` tunables.
- **Release export** to static, self-contained bundles for Linux, Windows, macOS and WebAssembly, with optional
  zstd-compressed, encrypted asset packs (`GEPK` v2).
- **Profiler:** CPU zones, worker-thread zones, per-pass GPU timestamps, GPU call counters, a flight recorder of
  the last frames, and Perfetto / Chrome trace export.

## Why D

D gives the engine C-level performance and direct C interop with a much higher-level language on top:

- **Compile-time code generation.** Templates build the ECS stores and the reflection data. There is no runtime
  type lookup and no virtual dispatch in engine code.
- **Memory safety without a borrow checker.** Every module starts with `@safe:`; C calls sit in small `@trusted`
  wrappers. DIP1000 checks the lifetime of scoped references at compile time.
- **A GC that stays out of the way.** The engine core is `@nogc` from `pollEvents()` to `endFrame()`. Component
  data must be plain data (`Pod!T`), so the GC never scans it. Game code can still allocate, use `string` and
  closures, and opt into `@nogc` only where it needs to.
- **Its own low-pause garbage collector.** `steadygc` is a custom concurrent collector written by the engine's
  author for this engine ([leotada/symgc](https://github.com/leotada/symgc), vendored in [`vendor/symgc/`](vendor/symgc/)).
  It is not the stock D GC or a third-party collector. It tracks pointer writes with 512-byte card-marking
  barriers and plugs into the standard D runtime, so the engine still builds with stock DMD and LDC. It is off by
  default: enable it with `--DRT-gcopt=gc:sdcq`, or build with the card-barrier compiler for p99 pauses of about
  0.1 ms. See [docs/symgc-multiplatform-integration.md](docs/symgc-multiplatform-integration.md).

The engine also provides GC-safe building blocks for engine-owned data: `Handle!T` (generational references),
`StringId` (interned strings) and `FrameArena` (per-frame scratch memory). The reasoning and measurements are in
[docs/why-this-is-fast.md](docs/why-this-is-fast.md) and [docs/incremental-gc-research.md](docs/incremental-gc-research.md).

## Getting started

### Requirements

- A D compiler: **DMD** for development, **LDC** for release builds (tested with DMD 2.114 and LDC 1.43).
- **DUB** (ships with both compilers).
- **SDL3**, **SDL3_image** and **SDL3_ttf** shared libraries on the system for development builds.
- A C/C++ toolchain and **CMake** to build the native dependencies.
- A GPU with Vulkan (Linux), or Vulkan / DirectX 12 (Windows).

### Native libraries

The engine links a few native libraries from `libs/`. They are not committed to the repository.

```bash
# 1. wgpu-native (the bindings match v29.0.1.1)
curl -sL https://github.com/gfx-rs/wgpu-native/releases/download/v29.0.1.1/wgpu-linux-x86_64-release.zip -o /tmp/wgpu.zip
unzip -o /tmp/wgpu.zip -d /tmp/wgpu
cp /tmp/wgpu/lib/libwgpu_native.a libs/

# 2. Box3D (vendored source)
cmake -S vendor/box3d -B build/box3d -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
      -DBOX3D_SAMPLES=OFF -DBOX3D_BENCHMARKS=OFF -DBOX3D_DOCS=OFF -DBOX3D_UNIT_TESTS=OFF
cmake --build build/box3d -j
cp "$(find build/box3d -name libbox3d.a | head -1)" libs/

# 3. SDL3 static libs, Recast shim and stb_vorbis for the target
./tools/build_sdl3_deps.sh linux-x86_64

# 4. steadygc card-marking runtime (linked even when the collector is not enabled)
./tools/build_symgc.sh dmd
```

Cross-target builds and the full list of archives per target are in [docs/export-guide.md](docs/export-guide.md).

### Build and run

```bash
dub run --config=pbr          # OpenPBR material showcase
dub run --config=editor       # visual editor
dub test --config=library     # engine unit tests
```

Use `--compiler=ldc2 --build=release` for optimized builds.

## Your first game

```d
module mygame;

import engine;

@safe:

void main() {
    auto app = App.create("My Game", 1280, 720);
    scope(exit) app.destroy();

    auto scene = Scene3D.create(app.gpu);
    scope(exit) scene.destroy();
    auto cube = Mesh.cube(app.gpu);
    scope(exit) cube.destroy();

    auto camera = Camera.create(0.9f, 1280, 720);
    camera.lookAt(Vec3(0, 3, 6), Vec3(0, 0, 0));
    float angle = 0;

    app.run((float dt) {
        app.pollEvents();
        app.handleResize();
        if (app.input.keyPressed(Key.escape)) app.close();

        angle += dt;
        auto frame = app.beginFrame(Color4(0.06f, 0.08f, 0.12f));
        if (!frame.valid) return;

        scene.begin(camera);
        scene.draw(cube, Vec3(0, 0, 0), Vec3(1, 1, 1), Color4.white(), angle);
        scene.end(frame);

        app.endFrame(frame);
    });
}
```

Components are plain structs and systems are plain functions:

```d
struct Position { float x = 0, y = 0, z = 0; }
struct Velocity { float x = 0, y = 0, z = 0; }

alias GameWorld = World!(Position, Velocity);

void moveSystem(ref GameWorld world, float dt) {
    foreach (id; world.query!(Position, Velocity)()) {
        auto p = world.get!Position(id);
        const v = world.get!Velocity(id);
        world.set(id, Position(p.x + v.x * dt, p.y + v.y * dt, p.z + v.z * dt));
    }
}
```

To use the engine from your own repository, add it as a DUB dependency (see
[examples/external-game](examples/external-game)) or start from the 5 canonical
[Golden Examples](examples/golden/) using `engine.runtime` (`GameApp` + `worldBuilder`):

```json
{
    "name": "my-game",
    "dependencies": { "dawnforge": { "path": "../dawnforge" } }
}
```

The [Game Development Guide](docs/game-development-guide.md) walks through both `engine.runtime` (`GameApp` / `worldBuilder`) and every low-level subsystem with short examples.

## Demos

| Command | What it shows |
|:---|:---|
| `dub run --config=pbr` | OpenPBR materials, image-based lighting, shadowed lights |
| `dub run --config=water` | Ocean and river water, refraction, SSR, compute foam |
| `dub run --config=outdoor` | Terrain, cascaded shadows, sky, weather, fog, decals |
| `dub run --config=openworld-bench` | Large static world with culling, LOD and streaming |
| `dub run --config=anim-viewer` | Skeletal animation and GPU skinning |
| `dub run --config=game` | Crystal Collector: a small first-person game on the high-level API |
| `dub run --config=showcase` | Solar system on the scene graph with textured materials |
| `dub run --config=pong3d` | Box3D physics gameplay |
| `dub run --config=golf` | Golf hole with drag, Magnus lift and gusting wind |
| `dub run --config=marble-run` | Physics marble run |
| `dub run --config=ui-gallery` | Retained-mode UI widgets and docking |
| `dub run --config=gamepad` | Gamepad input and rumble |
| `dub run --config=benchmark` | 1,000 instanced cubes with an FPS overlay |
| `dub run --config=clustered-bench` | Clustered lighting with hundreds of lights |

<p>
  <img src="docs/images/water-wp0-ocean.jpg" alt="Ocean water demo" width="49%">
  <img src="docs/images/anim-viewer.png" alt="Animation viewer" width="49%">
</p>

## Tools

| Command | Purpose |
|:---|:---|
| `dub run --config=editor` | Visual editor: scenes, prefabs, inspector, play mode, release export |
| `dub build --config=player` | Standalone player that runs an exported project |
| `dub run --config=export -- --target=<id>` | Build a release bundle (`linux-x86_64`, `windows-x86_64`, `macos-universal`, `web-wasm32`, ...) |
| `dub build --config=pak` | Pack and optionally encrypt game assets |
| `dub build --config=gesc` | Encode, decode, inspect and verify `.gesc` world chunks |
| `dub build --config=texc` | Compress PNG textures to KTX2 BC7 / BC5 |
| `dub run --config=render-check` | GPU pixel checks of the renderer (supports `--headless`) |
| `dub build --config=df` | Unified quiet CLI (`api`, `check`, `scene`, `shader check`, `sim`, `asset`, `live`) |
| `dub run --config=lint` | Run the 9 automated engine guardrails (GC storage, `@safe:`, runtime isolation, file caps, docs sync, etc.) |

The editor, the player and the large demos accept `--headless-frames=N --assert-no-gc`, which fails if the frame
loop performs any GC allocation.

## Platforms

| Platform | Development | Release export |
|:---|:---|:---|
| Linux x86_64 (Wayland, X11) | Yes (primary) | Static ELF + `.tar.gz` |
| Linux arm64 | — | Static ELF + `.tar.gz` |
| Windows x86_64 | Yes | `.exe` + `.zip` |
| macOS (arm64, x86_64, universal) | — | `.app` + `.zip` |
| Web (WebAssembly + WebGPU) | — | `.html` + `.wasm` + `.zip` |

Linux is the platform the engine is developed and tested on day to day. See
[docs/export-guide.md](docs/export-guide.md) for toolchains and per-target notes.

## Project layout

```
source/
├── bindings/     Hand-written extern(C) bindings: SDL3, SDL3_image, SDL3_ttf, wgpu; ImportC for Box3D and Recast
├── engine/
│   ├── app.d     App: window, GPU, input and the frame loop
│   ├── animation/  ozz-animation port, IK, ragdoll, skinning
│   ├── assets/     glTF, images, KTX2, asset packs, zstd
│   ├── audio/      mixer, spatial audio, DSP, OGG streaming
│   ├── core/       logging, RAII handles, Pod/Handle/StringId/FrameArena, jobs, profiler, GC hooks
│   ├── devtools/   gizmos, debug and profiler overlays
│   ├── ecs/        ComponentStore, World!(Components...)
│   ├── editor/     editor building blocks (picking, gizmos, inspector, scene I/O)
│   ├── gpu/        wgpu context, pipelines, shadows, IBL, clustered lights, post-processing, text
│   ├── graphics/   meshes, textures, materials, sprites, particles, decals, LOD
│   ├── hotreload/  file watcher, asset / shader / script / tunable reload
│   ├── math/       vectors, matrices, quaternions, bounds, frustum, noise, splines
│   ├── meshopt/    pure-D meshoptimizer port
│   ├── nav/        Recast/Detour navigation
│   ├── physics/    Box3D gameplay API
│   ├── platform/   window, displays, input, gamepads, action maps
│   ├── project/    project.json and asset database
│   ├── reflect/    compile-time reflection, schema and serialization
│   ├── runtime/    canonical code-first runtime (GameApp, worldBuilder, SceneRenderer, PhysicsSimSession)
│   ├── scene/      cameras, scene graph, lights, KDL *.dfscene, prefabs, world chunks, streaming
│   ├── script/     scripting API
│   ├── terrain/    chunked heightmap terrain
│   ├── ui/         retained-mode UI, flexbox layout, docking
│   └── water/      water rendering, waves, buoyancy
├── editor/       Editor application
└── demo/         Demos and benchmarks
examples/         Golden Examples (examples/golden/) and external DUB dependency sample
tools/            df CLI, shader_check, player, exporter, pak / gesc / texc tools, lint, dependency build scripts
vendor/           Third-party Box3D, Recast/Detour, stb_vorbis, zipd; the engine's own steadygc collector
docs/             Guides, references and design plans
```

## Documentation

Start with the **[Game Development Guide](docs/game-development-guide.md)**. The full index is in
[docs/README.md](docs/README.md).

| Topic | Guide |
|:---|:---|
| Rendering, materials, lighting, post-processing | [graphics.md](docs/graphics.md) |
| Terrain | [terrain-guide.md](docs/terrain-guide.md) |
| Water | [water-guide.md](docs/water-guide.md) |
| Physics | [physics-quickstart.md](docs/physics-quickstart.md) |
| Animation | [animation-guide.md](docs/animation-guide.md) |
| Navigation | [navigation-guide.md](docs/navigation-guide.md) |
| Audio | [audio-guide.md](docs/audio-guide.md) |
| Editor | [editor-guide.md](docs/editor-guide.md) |
| Scripting and hot reload | [scripting-guide.md](docs/scripting-guide.md) |
| World pipeline, prefabs, Blender export | [world-pipeline-guide.md](docs/world-pipeline-guide.md) |
| World chunk format | [chunk-format.md](docs/chunk-format.md) |
| Release export | [export-guide.md](docs/export-guide.md) |
| Profiling | [profiling-guide.md](docs/profiling-guide.md) |
| Windows and displays | [window-and-displays.md](docs/window-and-displays.md) |
| Shaders and platforms | [multiplatform-and-shaders.md](docs/multiplatform-and-shaders.md) |
| Performance design | [why-this-is-fast.md](docs/why-this-is-fast.md) |

Changes between versions are listed in [CHANGELOG.md](CHANGELOG.md).

## What is not in 1.0

These are planned but not part of this release (see [docs/roadmap.md](docs/roadmap.md)):

- Networking and multiplayer
- A parallel ECS system scheduler
- Split-screen multi-viewport rendering
- Terrain and water editing tools inside the editor
- HDR swapchain output (the renderer works in HDR internally and presents in SDR)

## License

The engine is released under the [MIT license](LICENSE). Copyright © 2022–2026 Leonardo Tada.

Vendored and ported third-party code (Box3D, Recast/Detour, meshoptimizer, ozz-animation, stb_vorbis, SDL3,
FreeType, zstd, SMAA, CMAA2) keeps its own license; see [docs/third-party-licenses.md](docs/third-party-licenses.md).
