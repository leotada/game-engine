# Open-World & Outdoor Rendering (OW-2 / OW-3)

> Back to [Graphics Topic Map](../graphics.md) · [Documentation Index](../README.md)

## Open-World Rendering (OW-2)

Phase 2 of [plan-open-world-readiness.md](plan-open-world-readiness.md). Everything listed here is `nothrow @nogc` in the frame path; allocations happen only at load time. The DoD is proven by `dub run --config=openworld-bench -- --headless-frames=600 --assert-no-gc`.

### Textures: mips, anisotropy, arrays, formats

| API | Purpose |
|:---|:---|
| `TextureDesc{generateMips, normalMap}` (`TextureDesc.mipped()`, `.mippedNormal()`) | Opt-in CPU 2×2 box-filter mip chains, generated at load time (non-power-of-two safe; normal maps are renormalized per level). Passed to `fromPixels`, `fromImageFile`, `fromImageBytes`, `fromTgaFile`, `loadBmpTexture`. |
| `TextureDesc.srgb` (`TextureDesc.mippedSrgb()`) | Opt-in sRGB color texture (`rgba8UnormSrgb`) for `Texture` and `TextureArray`: the GPU decodes RGB on read and mips are averaged in linear light; alpha stays linear. Use it for albedo and emissive, never for normal, ORM or masks. glTF: `GltfImportOptions.srgbColor` (base color, emissive, sheen color). Terrain and decals: the `srgbAlbedo` argument of `TerrainMaterial.create` / `DecalRenderer.create`. sRGB textures drawn by the UI look darker, so keep UI images linear. |
| `PostSettings.outputTransfer` | `gamma22` (default, `pow(1/2.2)`) or `srgb` (exact curve). With `srgb`, an unlit sRGB texture and the linear tone mapper return the texture codes; `gamma22` is within 1 code for mid greys but lifts darks (10 becomes 18). |
| `Texture.fromR16` / `Texture.fromR32F` | Single-channel heightmaps (`r16Unorm`, `r32Float`). `r32Float` is not filterable without `float32-filterable`: use nearest sampling or `textureLoad`. |
| `TextureArray.fromLayers(gpu, layers, w, h, mips)` | `texture_2d_array` (`dim2DArray` view) for terrain splat layers. |
| `SamplerDesc{filter, wrap, maxAnisotropy}` + `Sampler.create(gpu, desc)` | Anisotropy is clamped to 1..16 and forced to 1 for nearest filtering (WebGPU rule). |

UI and 2D textures keep a single mip; the glTF loaders (`loadGltfPbr`, `loadGltfAsset`) mipmap by default.

### Zero-GC `Scene3DTextured`

- Batches are keyed by `(TexMesh*, Material*, lod)` in an open-addressed `BatchMap` with epoch reset (O(1) `begin`, up to `DEFAULT_MAX_BATCHES = 256`). Instance lists are malloc-backed `PodBuffer`s that only grow during warm-up.
- `setLights` rebuilds the frame bind group only when the sampler or one of the shadow views changes.
- `FrameContext.drawIndexed(indexCount, instanceCount, firstIndex = 0, baseVertex = 0, firstInstance = 0)` exposes the full WebGPU signature; the color pass now draws only the batch's LOD index range.

### Culling and LOD for dynamic draws

