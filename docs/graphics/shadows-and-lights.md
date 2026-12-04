# Shadows, Clustered Forward Lighting & IBL

> Back to [Graphics Topic Map](../graphics.md) · [Documentation Index](../README.md)

### ShadowMap (Depth-Only Pipeline)

Depth map for directional shadows:

- **Target** — 2D texture `depth32Float` (default 2048×2048)
- **Pipeline** — dedicated depth-only pipeline with no fragment stage
- **Light VP** — `directionalLightVP()` computes an orthographic + lookAt `Mat4` from light direction and scene bounding sphere
- **Workflow** — (1) `submitShadowPass` / depth render into shadow map, (2) `Scene3DTextured.setLighting(lightDir, lightVP, shadow)` before color pass, (3) PCF 3×3 sampling in textured fragment shader


### `FrameUniforms` (1024 bytes)

`Scene3DTextured.FrameUniforms` (`common/shadows.wgsl` `FrameUniforms`) carries global frame data:

- cascade matrices, splits and texel sizes;
- `invViewProj`, camera forward/near/far, `viewportSize`, `viewportRect` (active pixel sub-viewport) and `clusterZParams` (logarithmic Z slicing);
- fog, moon, sky and sky-sun parameters, SSR params, and `ReflectionProbeData[4]`;
- `globalWetness`, `rainIntensity`, `cloudCoverage`, and `clusteredFlags`.

`FRAME_UNIFORMS_SIZE` in `engine/gpu/pipeline.d` must match.

### Clustered Forward Lighting (`engine.gpu.clustered`, `clustered_cull_cs.wgsl`)

`Scene3DTextured` scales active unshadowed local lights to **1,024 point lights** (`@group(0) @binding(9)`) and **256 spot lights** (`@group(0) @binding(13)`) while retaining deterministic shadow budgets (**1** dir, **4** point cubemaps, **2** spot maps):

- **Frustum Grid (`16 × 9 × 24` = 3,456 clusters):** Screen tiles map via `frame.viewportRect` (preserving Editor dock panel offsets), and depth slices partition `[nearZ, farZ]` logarithmically via `frame.clusterZParams` ($d_k = \text{near} \cdot (\text{far}/\text{near})^{k/24}$).
- **Compute Culling (`ClusteredLightCuller`):** At the start of `Scene3DTextured.end()`, when `clusteredEnabled` is true and at least one local light is active, or decals are visible, the HDR scene pass suspends cleanly (`FrameContext.suspendScenePass` / `resumeScenePass`) to run two compute passes:
  1. `cs_reset` `(1, 1, 1)` clears the GPU atomic index counter in `ClusterState`.
  2. `cs_cull` `(16, 9, 24)` dispatches one 64-thread workgroup per cluster; thread 0 builds the view-space cluster AABB, all 64 threads test point spheres (`sphereIntersectsAabb`) and spot cones (exact minimum bounding sphere + behind-apex half-space check), and the cluster appends compacted indices into `clusterLightIndices` (`@binding(15)`) while writing its `{offset, pointCount, spotCount, decalCount}` `ClusterRecord` (`@binding(14)`). Decals (see [Material decals](#material-decals-enginegraphicsdecals)) are culled by the same pass with an oriented box test, and their indices follow the spot indices, newest first.
- **Shader Evaluation:** `textured3d_pbr.wgsl`, `common/simple_pbr.wgsl` (`terrain_pbr.wgsl`), and `water_surface.wgsl` all evaluate only the fragment's cluster list via `clusterIndexAt(worldPos, screenXY)` (`common/shadows.wgsl`), with explicit-LOD shadow comparisons (`textureSampleCompareLevel`) for WGSL uniformity compliance and optional runtime linear fallback (`Scene3DTextured.setClusteredCulling(false)`).
- **Stress Benchmark (`dub run --config=clustered-bench`):** Verified at `1280×720` with **1,024 dynamic point lights + 128 spot lights**: **6.386 ms p50** (`6.974 ms` p95, `103.5 FPS` avg with screenshot frame) vs **15.707 ms p50** (`52.7 FPS`) unclustered (**2.46× median speedup**), with **0 bytes** GC allocation.

### Cascaded shadow maps (`engine.scene.cascades`)

- Turn on the directional light with `lights.dir.castShadows = true`. The automatic `scene.renderShadows(frame, lights)` path then renders `GpuDirLight.cascades` into a `depth32Float` array.
- `CascadeSettings` fields:

  | Field | Default |
  |:---|:---|
  | `count` | 4 |
  | `lambda` | 0.75 (log/linear PSSM blend) |
  | `maxDistance` | 400 m |
  | `blendFraction` | 0.1 |
  | `casterMargin` | 250 m |
  | `resolution` | 2048 |
  | `receiverCulling` | true |
  | `receiverDrop` | 30 m |

- Cascades are fitted to a sphere and texel-snapped, so they do not shimmer. Each cascade culls its own casters.
- **Receiver-aware caster culling** (`receiverCulling`, `ReceiverCull`):
  - The light box encloses the slice's bounding sphere and reaches `casterMargin` toward the light, so it also contains casters behind and beside the camera.
  - A caster is drawn into a cascade only when its bounds, swept along the shadow direction down to `receiverDrop` below their bottom, touch the camera slice that cascade shades (`[splitNear, splitFar]`).
  - This applies to static ranges and cells and to dynamic instances.
  - In viatura-VI it halves the shadow draws and removes ~84% of the static shadow instances, with an identical image.
  - Raise `receiverDrop` if shadows must land on receivers far below their casters (cliffs).
- The shader blends between cascades and fades out at `maxDistance`. The foliage thickness read from the cascades (`sampleDirShadowBackAndThickness`) fades out with the shadow, so nothing past the shadow range reads the map.
- `lights.dir.debugCascades = true` tints the cascades red, green, blue and yellow.
- A caller-owned `ShadowMap` passed to `setLights` keeps the legacy single fixed map.
- Extra casters (terrain) register with `scene.addShadowCasterHook`, using `shadowVpLayout()` as `@group(0)`.


### Runtime HDR IBL (`engine.gpu.ibl_dynamic`)

- `DynamicIbl.create(gpu, scene.iblLayout())` renders the sky into a 64² `rgba16Float` environment cube with a compute shader (`ibl_sky_cs.wgsl`). It then convolves irradiance (16²) and 5 GGX specular mips.
- Work is amortized: `request(params)` starts a cycle when the sky changed visibly (`SkyIblParams.differsFrom`), and `update()` runs at most one step per frame. The cubes are double-buffered and the bind group swaps only when a cycle completes.
- `bakeNow` is for start-up. The BRDF LUT is baked into the binary (`assets/shaders/common/brdf_lut_128.bin`); after changing the integrator in `ibl.d`, rebake it with `dub test --config=library --d-version=BakeBrdfLut`.
- Call `scene.setEnvironmentBindGroup(ibl.bindGroup())` every frame.
- The CPU-prefiltered `IblEnvironment` paths remain `rgba8Unorm`.


### Scene draw order

The scene renders in this order:
1. shadows (cascades, local lights and hooks);
2. opaque batches, static buffers and opaque hooks (terrain);
3. post-opaque hooks (`addPostOpaqueHook`, for custom screen-space passes);
4. sky;
5. transparent hooks (`addTransparentHook`: refractive surfaces such as water,
   which need the sky in their opaque snapshot);
6. alpha-blended batches, then additive batches.