- `begin(camera)` extracts a `Frustum` (`engine.math.frustum`, Gribb–Hartmann for WebGPU `z ∈ [0,1]`, near = row 2). `TexMesh` and `Mesh` carry `localBounds` (`Aabb`) and `localSphere` computed at upload.
- In `renderShadows` / `end`, each batch is culled once and stably partitioned into `[camera | camera+light | light | culled]`, so the color pass and the directional shadow pass each draw one contiguous `firstInstance` range of a single upload.
- Point-light faces and spot views get their own caster lists: per light, each instance's world sphere is first tested against the light's range sphere, then against each view frustum (6 cube faces or the spot frustum); survivors are copied contiguously per view into one shared per-frame caster buffer, uploaded once (`gatherLightCasters`). In `openworld-bench` this cuts dynamic shadow casters from ~11,600 to ~110 per frame (one point + one spot light). With culling off, or for meshes without bounds, these views draw the whole batch.
- `RenderStats.shadowInstancesDrawn` counts dynamic casters over every shadow view.
- `setCulling(bool)` (default on) and `setDistanceCull(maxDistance, minPixelSize)` (0 disables either test).
- `drawMatrix(..., lod = LOD_AUTO)` picks the LOD per instance from `selectLod` (`engine.graphics.lod`): the coarsest level whose projected simplifier error stays under one pixel, given `setLodScreenHeight` (default 1080) and `setLodBias`. Pass an explicit level (e.g. `MeshLod.current` from `lodSelectSystem`) to get hysteresis.
- `stats()` returns `RenderStats`: batches, draw calls, shadow draw calls, dynamic submitted/visible, static visible/ranges, a per-LOD instance histogram, and `droppedDraws`.

### Batch table

Dynamic draws are grouped into one batch per `(TexMesh*, Material*, lod)` key (skinned draws use `(SkinnedMesh*, Material*)` and share the same table). A batch keeps its malloc-backed instance list and its GPU instance buffer across frames, and the buffer is created on the batch's first upload.

- **Grows on demand.** `create(gpu, maxBatches)` only sets the initial capacity (default 256). When a frame needs a new key and the table is full, the table doubles (`realloc`, `@nogc`, no GC allocation) and the lookup map is rebuilt from the frame's live batches. A small `maxBatches` costs a reallocation, never a missing draw. Pointers to batches are never held across a draw call, so moving them is safe. A hook that calls `draw*` while `end` is iterating batches is not supported.
- **Hard ceiling.** `Scene3DTextured.MAX_BATCHES_HARD` (65,536) bounds memory. Past it, new keys are dropped and counted in `RenderStats.droppedDraws`, and a warning is logged on every frame that drops a draw (existing keys still draw).
- **Stats.** `batchStats()` returns `BatchStats { used, peak, capacity, growths, droppedDraws }`:
  - `used`: batches used by the current frame, culled ones included;
  - `peak`: the highest `used` since `create`;
  - `capacity`: the current table size;
  - `growths`: how many times the table grew past the initial capacity;
  - `droppedDraws`: lifetime drops at the ceiling.

  Show `used`/`peak` in a perf overlay, or assert `peak <= budget` in a headless gate. A non-zero `growths` count means `maxBatches` can be raised to avoid the mid-frame reallocation.

### Pipeline warmup (`engine.scene.pipeline_warmup`)

`Scene3DTextured` builds most render pipelines the first time a draw needs them, on the main thread, while it
encodes the pass. Each one costs 5-15 ms of CPU, so the first frame that shows a new material, a particle
effect or a graphics option hitches. `PipelineWarmup` builds them behind a loading screen instead.

**Why there are so many variants.** A color pipeline is keyed by the surface shader id, the full `RenderState`
the draw resolves to, the vertex layout (stride 32, stride 48 with tangents, skinned) and whether the mesh has
vertex colors. The state is not only the material's: `drawState` adds

- `decals` (and `decalParallax`) to every lit, depth-writing, non-sprite material once a `DecalRenderer` is
  attached. So with decals on, no material draws with the default pipelines built by `create` /
  `createSurfaceShader`;
- `ambientAlpha` while GTAO runs, for opaque and masked materials (also the default blend with
  `AoSettings.treatDefaultBlendAsOpaque`). Static buffers always draw inside that window;
- for SSR materials under GTAO, the prepass variant and a `depthEqual` redraw;
- `doubleSided` from the mesh (`TexMesh.closed` drops back faces unless `Material.drawClosedBackFaces`);
- `sprite`, `normalXy` and `thin` from the material flags.

Shadow casters add the stock shadow pipelines, alpha-masked casters (per layout and culling), casters running a
surface shader's `displace` hook, and the batched `vs_shadow_table` casters of GPU-culled buffers. GPU-culled
static buffers also need the culling compute pipelines. The terrain has one color pipeline per (GTAO, decals,
parallax) combination. Post effects (GTAO, volumetric light, auto exposure, the tone map variant, SMAA, CMAA2,
FXAA quality, sharpening, the opaque snapshot) build theirs when first enabled.

A miss builds only the layout it needs (one pipeline, not the stride-32 and stride-48 pair).

**Usage.** The game lists what it draws; the engine derives the variants from the same functions the draws use,
so the list never names render states and stays right when the options change:

```d
import engine.scene.pipeline_warmup : PipelineWarmup;

PipelineWarmup warm;                 // keep it alive across loading frames
warm.begin(scene, app.renderer);     // after setup: decals attached, AO / SSR / AA options applied
warm.add(scene, rocks);              // every (mesh, material) group of a StaticInstanceBuffer
warm.add(scene, crateMesh, crateMat);        // draw / drawMatrix batches
warm.add(scene, particleQuad, sparkMat);     // particles are batches of a quad
warm.addSkinned(scene, heroMesh, heroMat);   // drawSkinned
warm.addTerrain(terrainRenderer);            // attached to the scene
warm.addEffects(app.renderer);       // GTAO, volumetrics, post chain of the current settings
while (!warm.step(scene, app.renderer, 4.0)) {   // build for ~4 ms, then return
    drawLoadingBar(warm.progress);               // 0..1
}
```

- `begin` reads the renderer settings (`aoAvailable`, `treatDefaultBlendAsOpaque`, `ssrMaterials`); the
  scene state (decals, shadow batching, surface shaders) is read by each `add`. Call `begin` again, then the
  same `add` calls, after the player changes the graphics options: pipelines that exist already are not
  queued, so only the new variants are built (`total` is 0 when nothing is missing).
- `step(scene, renderer, budgetMs)` builds queued steps until `budgetMs` has passed, and always at least one,
  so a budget of 0 advances one step per call. `progress`, `completed` and `total` drive a loading bar;
  `finish` builds everything at once. A step is one pipeline, or one effect's pipelines.
- `shadows = false` (before `add`) skips the shadow pipelines when the game draws no shadows.
- `addEffects(renderer, snapshot)` also queues the opaque snapshot when a material added is SSR, transmissive
  or soft, or when `snapshot` is set (water, custom passes that read the snapshot).
- Up to `MAX_WARMUP_TERRAINS` (4) terrains are queued as steps; past that they are built at once. A queued
  terrain must stay alive until the warmup ends.
- Building happens on the calling thread: pipeline creation is not asynchronous in wgpu-native (no
  `wgpuDeviceCreateRenderPipelineAsync` nor pipeline cache in the bindings), so the warmup spreads the cost
  over loading frames instead.
- Not covered: water, sky, custom post passes and UI build their pipelines in their own `create` calls, and
  hot-reloaded surface shaders drop their variants (warm again after a reload).

**Finding what escaped.** Every pipeline the scene builds is reported with a `PipelineKey` (kind, shader id,
layout, vertex colors, culling, render state):

- Built while encoding a frame (`end`, `renderShadows`): a warning names the code path, the time and the
  variant, e.g.
  `Pipeline created on demand in scene.end.opaque.static (6.97 ms): color shader=0 layout=48 colored=0 blend=alpha depthWrite=1 doubleSided=0 mask=0 ao=1 depthEqual=0 decals=1 parallax=1 sprite=0 normalXy=0 thin=0`.
  It is counted in `RenderStats.pipelinesOnDemand` (that frame), `pipelinesOnDemandTotal()` and the profiler
  counter `scene.count.pipelinesOnDemand`.
- `scene.onPipelineCreated = &fn` (`void function(ref const PipelineCreateInfo) nothrow @nogc @safe`) receives
  every creation, warmup and setup ones included: `key`, `site` (`CreateSite`, `siteName` gives the profiler
  name), `ms`, `duringWarmup`, `onDemand`. `describe(key, buf)` formats a key.
- Built outside a frame and a warmup (`site == CreateSite.setup`, e.g. `TerrainRenderer.create` building the
  shadow pipelines) is neither logged nor counted.

Effect, terrain and post pipelines keep their own `*.create.pipeline` profiler zones (see
[profiling.md](profiling.md#first-use-creation-zones)); `gpu.count.pipelinesCreated` counts every pipeline of
the frame. After a complete warmup both stay at 0 during play (the `pipelinewarmup` render check asserts it).

### LOD chains at load time

`uploadLodMesh(gpu, vertices, indices, shadowIndices, tangents, LodSettings)` (`engine.assets.gltf_optimize`) runs `buildLodChain`, concatenates every level into one index buffer and records each level's `firstIndex`, count and relative error with `TexMesh.setLodChain`. `loadGltfAsset` calls it when `GltfLoadOptions.generateLods` is set. With a chain, shadows use the LOD index ranges instead of the welded shadow index buffer (the vertex buffer is reordered by the simplifier).

For objects made of several meshes (a tree's trunk, leaves and flowers), use the whole-object LOD below instead: every part then changes level at the same distance.

**Limitation:** `simplify` (topology-preserving) cannot reduce meshes made of independent closed boxes with duplicated vertices per face (it collapses edges, and every face edge is a border). Only `simplifySloppy` (`LodSettings.sloppyFallback = true`) reduces those, and it can shrink thin planes, so validate each level against the bounding box of the original (or weld vertices before building the chain).

### Retained static instancing (`engine.scene.static_instances`)

```d
TexMesh*[]  meshes = [&rock.subMeshes[0], &tree.subMeshes[0]];
Material*[] mats   = [rock.materialPtr(0), tree.materialPtr(0)];
StaticInstanceDesc[] props = ...;              // (mesh, material, model, tint)
StaticBuildOptions o; o.maxDistance = 1600; o.minPixelSize = 1.5f;
auto sib = StaticInstanceBuffer.build(gpu, meshes, mats, props, o);
sib.setMeshCull(1, 800, 2);                    // per-mesh override
// every frame, between scene.begin and scene.end:
scene.submitStatic(sib);
```

- Built once: instances are sorted by `(mesh × material group, 128 m cell)` and uploaded into one vertex buffer. Nothing is rebuilt per frame.
- Per frame, `collectVisibleRuns` tests each `(group, cell)` range's world AABB against the frustum and the group's distance / pixel-size limits, picks **one LOD per range** from its nearest distance, and merges adjacent ranges with the same group and LOD into one `drawIndexed(count, run, firstIndex = LOD range, 0, firstInstance = run start)`.
- Shadows reuse the same ranges culled against each light's frustum, with the LOD still chosen from the camera so shadows match the visible geometry.
- Static buffers draw in the opaque pass: use depth-writing materials. Up to `MAX_STATIC_SUBMISSIONS = 8` per frame. The meshes and materials must outlive the buffer.
- `updateInstance(i, model)` / `hideInstance(i)` rewrite one instance on the GPU (slow path for rare edits; keep the new position inside the original cell).

#### GPU culling and indirect draws (`StaticBuildOptions.gpuCull`, `engine.gpu.static_cull`)

Off by default. With `gpuCull = true` a compute shader (`static_cull_cs.wgsl`) culls every instance (frustum, cascade receivers, distance, pixel size), picks its LOD and writes a compacted instance buffer plus one indirect record per (group, LOD). The scene then issues one multi-draw per (material, vertex stride, index format); plain opaque shadow casters share one per (stride, format, culling). Output order equals input order, so coplanar surfaces do not flicker. Groups are drawn in a different order than on the CPU path (sorted to merge draws), so surfaces with equal depth can resolve differently: 553 pixels of 1600x900 in a city game with `rangeLodParity`, 0 when the CPU order was forced. Vertex shaders see the same `TexInstanceData`: surface shaders, `displaceEx` and alpha masks work unchanged.

- **Views:** camera and directional shadows (cascades or the fixed map). Point and spot shadows keep the CPU path.
- **Needs** the `indirectFirstInstance` and `multiDrawIndirectCount` features; otherwise (web included) the CPU path is used. `sib.gpuCulled` tells which one is active.
- **Image:** by default distance and LOD are decided per instance instead of per range, so far objects can differ from the CPU path (681 pixels of 1600x900 in a city game).
- **Displacement:** set `Material.displacementBound` to the largest movement of a `displace` / `displaceEx` hook, or instances can vanish at the screen border while their displaced vertices are still visible.
- **Memory:** each active view keeps `instances × 100` bytes plus about 32 bytes per 64 instances. 40,000 instances with the camera and three cascades take about 16 MB. The meshes are copied into shared pools at build, so later `TexMesh.updateVertices` calls are not seen.
- **Stats:** `drawCalls` (one per multi-draw), `staticMultiDraws` (the multi-draws), `shadowDrawCalls` and
  `staticRangesDrawn` (indirect records) are filled. Instance counts (`staticInstancesVisible`, `shadowStaticInstancesDrawn`, `lodHistogram`) stay on the GPU and are not counted.
- **Large groups** are cut into parts of 64 blocks (4,096 instances), each with its own indirect records. One workgroup sums the blocks of a part per LOD with a prefix scan (one lane per block), so the cost no longer grows with blocks × LOD levels in one invocation.
- **`rangeLodParity`** takes the CPU path's per-range decisions, for comparisons.
- **Zones:** CPU `scene.staticCull`, GPU `gpu.staticCull`.

Measured (RX 6600, 1080p, LDC release, 40,000 instances, 3 cascades, two runs):

| Scene | Path | Draws color + shadow | `renderer.submit` | Static draw + shadow encode (CPU) | `gpu.scene.opaque.static` | `gpu.staticCull` | Frame |
|:---|:---|:---|:---|:---|:---|:---|:---|
| 64 materials | CPU | 1137 + 255 | 1.25 to 1.29 ms | 0.36 to 0.38 ms | 0.40 to 0.43 ms | none | 1.80 to 1.83 ms |
| 64 materials | GPU | 129 + 165 | 0.77 to 0.84 ms | 0.06 ms | 0.19 ms | 0.05 ms | 0.95 to 1.04 ms |
| 4 materials | CPU | 172 + 102 | 0.41 to 0.42 ms | 0.14 ms | 0.24 ms | none | 0.95 to 0.98 ms |
| 4 materials | GPU | 9 + 27 | 0.35 to 0.40 ms | 0.02 ms | 0.22 ms | 0.09 ms | 0.88 ms |

The gain follows the number of draws the CPU path issues. With few materials it is small.


#### Occlusion culling (Hi-Z): evaluated, not included

A history-free Hi-Z test was built on top of `gpuCull` (occluders depth-only, max-depth pyramid, test of every instance). The image was identical on and off in `render-check` (120 camera jumps, a drive, split viewports), but the cost was not recovered, so it is not part of the engine:

| Scene (1080p) | Occluded / tested | `gpu.scene.opaque.static` | Occlusion passes | `renderer.submit` | GPU frame |
|:---|:---|:---|:---|:---|:---|
| City game, patrol (3 runs, `occluderPixels` 24) | about 15,000 / 30,000 (sampled at 900p) | 2.17 → 2.16 ms | 0.34 ms | 2.22 → 2.45 ms | 5.12 → 5.39 ms |
| Test street | 16,146 / 19,889 | 1.31 → 1.35 ms | 0.11 ms | 0.35 → 0.47 ms | 1.56 → 1.68 ms |
| Test crossing | 7,231 / 8,636 | 1.57 → 1.12 ms | 0.11 ms | 0.33 → 0.43 ms | 1.81 → 1.45 ms |
| Test roof (nearly everything hidden) | 17,738 / 22,062 | 0.76 → 0.90 ms | 0.11 ms | 0.33 → 0.45 ms | 0.98 → 1.20 ms |

The game runs used `occluderPixels` 24. The default of 96 hides about 13% of the tested instances there, against 50% at 24 px, for almost the same occluder cost. At 900p `gpu.scene.opaque.static` fell by about 0.10 ms, and the GPU frame still rose by about 0.10 ms.

Why the gain is small (static analysis, after the runs):

- **Little to remove.** Hardware depth testing already rejected the hidden pixels. A CPU model of the test scenes reproduces the occluded counts of the GPU (three exact, the others within 8). In it, the shaded pixels are the same on and off, while the triangles drop about five times (street 2.05 M → 0.39 M). The hidden parts are small: house kit parts have a median of 12 triangles (mean 28). About 15,000 hidden parts in the game are roughly 0.4 M triangles, worth an estimated 0.1 ms at best.
- **Not explained.** Why the opaque pass gets slower in the street and roof scenes, with the same pixels and fewer triangles. An earlier version of this section blamed lost early depth. The model rules that out.
- **CPU cost.** `renderer.submit` rose 0.23 ms in the game. The cause was not identified.

Known defects of the branch:

- Instances are tested with the cube around their bounding sphere, not their box. For the house kit that is 59 times the volume (median), so hidden parts behind a façade often test as visible.
- Occluder selection reads every building instance (153,543, about 15 MB) before the frustum test. This is the likely reason `gpu.occlusion.occluderCull` costs 0.21 ms, against 0.09 ms for the instance test.
- The default `occluderPixels` of 96 is too strict for that game.
- The occluder pass and the instance test each run a full cull chain. The occluder depth target uses the shadow pipeline and depth bias, so the main pass cannot reuse it.
- Terrain is never an occluder, and trees never are either (their wind shader is excluded).

The code is kept, unmerged, on the local branch `feat/hiz` (275eb20). It differs from the requested two-phase design: without history nothing can go stale on camera cuts. One control of its `render-check` (translucent materials taken as occluders must change the image) misses its own threshold: 35 px, more than 100 required. The "identical image" result therefore comes from a check whose sensitivity is not proven.


### `SpatialGrid` (`engine.scene.spatial_grid`)

A loose XZ grid (default 64 m cells) for dynamic objects: `insert(userId, sphere)`, `update`, `remove` are O(1) (intrusive per-cell lists, malloc storage, free-list reuse); `query(frustum, camPos, maxDistance, outIds)` writes visible ids into a caller buffer. Spheres larger than half a cell or outside the grid go to an always-tested overflow list. Use it to skip whole groups of gameplay entities before they reach `drawModel`.

### Runtime and player scenes (`engine.runtime.scene_renderer`)

`SceneRenderer` draws a `SceneWorld` (`Transform` + `Visual` + `MaterialOverride` + `Light`) through `Scene3DTextured`, and is shared by the editor's Scene/Game views and the standalone player:

```d
auto renderer = SceneRenderer.create(app.gpu);
renderer.syncAssets(app.gpu, world);            // import referenced *.asset.json models up front
// per frame, after frame.setViewport(...):
renderer.render(app.gpu, world, frame, camera, lightSettings, viewportHeight);
```

- Mesh entities load their asset's glTF/GLB once into a cached `GltfAsset` (failures are remembered and drawn as a cube); primitives use built-in `TexMesh`es. `MaterialOverride.baseColor` / `geometryOpacity` become the instance tint.
- Scene lights are packed with `packLightsFromWorld`; a scene without lights gets a default sun. Shadows, culling and LOD are the `Scene3DTextured` ones.
- Zero GC once every referenced asset is loaded: `dawnforge-player --headless-frames=600 --render --assert-no-gc` renders 600 real frames and asserts 0 bytes.
- `FrameContext.resumeScenePass` (after shadow passes) re-applies the last `setViewport` rectangle, so panel viewports and split screens keep their rectangle.
- `.meta` `settings.lod` (`enabled`, `maxLods`, `ratio`, `maxError`) builds LOD chains in every glTF loader (`lodImportFor`, `uploadImportedMesh`).


## Outdoor Rendering (OW-3)

OW-3 adds:
- cascaded shadows;
- linear HDR height fog;
- an engine sky driven by a day/night and weather model;
- runtime HDR IBL;
- global rain wetness;
- chunked terrain;
- material decals.

Everything stays zero-GC in the frame loop. The reference scene is `dub run --config=outdoor`.


### Height fog (`engine.scene.atmosphere`)

- `FogSettings` fields: `enabled`, `color`, `density`, `heightBase`, `heightFalloff`, `startDistance`, `maxOpacity`, `sunColor`, `sunPower`.
- Fog is analytic exponential height fog with a sun in-scattering lobe, evaluated in linear HDR before bloom and tonemapping. It applies in `textured3d_pbr.wgsl`, `water_surface.wgsl`, the terrain, decals and the sky (`common/atmosphere.wgsl`, `applyFog`).
- Set it with `scene.setFog(fog)` before `begin`. Scene files store it under `settings.fog`; the editor light panel has Fog, density, falloff and base.

### Engine sky (`engine.gpu.sky`, `sky.wgsl`)

- `scene.setSkyEnabled(true)` draws a fullscreen far-plane sky after the opaque pass. It is driven only by frame uniforms:
  - the sun is the directional light, or `setSkySun` when the directional light is the moon;
  - `setSkyState(moonDir, moonIntensity, starIntensity, exposure)`;
  - cloud coverage from `setWeather`.
- `common/sky_eval.wgsl` (`evalSky`) blends night, dusk and day gradients. It adds Mie scattering, overcast grey, stars, the moon, fBm clouds, and the sun halo and disc.
- Stars are round dots with a jittered center and a radial falloff, one per equiangular cube-face cell at most. They never get smaller than one pixel (`SkyInputs.pixelAngle`, from screen derivatives in `sky.wgsl`), and a widened star keeps its energy.
- `common/sky_frame.wgsl` builds `SkyInputs` from the frame uniforms (`frameSkyInputs()`, `frameSky(dir)`). Include it (after `shadows.wgsl` and `sky_eval.wgsl`) in any shader that reflects the sky, such as water, so reflections and fog match the visible sky exactly.

### Day/night and weather (`engine.scene.time_of_day`)

- `TimeOfDay`:
  - fields `hours`, `latitudeDeg`, `declinationDeg`, `dayLengthSec`, `northOffsetDeg`, `sunIntensity`, `moonLightIntensity`;
  - `advance(dt)` moves the clock;
  - `sunDirection` computes the solar path.
- `Weather`:
  - fields `cloudCoverage`, `rainIntensity`, `wetness`, `fogScale`;
  - `setTarget(clouds, rain)`, then `update(dt)` blends toward the target;
  - rain only starts once the sky is overcast, surfaces wet while it rains and dry afterwards.
- `evaluateEnvironment(tod, weather)` returns an `EnvironmentState` with sun, moon, stars, the light to use (sun by day, moon by night), fog color and weather values.
- Apply it with:
  - `applyEnvironment(env, lights, fog, baseDensity)` for the directional light and fog;
  - `applyEnvironmentToScene(env, scene)` for the sky and weather uniforms;
  - `skyIblParams(env, time)` for runtime IBL.


### Rain wetness

- `scene.setWeather(wetness, rain, clouds)` feeds `frame.globalWetness`.
- `textured3d_pbr.wgsl` applies a water coat: darker albedo, low coat roughness, IOR 1.333. It is weighted by an upward-facing mask and skipped for instances with `custom.w = 1` (sheltered or indoor).
- Terrain darkens and glosses rain-facing surfaces the same way. Decals are part of the surface and get
  wet with it (`DecalStyle.wetness`).

### Terrain (`engine.terrain`)

The terrain is a chunked heightmap with PBR splatting:
- one instanced draw per LOD with geomorphing and skirts;
- an `r32Float` heightmap read in the vertex shader;
- top-4 height-blended layers out of 8, triplanar cliffs and de-tiling;
- shadows in every cascade;
- Box3D colliders that match `heightAt` within 1 cm.

Full guide: [terrain-guide.md](terrain-guide.md).

