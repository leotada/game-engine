# Graphics Architecture

The engine uses **WGPU-native** as its GPU abstraction and **SDL3** for windowing/input, running natively on Linux Wayland (with transparent X11 fallback), Windows, Android, and macOS/iOS.

## 3-Layer Model (Godot-Inspired)

```
┌──────────────────────────────────────────────────────┐
│  Scene Layer — Gameplay API (engine/scene/*)         │
│  ├── Scene3D          → batched instanced (colored)  │
│  ├── Scene3DTextured  → batched instanced (textures) │
│  ├── SceneGraph       → Transform hierarchy          │
│  ├── Camera           → perspective projection       │
│  └── Controllers      → Orbit / Fly / FirstPerson    │
├──────────────────────────────────────────────────────┤
│  Graphics Layer — Graphic assets (engine/graphics/*) │
│  ├── Mesh       → vertex/index (pos+normal)          │
│  ├── TexMesh    → vertex/index (pos+normal+uv)       │
│  ├── Texture    → GPU texture + SDL3_image / TGA     │
│  ├── Material   → PBR bind group (params + maps)     │
│  ├── Sprite     → SpriteRenderer, Camera2D, SpriteAnim│
│  ├── Color4     → RGBA float                         │
│  └── primitives → cube, pyramid, diamond, quad, etc. │
├──────────────────────────────────────────────────────┤
│  GPU Layer — Low-level WGPU wrappers (engine/gpu/*)  │
│  ├── App/Renderer → beginFrame / resolvePost / end   │
│  ├── PostProcessor → bloom + ACES + FXAA             │
│  ├── Pipeline3D   → colored + textured PBR instanced │
│  ├── PipelineText → alpha-blended bitmap text        │
│  ├── ShadowMap    → depth32Float + depth-only pass   │
│  ├── IblEnvironment → cubemap + irradiance + LUT    │
│  ├── TextRenderer → bitmap font atlas (8×8 CP437)   │
│  ├── Buffers      → vertex, index, uniform, dynamic  │
│  ├── Shaders      → modular WGSL sources + preprocessor│
│  └── GpuContext   → Instance→Adapter→Device→Queue   │
├──────────────────────────────────────────────────────┤
│  Assets + DevTools                                   │
│  ├── assets/bmp.d   → 24/32-bpp BMP → Texture        │
│  ├── assets/gltf.d  → glTF mesh + PBR materials     │
│  ├── devtools/gizmos.d  → 3D line overlay primitives │
│  └── devtools/overlay.d → FPS + structured HUD       │
├──────────────────────────────────────────────────────┤
│  Bindings (bindings/wgpu.d + sdl3.d + box3d/)        │
│  └── extern(C) nothrow @nogc — direct C99 ABI        │
├──────────────────────────────────────────────────────┤
│  libwgpu_native.a          │  libSDL3.so             │
│  (Vulkan/Metal/DX12)       │  (Wayland/X11 + audio)  │
└──────────────────────────────────────────────────────┘
```

### When to Use Each Layer

| Goal | Target API |
|:---|:---|
| Draw colored 3D meshes | `Scene3D` + `Mesh` + `Camera` |
| Draw textured 3D meshes | `Scene3DTextured` + `TexMesh` + `Material` |
| Draw 2D sprites & spritesheets | `SpriteRenderer` + `Camera2D` + `SpriteRegion` + `SpriteAnim` (`engine.graphics.sprite`) |
| Transform hierarchy (solar systems, joints, attachments) | `SceneGraph` |
| Orbital / Fly / First-person camera control | `engine.scene.controllers` |
| Directional shadows | `ShadowMap` + textured pipeline |
| Load BMP / glTF from disk | `engine.assets.bmp`, `engine.assets.gltf` |
| Play WAV sound effects | `engine.audio.engine` |
| Debug HUD / bitmap text | `TextRenderer` |
| Debug lines, grids, axes | `engine.devtools.gizmos` |
| Debug FPS + structured labels | `engine.devtools.overlay` |
| Custom procedural shapes | `Mesh.fromData` + `Vert` |
| Custom pipeline / shader | `engine.gpu.pipeline`, `engine.gpu.shader` |
| Direct GPU buffer control | `engine.gpu.buffer` |
| Raw WGPU API calls | `bindings.wgpu` |

## WGPU-native

GPU backend based on the WebGPU specification, implemented in Rust by the [wgpu-native](https://github.com/gfx-rs/wgpu-native) project. Advantages over bgfx or direct OpenGL:

- **Vulkan, Metal, and DX12** via a unified, modern interface.
- **Strict validation** in debug builds — clear errors instead of silent GL state corruption.
- **Declarative API** — explicit descriptors for pipelines, buffers, and textures.
- **Native compute shader support** (for future GPU simulation systems).

### Integration

We maintain **manual `extern(C)` bindings** rather than third-party bindbc packages for three reasons:

1. Full control over included functions and structs.
2. No external dub package dependencies that could fall out of sync with webgpu.h.
3. Zero wrapper overhead — direct calls into the C ABI.

Bindings are located in `source/bindings/wgpu.d`, based directly on official `webgpu.h` headers.

### GPU Lifecycle & Multiplatform Surfaces

```
wgpuCreateInstance()
  └─→ wgpuInstanceCreateSurface()     ← NativeSurfaceInfo (Wayland / fallback X11, Win32, Android, Metal)
  └─→ wgpuInstanceRequestAdapter()    ← compatible with surface, high-performance
        └─→ wgpuAdapterRequestDevice()
              └─→ wgpuDeviceGetQueue()
              └─→ wgpuSurfaceGetCapabilities() ← dynamic format (BGRA8/RGBA8) and present mode (mailbox/fifo)
              └─→ wgpuSurfaceConfigure()       ← safe, negotiated configuration
```

For detailed multiplatform architecture, see [multiplatform-and-shaders.md](multiplatform-and-shaders.md).

### Frame Loop

```
1. beginFrame → offscreen HDR render pass (rgba16float + depth24Plus)
2.   Scene3D / Scene3DTextured / GizmoRenderer (and optional HDR SpriteRenderer) draw into HDR target
3. resolvePost → end HDR pass
4.   bloom pass (threshold / downsample / upsample) when enabled
5.   tone map (ACES / Reinhard / Linear / AgX + exposure / saturation / contrast) → LDR
6.   FXAA pass when enabled → swapchain
7.   reopen present pass (load-op, no depth) for LDR SpriteRenderer / UiBatchRenderer / TextRenderer
8. endFrame → submit command buffer + wgpuSurfacePresent()
```

The optional shadow depth pass runs as a separate submit **before** `beginFrame`, or inside the frame via `Scene3DTextured.renderShadows(frame, lights)`.

#### HDR Scene Pass vs. LDR Present Pass

The renderer splits each frame across two color spaces and formats:

| Pass | Frame State | Color Format | Depth | Purpose & Renderers |
|:---|:---|:---|:---|:---|
| **HDR Scene Pass** | `frame.postResolved == false` (between `beginFrame` and `resolvePost`) | `WGPUTextureFormat.rgba16Float` (linear HDR) | `depth24Plus` | Linear scene lighting, values `> 1.0` for emissive glow and bloom. Runs `Scene3D`, `Scene3DTextured`, `GizmoRenderer`, and optionally `SpriteRenderer` (`hdrAlpha` / `hdrAdditive`). |
| **LDR Present Pass** | `frame.postResolved == true` (between `resolvePost` and `endFrame`) | Swapchain (`bgra8Unorm` / `rgba8Unorm`) | None | Post-processed display image (`[0.0, 1.0]`). Runs `UiBatchRenderer`, `TextRenderer`, and optionally `SpriteRenderer` (`ldrAlpha` / `ldrAdditive`) when crisp UI/2D colors without bloom or tone-map compression are desired. |

`PostProcessor` (`engine/gpu/post.d`) bridges the two passes inside `resolvePost`, converting the `rgba16Float` scene buffer into the swapchain format (with optional custom `PostStage.beforeTonemap`, `afterTonemap`, and `afterUi` passes).

## Render Pipelines

### Pipeline3D

Pipeline for colored 3D geometry with instanced rendering:

- **Vertex buffer 0** — geometry: `float32x3 position + float32x3 normal` (stride=24)
- **Vertex buffer 1** — instances: `4×float32x4` model matrix columns (stride=64, step=instance)
- **Depth** — depth24Plus, depthWriteEnabled, depthCompare=less
- **Primitive** — triangleList, CCW front face, back-face culling
- **Shader** — WGSL with VP × model transformation and directional N·L lighting

### PipelineText

Pipeline for bitmap text (FPS overlay, debug text):

- **Vertex buffer** — `float32x2 position + float32x2 texcoord` (stride=16)
- **Blend** — srcAlpha / oneMinusSrcAlpha (alpha blending)
- **Depth** — depth24Plus, depthWrite=false, depthCompare=always (overlay)
- **Font atlas** — 128×48 R8Unorm texture, 8×8 CP437 glyphs (ASCII 32-127)
- **Shader** — WGSL with screen size uniform, sampler + texture binding

### SpriteRenderer (2D Instanced Pipeline)

Pipeline for batched, sorted 2D sprites (`engine/graphics/sprite.d`):

- **Vertex buffer 0** — unit quad `float32x2 unitPos` in `[0, 1]²` (stride=8, 6 `uint16` indices)
- **Vertex buffer 1** — per-instance `SpriteInstance` (stride=64, `step=instance`): `posSize` (`vec4f`), `uvRect` (`vec4f`), `color` (`vec4f`), `originSinCos` (`vec4f`)
- **Bind group (`@group(0)`)** — `binding 0` = 64-byte `Mat4 viewProj` uniform, `binding 1` = `nearest` or `linear` clamp sampler, `binding 2` = `texture_2d<f32>`
- **Four pipeline variants** — `ldrAlpha` / `ldrAdditive` targeting swapchain format with no depth attachment (`frame.postResolved == true`), and `hdrAlpha` / `hdrAdditive` targeting `Renderer.sceneFormat()` (`rgba16Float`) with `depth24Plus`, `depthWriteEnabled = false`, `depthCompare = always` (`frame.postResolved == false`)
- **Sorting & Coalescing** — in-place `@nogc` ShellSort over `Pod!SpriteCmd` indices by `(layer, zOrder, sequence)`, merging consecutive runs with matching `(viewKey, blend, filter)` into single `drawIndexed(6, runCount)` calls

### Pipeline3D Textured (OpenPBR Surface v1.1)

Variant of Pipeline3D implementing the single-pass **OpenPBR Surface v1.1** shading model, PCF shadows, and IBL:

- **Vertex buffer 0** — geometry: `float32x3 position + float32x3 normal + float32x2 uv` (stride=32), tangent-extended (`MESH_TANGENT`, stride=48, `vec4f tangent`), or GPU-skinned (`MESH_TANGENT` + `SKINNED`, stride=80, `SkinnedVertex`: `pos + normal + uv + tangent + vec4u joints + vec4f weights`)
- **Vertex buffer 1** — instances: `TexInstanceData` (4×`float32x4` model + `vec4f` tint + `vec4f` custom + `uint32x2` decal receiver at location 13 + 2 reserved words, stride=112); vertex shaders transform normals with the $3 \times 3$ adjugate (cofactor transpose, `Mat4.transformNormal`) so non-uniform scaling preserves correct lighting
- **Bind groups:**
  - `@group(0) Frame` (`FRAME_BINDING_COUNT` = 22 entries, one layout shared by every scene-space pipeline) — 1024-byte `FrameUniforms` (viewProj, dirLight, cascades, SSR params, `ReflectionProbeData[4]`, atmosphere/sky, `viewportRect`, `clusterZParams`) at 0, comparison sampler at 1, directional/point/spot shadow maps at 2–8, point-light storage at 9, shared water data at 10 (`GpuWaterData`, `common/waves.wgsl`; see [Water](#water-enginewater)), 5-mip opaque HDR scene pyramid (`opaqueSceneColorMap`) at 11, resolved opaque scene depth (`opaqueSceneDepthMap`) at 12, spot-light storage at 13, cluster grid records (`16 × 9 × 24` clusters) at 14, compacted per-cluster light and decal index pool at 15, decal records (world, then object) at 16, decal albedo and normal arrays at 17 and 18, decal sampler at 19, decal ORM array at 20, and object decal ranges per target at 21 ([Material decals](#material-decals-enginegraphicsdecals))
  - `@group(1) Material` (`MATERIAL_BINDING_COUNT` = 13 entries) — 240-byte `MaterialParams` UBO (`15 × vec4f`: Base, Specular/IOR/Anisotropy, `anisotropyRotation`, Coat, Fuzz, Thin-Film min/max thickness, Emission, Geometry Opacity, Transmission color/weight/depth/dispersion/thickness, Subsurface weight/color/radius/radiusScale/anisotropy, and the surface options `alphaCutoff`, `softDistance`, `thinRadius`, `thinPixels`, `lightWrap`, `flipbookGrid`, `flipbookBlend`), filtering sampler, albedo + MR/normal/occlusion/emissive maps (`2..6`), surface params UBO (`7`), and optional `MaterialLayerMaps` (`8..12`: `coat`, `coatNormal`, `fuzz`, `anisoFilm`, `transmission`, bound with 1×1 defaults when omitted)
  - `@group(2) IBL` — irradiance cubemap, prefiltered specular (mips), 3-channel BRDF LUT (`R`: GGX scale, `G`: GGX bias, `B`: Charlie sheen directional albedo), sampler
  - `@group(3) Skin` *(skinned variant only)* — read-only storage buffer of concatenated `mat4x4<f32>` joint palettes (`Scene3DTextured.drawSkinned`)
- **Fragment (`assets/shaders/common/pbr_brdf.wgsl`, `assets/shaders/textured3d_pbr.wgsl`)** — Complete OpenPBR v1.1 slabs (`OPBR-1`–`9`):
  - **Base & Specular:** Qualitative Fujii Oren-Nayar diffuse (`baseDiffuseRoughness`, attenuated by `1 - transmissionWeight` and `1 - subsurfaceWeight`), IOR-derived dielectric $F_0$ modulated by `coatIor` (`dielectricF0UnderCoat`), multi-scattering energy-compensated anisotropic GGX (with per-pixel `anisoFilm` tangent rotation and strength), and $F_{82}$-tint conductor Fresnel (`specularColor`)
  - **Thin-Film Iridescence:** Physical Airy thin-film reflectance modulating dielectric/conductor Fresnel (`thinFilmWeight`, `thinFilmThicknessMin`..`thinFilmThickness` driven by `anisoFilm.a`, `thinFilmIor`)
  - **Coat Slab:** Dielectric clearcoat GGX with per-pixel weight/roughness (`coatMap`), tangent-space `coatNormalMap`, optical absorption tint (`coatColor`), coat-induced base roughening (`coatRoughenBase`), and internal reflection darkening (`coatDarkening`)
  - **Fuzz / Sheen Slab:** Charlie microcylinder NDF + Ashikhmin visibility (`fuzzWeight`, `fuzzColor`, `fuzzRoughness`, modulated by `fuzzMap`) energy-conserved over coat and base
  - **Subsurface & Thin-Walled Translucency (`OPBR-8`):** Penner pre-integrated per-channel RGB wrap scattering + back-lit exponential profile (`subsurfaceWeight`, `subsurfaceColor`, `subsurfaceRadius`, `subsurfaceRadiusScale`, `subsurfaceAnisotropy`, modulated by `transmissionMap.b`), directional shadow blocker thickness estimation (`sampleDirShadowBackAndThickness`), and Henyey-Greenstein thin-walled back-face transmission (`MaterialFlags.thinWalled`; one shadow tap for the back side unless `MaterialFlags.fullBackShadow`, see [Cheap trees and foliage](#cheap-trees-and-foliage))
  - **Refractive Transmission (`OPBR-7`):** 4-pass `Scene3DTextured.end()` (0 standard opaque → 1 SSR opaque + water → 2 `Material.transmissive` / alpha back-to-front → 3 additive), sampling `opaqueSceneColorMap` via screen-space refracted UVs with roughness-based mip selection, optional RGB dispersion (`transmissionDispersion`), Beer-Lambert volume absorption, and coat/fuzz attenuation
  - **Local Probes & SSR (`OPBR-9`):** Parallax-corrected box/sphere `@component ReflectionProbe` volumes (`MAX_REFLECTION_PROBES = 4`, `Scene3DTextured.setReflectionProbes`) + 16-step adaptive raymarched SSR with 3-step binary refinement (`Scene3DTextured.setSsr`, `MaterialFlags.ssr`) blended into base and coat specular IBL. SSR marches the resolved *opaque* scene (pass 0), so it reflects cars, buildings and terrain drawn as standard opaque materials, but not other `MaterialFlags.ssr` materials (pass 1), transparent/transmissive surfaces, or anything off-screen (use `ReflectionProbe` for those)
  - **glTF 2.0 Mapping (`engine.assets.gltf`):** Parses `doubleSided` (back faces of closed meshes are still culled, see [Cheap trees and foliage](#cheap-trees-and-foliage)), material `name`, and `KHR_materials_ior`, `KHR_materials_specular`, `KHR_materials_clearcoat`, `KHR_materials_sheen`, `KHR_materials_iridescence`, `KHR_materials_emissive_strength`, `KHR_materials_anisotropy`, `KHR_materials_transmission`, `KHR_materials_volume`, `KHR_materials_dispersion`, and `KHR_materials_diffuse_transmission` (`buildGltfLayerMaps` packs per-pixel layer maps at load time in `loadGltfAsset` and `loadGltfSkinnedCharacter`)
- **Usage** — `Scene3DTextured.setLighting` / `setEnvironment` / `setSsr` / `setReflectionProbes`; `Scene3DTextured.create(gpu, maxBatches, createIbl: false)` skips the procedural sky/IBL prefilter (~1 s in debug) and starts with a flat-grey environment, for scenes that bind a shared one via `setEnvironment` / `setEnvironmentBindGroup` right after creation (e.g. a second scene for unlit particle pools); `Material.create(gpu, scene.materialLayout, sampler, albedo, params, mr, norm, ao, emissive, layers)` (`GpuContext` requests `maxSampledTexturesPerShaderStage = 32` via `WGPULimits`)
- **Color target** — `Renderer.sceneFormat()` = `rgba16float` (offscreen, not swapchain); tone mapping in `resolvePost`

### Custom Surface Shaders: `surface`, `displace`, `displaceEx`

`Scene3DTextured.createSurfaceShader(wgsl)` splices game WGSL into the OpenPBR shader; assign the id to `Material.surfaceShader`. The snippet defines `fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut` and may define **one** vertex hook. Read `frame.time`, `surfaceParams.p0 .. p3` (`Material.updateSurfaceParams`) and the vertex-visible material bindings from it.

| Hook | Signature | Receives |
|:---|:---|:---|
| `displace` (original) | `fn displace(localPos: vec3<f32>, localNormal: vec3<f32>) -> vec3<f32>` | object-space position and normal only |
| `displaceEx` (extended) | `fn displaceEx(d: DisplaceIn) -> vec3<f32>` | `d.localPos`, `d.localNormal`, `d.uv`, `d.custom` (per-instance vec4), `d.instancePos` (model translation), `d.objectScale` (model column lengths) |

- **Compatibility:** `displace` keeps compiling and behaving as before. When both are defined, `displaceEx` wins. Detection is textual (`fn displaceEx(` / `fn displace(`) in `composeSurfaceShader`, which emits an `engineDisplace(...)` wrapper that both the main vertex stage and the shadow stage call. Existing shaders need no change; a new hook is purely additive (no new binding, no pipeline-layout change), which is why it was chosen over a changed `displace` signature or an extra bind group.
- **Per-instance vec4:** `d.custom` is the instance `custom` vec4 that already rides in the 112-byte `TexInstanceData` (`StaticInstanceDesc.custom`, `drawMatrix(..., custom)`). Stock meaning is `x` emission multiplier, `y` white flash, `z` dissolve, `w` shelter; a surface shader may reinterpret the channels it does not use (zero emission makes `x` free; keep `z` out of reach of dissolve). Use it for a per-instance phase, e.g. `sin(frame.time * speed + d.custom.x)`. `d.instancePos` also differs per instance for a free phase seed.
- **Painted bend weight:** the mesh UV is exposed (`d.uv`), so a modeler can paint the weight into a UV channel (e.g. `uv.y`). Vertex color is **not** exposed to the vertex hook (it lives in an optional stream the shadow passes do not bind); `surface` reads it as `in.vertexColor`.
- **Shadow passes:** materials with either hook get a depth-only `vs_shadow` pipeline (cascades, point cube faces, spot maps; dynamic batches and `StaticInstanceBuffer`) built lazily from the same composed module, with the same `surfaceParams`, `frame.time` and instance data, so shadows follow the animation. Materials without a hook keep the stock shadow pipeline. Skinned meshes do not use surface shaders. Shadow group 0 holds the frame uniforms (binding 0) and the light matrix (binding 20, dynamic offset); group 1 is the material bind group.
- **Batched shadow casters:** when a snippet's vertex hook reads only `surfaceParams`, `frame.time`, instance data and the vertex (no material textures or other material fields), static GPU-culled casters of every material with that shader share one draw per shadow view: the per-material `surfaceParams` are read from the shared parameter buffer by instance (`Scene3DTextured.batchShadowCasters`, on by default). See [Cheap trees and foliage](#cheap-trees-and-foliage).
- **Cost:** the per-instance vec4 needs no extra memory (it is part of the existing stride). A displaced caster re-reads the 16-byte `custom` attribute once per instance per shadow view (e.g. 4 cascades + local faces) and binds a second pipeline/bind group when switching between displaced and stock casters; there is no extra buffer or upload. Displacement ALU runs once per vertex per shadow view in addition to the main pass.

```wgsl
fn surface(in: SurfaceIn, base: SurfaceOut) -> SurfaceOut { return base; }
fn displaceEx(d: DisplaceIn) -> vec3<f32> {
    let bend = d.uv.y;                                   // painted weight
    let sway = sin(frame.time * 1.7 + d.custom.x) * surfaceParams.p0.x * bend;
    return d.localPos + vec3<f32>(sway / d.objectScale.x, 0.0, 0.0);
}
```

Verification: `dub run --config=surface-shadow-check` renders a top-down scene at two times and asserts, from a frame capture, that shadows of dynamic, static and legacy `displace` casters move by the analytic amount, that `displaceEx` separates instances (phase from `custom.x`) and that a stock control stays still. Unit tests in `engine.gpu.shaders` cover the composition.

### Alpha Mask

`Material.renderState.alphaMask = true` discards pixels whose opacity (albedo alpha × `geometryOpacity` × tint alpha, or the `surface()` opacity) is below `MaterialParams.alphaCutoff`, and writes the rest as opaque. No sorting is needed, so `blend` can stay `BlendMode.opaque`.

- **Color:** a pipeline variant with the WGSL constant `ALPHA_MASK` on; other materials compile it to false.
- **Shadows:** masked casters get their own depth pipelines with a discard, for cascades, point and spot maps, on the dynamic, skinned, `StaticInstanceBuffer` and `displace` / `displaceEx` paths. Opaque casters keep the depth-only pipelines. Masked casters read the full vertices, not the position-only shadow indices.
- **Limit:** shadow passes test the albedo alpha. Opacity computed by `surface()` is not evaluated there.
- **Mips:** `TextureDesc.alphaCoverage = cutoff` rescales the alpha of every mip so the fraction of the surface kept by the alpha test stays that of level 0. The fraction is measured with bilinear filtering and wrapped addressing (`alphaCoverageOf`), so thin shapes such as wire grids also keep their coverage. Distant foliage and fences do not thin out. Measured far away (512x512 mask, mip 2 to 3): noise 0.258 of 0.267, grid 0.171 of 0.179; plain mips give 0.002 and 0.113.
- **glTF:** `GltfImportOptions.alphaModes` applies `alphaMode` and `alphaCutoff`: `MASK` sets the mask and coverage mips, `OPAQUE` sets `BlendMode.opaque`, `BLEND` keeps the default state.

Verification: `dub run --config=render-check -- --check=mask`.

### Anti-tiling

Three opt-in tools against visible texture repetition (`common/hex_tiling.wgsl`):

- **Hex-tiling** (`MaterialFlags.antiTiling`): the UV plane is cut into hexagons about a third of a texture wide. Albedo, metal-roughness, normal and occlusion are each read three times, one read per nearby hexagon, each with a random offset and rotation, and blended with weights that favor the brighter read (Mikkelsen 2022, "Practical Real-Time Hex-Tiling", JCGT 11(3)). `antiTilingRotation` is the largest turn as a fraction of half a turn: 1 for isotropic surfaces, 0 for offsets only. `antiTilingContrast` (0.6) sets how much the brightest read wins near the hexagon edges. The normal of each read is rotated back into the mesh's tangent frame, MikkTSpace with +Y along −V. Emissive, coat, fuzz and the other maps keep one read. Patterns on a grid (bricks, roof tiles, planks, paving) blur at the hexagon edges; use the offset below instead.
- **Per-object UV offset** (`MaterialFlags.objectUvOffset`): each object shifts its UV by up to `objectUvOffset` (16 by default), picked from the translation of its model matrix. There is no rotation, so rows stay level. Copies of a mesh around the world, or buildings sharing a material with metric UVs, no longer start their textures at the same point. It is also applied in alpha-masked shadow passes.
- **Terrain:** see [terrain-guide.md](terrain-guide.md) (`TerrainLayer.antiTiling`, `TerrainRenderSettings.macro*`).

Cost: about three times the texture reads of those four maps. On a game map at 1600×900, a terrain with five hex layers went from 0.6 to 1.06 ms of GPU.

Verification: `dub run --config=render-check -- --check=antitile`:
- The autocorrelation of a plane with a 40× repeated texture drops from 1.00 at its period to 0.03 with hex-tiling, and to 0.02 with offsets only. Brightness is kept within 5%.
- Lighting from a normal map baked from the same heights still follows the visible slope (correlation −0.87 with hex-tiling, −0.95 without). With a wrong sign it would fall to about 0.
- Two copies of a quad differ only with `objectUvOffset`.

### ShadowMap (Depth-Only Pipeline)

Depth map for directional shadows:

- **Target** — 2D texture `depth32Float` (default 2048×2048)
- **Pipeline** — dedicated depth-only pipeline with no fragment stage
- **Light VP** — `directionalLightVP()` computes an orthographic + lookAt `Mat4` from light direction and scene bounding sphere
- **Workflow** — (1) `submitShadowPass` / depth render into shadow map, (2) `Scene3DTextured.setLighting(lightDir, lightVP, shadow)` before color pass, (3) PCF 3×3 sampling in textured fragment shader

## Benchmark

The 3D benchmark demonstrates the instanced pipeline with 1,000 spinning cubes:

- **1,000 cubes** arranged in a 10×10×10 grid, spacing 1.5
- **Instanced rendering** — one draw call for all cubes
- **~1800 FPS** (Linux/Vulkan, mailbox present mode, vsync disabled)
- **FPS overlay** — bitmap text updated every frame
- **Perspective camera** — FOV 45°, lookAt, near=0.1, far=200.0

## SDL3

SDL3 is used strictly for:

- **Windowing** — `SDL_CreateWindow()` with native Wayland support
- **Events** — keyboard, mouse, window close, quit
- **Native properties** — `SDL_GetWindowProperties()` extracts platform handles (`wl_display`, `wl_surface`, Win32 HWND, Android window, or Metal layer)

We do not use SDL_Renderer or SDL_gpu. SDL acts as a thin platform layer; all rendering flows through WGPU.

### SDL3 Bindings

In `source/bindings/sdl3.d`:

- Init/Quit, Window, Events, Properties, Timer, Metal
- `SDL_Scancode` with USB HID values
- `SDL_Event` union (128 bytes, SDL3 compatible)
- Property strings for Wayland, X11, Win32, Android, and Metal

## Shaders

The engine uses **WGSL** (WebGPU Shading Language), compiled directly by the WGPU runtime. Shaders are organized in `assets/shaders/` with an include preprocessor, compile-time CTFE embedding, and transactional runtime hot-reloading.

### cube3d.wgsl

Vertex shader transforming positions by VP × model matrix (instanced) and passing normals to fragment shader. Fragment shader computes directional N·L lighting:

```wgsl
@group(0) @binding(0) var<uniform> vp: mat4x4f;

@vertex
fn vs_main(
    @location(0) pos: vec3f,
    @location(1) normal: vec3f,
    @location(2) model0: vec4f,  // model matrix columns (per-instance)
    @location(3) model1: vec4f,
    @location(4) model2: vec4f,
    @location(5) model3: vec4f,
) -> VSOut {
    let model = mat4x4f(model0, model1, model2, model3);
    var out: VSOut;
    out.position = vp * model * vec4f(pos, 1.0);
    out.normal = (model * vec4f(normal, 0.0)).xyz;
    return out;
}
```

### text2d.wgsl

Vertex shader for text quads in screen space. Fragment shader samples R8Unorm atlas and applies color:

```wgsl
@group(0) @binding(0) var<uniform> screenSize: vec2f;
@group(0) @binding(1) var fontSampler: sampler;
@group(0) @binding(2) var fontTexture: texture_2d<f32>;
```

### sprite2d.wgsl

Instanced 2D sprite shader transforming unit quads around a normalized `origin` with per-instance rotation `(sin, cos)`, UV sub-rectangle interpolation (`mix(uvRect.xy, uvRect.zw, unitPos)`), RGBA tint, and alpha cutout (`tex.a <= 0.001`):

```wgsl
struct SpriteUniforms { viewProj: mat4x4<f32> };
@group(0) @binding(0) var<uniform> spriteU: SpriteUniforms;
@group(0) @binding(1) var spriteSampler: sampler;
@group(0) @binding(2) var spriteTexture: texture_2d<f32>;
```

## Textures and Materials

`engine/graphics/texture.d` encapsulates GPU RGBA8 texture creation, configurable samplers, and uncompressed TGA loading. It also provides procedural helpers (`checker`, `solid`) for testing.

`engine/graphics/material.d` creates a `@group(1)` bind group with the 240-byte OpenPBR Surface v1.1 `MaterialParams` UBO (Base, Specular/IOR/Anisotropy, Coat, Fuzz/Sheen, Thin-Film Iridescence, Emission, Geometry Opacity, Transmission/Volume/Dispersion, Subsurface/Thin-Walled Translucency, `flags`, surface options) + sampler + albedo, optional standard maps (`2..6`), surface params (`7`, a 64-byte slot of a buffer shared by up to 256 materials, uploaded once per frame), and optional `MaterialLayerMaps` (`8..12`). Missing maps use default 1×1 textures (`MaterialDefaults`).

### Supported Image Formats

| Format | Module | Notes |
|:---|:---|:---|
| TGA (uncompressed) | `engine.graphics.texture` | 24/32-bpp, minimal loader |
| BMP (24/32-bpp, uncompressed) | `engine.assets.bmp` | Flips row order vertically |
| glTF 2.0 / GLB (mesh + OpenPBR) | `engine.assets.gltf`, `engine.graphics.model` | `loadGltfMesh` / `loadGltfPbr` (first primitive) and `loadGltfAsset` (all meshes, primitives, materials, node tree; `.glb`, `data:` buffers, embedded images) with `KHR_materials_{ior,specular,clearcoat,sheen,iridescence,emissive_strength,anisotropy,transmission,volume,dispersion,diffuse_transmission}` + layer texture maps |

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

### Cheap trees and foliage

Five engine changes make vegetation cheap without touching game code. The first four are on by default and each has an opt-out. Whole-object LOD needs the game to build its meshes with it.

| Change | Default | Opt-out | What it saves |
|:---|:---|:---|:---|
| Shared surface parameters | always | none | One queue write per frame for every material's `surfaceParams`, instead of one per `updateSurfaceParams` call |
| Batched displaced shadow casters | on | `Scene3DTextured.batchShadowCasters = false` | One shadow draw per (surface shader, cascade) instead of one per material |
| Closed meshes draw front faces only | on | `Material.drawClosedBackFaces = true` | The hidden back faces of double-sided closed meshes (shading overdraw) |
| One shadow tap for thin walls | on | `MaterialFlags.fullBackShadow` | The second 3×3 PCF lookup and the shadow-map thickness read of thin-walled subsurface |
| Whole-object LOD | opt-in | n/a | Triangles of far objects, all parts switching together |

**Shared surface parameters** (`engine.graphics.surface_params`). Each material owns a 256-byte slot of a 64 KB chunk buffer. `Material.updateSurfaceParams` only writes a CPU mirror; `Renderer.endFrame` uploads the dirty range of each chunk in one write (`flushSurfaceParams`). The color pass binds the slot as before (binding 7, at the slot offset).

**Batched displaced shadow casters.** A surface shader whose `displace` / `displaceEx` hook reads only `surfaceParams`, `frame.time`, the instance data and the vertex gets a second shadow module (`vs_shadow_table`). That module reads `surfaceParams` from the chunk buffer as a storage array, indexed by a per-instance slot filled at `StaticInstanceBuffer.build`. Consecutive GPU-culled static casters with the same surface shader, chunk, mask state and culling then draw in one multi-draw per shadow view. Hooks that read material textures or other material fields keep one draw per material (`surfaceDisplaceBatchable` decides from the WGSL text). Only static GPU-culled buffers batch. Dynamic draws and the CPU path keep one draw per material.

**Closed meshes draw front faces only.** At upload, `TexMesh.closed` tells whether the mesh is closed and faces outward: vertices closer than a millionth of the bounds diagonal are welded (UV and normal seams split vertices), every directed edge must have a reverse twin, and the signed volume must be positive (`isClosedMesh(verts, indices)` in `engine.graphics.closed_mesh`, usable on CPU data; meshes above 3 M indices count as open). The test is linear, `nothrow @nogc` and allocates nothing on the GC heap: it welds through a hash on one packed cell key and balances edges in per-vertex buckets built by a counting sort, in one per-thread scratch block (kept up to 8 MB). It still costs about 1.5 ms for 65,000 triangles, so a caller that knows the answer passes it: `TexMesh.fromData(gpu, verts, indices, shadowIndices, Closedness.closed)` (or `.open`; the default `.detect` runs the test). The built-in cube, quad and sphere declare theirs, LOD chains (`uploadLodMesh`, `uploadObjectLodPart`) test only their full level, and `TexMesh.derive` inherits the source's value. The back faces of a closed mesh only show from inside, so a double-sided material culls them on that mesh, in color and shadow passes, on the static (CPU and GPU culled) and dynamic paths (`drawsBackFaces(material, meshClosed)`). Open meshes (leaf cards, planes) keep both faces. Set `Material.drawClosedBackFaces` when the camera can enter the mesh. Skinned meshes are not tested and keep the material state. `TexMesh.updateVertices` does not update `closed`.

**One shadow tap for thin walls.** Thin-walled subsurface (`MaterialFlags.thinWalled`) lit from behind used `sampleDirShadowBackAndThickness`: a second 3×3 PCF (two when blending cascades) and a shadow-map thickness read per pixel. A thin wall has no depth to measure, so it now takes one hardware-filtered tap (2×2) just behind the surface along the light (`sampleDirShadowBackThin`) and keeps `transmissionThickness`. `MaterialFlags.fullBackShadow` restores the full lookup. Solid subsurface is unchanged.

**Whole-object LOD** (`engine.graphics.object_lod`, `StaticInstanceDesc.objectId`). A tree drawn as trunk + leaves + flowers is three meshes; with separate chains each part changes level at its own distance, and the parts can disagree. `buildObjectLod(partVertices, partIndices, settings, dropFromLevel, partColors)` simplifies every part to the same number of levels and gives each level one error in object units (the largest of the parts). `uploadObjectLodPart(gpu, lod, part)` uploads a part with that chain. Parts of one instance share a nonzero `StaticInstanceDesc.objectId`: they are culled and pick their level from the sphere around the whole object, so they appear, vanish and change level together (GPU and CPU paths; `updateInstance` keeps that sphere).

```d
import engine.graphics.object_lod;

ObjectLodSettings ls;                     // levels 4, ratio 0.4, maxError 0.25, sloppy fallback
auto lod = buildObjectLod([trunkVerts, leafVerts], [trunkIdx, leafIdx], ls);
auto trunk = uploadObjectLodPart(gpu, lod, 0);
auto leaves = uploadObjectLodPart(gpu, lod, 1);
foreach (t, ref tree; trees) {            // one id per tree, same id on every part
    descs ~= StaticInstanceDesc(0, barkMat, tree.model);
    descs[$ - 1].objectId = cast(uint) t + 1;
    descs ~= StaticInstanceDesc(1, leafMat, tree.model);
    descs[$ - 1].objectId = cast(uint) t + 1;
}
```

- **Foliage defaults:** no attribute weights, `simplifySloppy` when the regular simplifier stalls (it may open holes within the level's error), ratio 0.4 per level, `minTriangles` 8 per part.
- **Dropping parts:** `dropFromLevel[p]` empties part `p` from that level on (flowers, fruit). An empty level draws nothing.
- **Merged far level:** `ObjectLodSettings.mergeFarLevel` adds a last part that holds every part's coarsest triangles with `partColors[p]` as vertex color, empty at the other levels, while the other parts are empty at the last level. Draw it with one material that multiplies the vertex color (white base color) to replace several draws per object at a distance.
- **Errors** are in object units with mesh scale 1; the instance scale applies as usual. Keep `lodBias` at 1 unless the far levels look too coarse.

Verification: `dub run --config=render-check` with `--check=shadowbatch` (batched and per-material shadows identical, fewer draws; a control with equal parameters differs), `--check=backfaces` (same image from outside, nothing drawn from inside a closed mesh unless the opt-out is set, open meshes keep both faces), `--check=thinwall` (one tap within 8% of the full lookup, an occluder still darkens the back light), `--check=objectlod` (each level painted its own color: trunk and crown agree for every tree on the GPU and CPU paths, and disagree for some tree without the id). Unit tests cover the closed-mesh test (including a differential test against the sort-based version it replaced, `isClosedMeshReference`), the parameter pool, the batchable test, object spheres and the LOD chains.

Measured in Viatura VI (RX 6600, 1080p, LDC release, GPU culling, 52,000 plants with 66 wind materials, mean of 3 runs of 10 s). Each "off" row turns one change off on the branch:

| Run | Frame | `gpu.frame` | `gpu.scene.opaque.static` | `gpu.staticCull` | `renderer.submit` |
|:---|:---|:---|:---|:---|:---|
| Before (master 86443d1) | 9.24 | 5.42 | 2.16 | 0.31 | 2.54 |
| All changes | 7.71 | 4.25 | 1.13 | 0.20 | 2.19 |
| All + whole-object LOD | 7.68 | 4.24 | 1.09 | 0.21 | 2.22 |
| Back faces of closed meshes kept | 8.52 | 5.17 | 2.03 | 0.20 | 2.19 |
| Full thin-wall shadow lookup | 7.77 | 4.33 | 1.20 | 0.20 | 2.16 |
| Shadow casters not batched | 7.92 | 4.26 | 1.13 | 0.20 | 2.44 |
| No plants at all | 7.27 | 3.37 | 0.32 | 0.14 | 1.97 |

The plants went from about 2.05 to 0.88 ms of GPU and from 2.0 to 0.4 ms of frame. Culling closed back faces gives most of the GPU gain and batching most of the CPU gain. The game's trees are already low-poly (570 to 990 triangles), so whole-object LOD saves little there; it pays on denser meshes. With all changes, 0.08% of the pixels of a game frame differ from master by more than 8 of 255, none by more than 32; with whole-object LOD, 0.14%.

In an external city game (153,543 building instances plus 51,719 tree instances, 1080p, three interleaved runs): frame 7.13 to 7.41 ms → 6.76 to 6.85 ms, GPU frame 4.99 to 5.10 → 5.12 to 5.14 ms, `gpu.staticCull` 0.30 ms (0.81 ms before large groups were split), `gpu.scene.opaque.static` 2.32 to 2.39 → 2.16 to 2.18 ms. The gain is on the CPU.

Verification: `dub run --config=render-check -- --check=gpucull` (same image as the CPU path, and the same instances with `rangeLodParity`).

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

### Deformable meshes (`TexMesh.derive`)

Crash damage, destruction and digging change a mesh's vertices but not its triangles. `TexMesh.derive(gpu, source, verts)` makes a new mesh with the topology of `source` and its own vertex buffer. It is `nothrow @nogc` and safe to call inside the frame.

```d
auto body = TexMesh.fromData(gpu, restVerts, indices);    // shared rest mesh
// First hit on one car: give it its own deformable copy.
auto dented = TexMesh.derive(gpu, body, damagedVerts);   // uploads only the vertices
// Later hits: update in place.
dented.updateVertices(gpu, damagedVerts);
```

- **What crosses to the GPU:** only `verts`. The index, shadow index and color buffers are shared by reference count (`retainBuffer` / `releaseBuffer` in `engine.gpu.buffer`): no copy, no queue submit, no extra VRAM.
- **Inherited:** `closed`, the LOD chain and errors, the index format and the vertex stride. `localBounds` and `localSphere` are recomputed from `verts`, because a dent can move the surface outside the old box. If the new vertices open the surface, set `closed = false` on the result.
- **Ownership:** each mesh still calls its own `destroy()`, in any order. Meshes that share buffers release them instead of destroying them; the memory is freed with the last one. Copies of copies work the same way.
- **Colors:** `setVertexColors` on a mesh whose colors are shared gives that mesh its own color buffer, so the other mesh keeps its colors. Index buffers never change after upload, so sharing them is always safe.
- **Limits:** `verts` must have the source's vertex type and count (asserted). `updateVertices` does not update `closed` or the bounds.

Why sharing and not a GPU copy: copying the buffers costs one queue submit per call. With 15 dense meshes derived before a frame with shadows, that frame's `renderer.submit.finish` took about 2 ms instead of 0.15 ms (every time after earlier mesh churn, 1 run in 8 from a cold start). A deferred, batched copy would also fail validation if the source were destroyed before the flush.

Verification: `dub run --config=render-check -- --check=derive`. A derived mesh draws pixel-identical to a fresh upload of the same vertices. Recoloring the copy leaves the source's colors. A copy of a copy still draws after its source and the copy it came from are destroyed. `dub run --config=closed-mesh-bench --compiler=ldc2 --build=release` times `isClosedMesh` against the sort-based reference:

| Triangles | Sort-based (ms) | Linear (ms) |
|---:|---:|---:|
| 4,096 | 0.77 | 0.09 |
| 16,384 | 3.13 | 0.36 |
| 65,536 | 13.30 | 1.55 |
| 262,144 | 57.72 | 6.96 |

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

### Multi-node glTF / GLB assets (`engine.graphics.model`)

- `parseGltfDocument` reads `.gltf` and `.glb` (binary chunk), `data:` base64 buffers, and images from a URI, a `bufferView` or a data URI. `parseGltfScene` returns every mesh, primitive, material and the node tree **without baking node transforms**. The legacy `parseGltfMesh` / `loadGltfMesh` / `loadGltfPbr` keep their first-primitive, baked-transform behavior.
- `GltfAsset` (move-only, shared): one `TexMesh` per primitive, materials (plus a trailing default, carrying `doubleSided` from glTF and lookup by name via `findMaterial` / `materialName`), textures, a parents-first `GltfNode` table (≤ `MAX_MODEL_NODES = 256`) and node names in a `StringTable`. Load with `loadGltfAsset(gpu, path, scene.materialLayout(), sampler, GltfLoadOptions)`.
- `ModelInstance` (POD, `isPod`): a 256-bit hidden-node mask (hiding a node hides its subtree), up to 8 `MaterialHandle` overrides per sub-mesh and 8 local transform overrides.
- `MaterialPool` (`engine.graphics.material_pool`): fixed-capacity generational pool; `add` moves a `Material` in and returns a `MaterialHandle`, `get` returns null for stale handles (the asset material is used instead).
- `drawModel(scene, asset, inst, world, pool)` computes node worlds on the stack and submits each visible sub-mesh through `drawMatrix` (culling + auto LOD apply).
- `detachSubMesh(asset, inst, "door_fl", world)` hides the node in the instance and returns a `DetachedPart` (world matrix, sub-mesh range, local bounds) to spawn an independent rigid body; draw it with `drawSubMesh`.
- For GPU-skinned characters (`SkinnedCharacterAsset`, `loadGltfSkinnedCharacter`, `drawSkinnedCharacter`, `Scene3DTextured.drawSkinned`), see [animation-guide.md §7](animation-guide.md#7-gpu-skinning).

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

### Runtime HDR IBL (`engine.gpu.ibl_dynamic`)

- `DynamicIbl.create(gpu, scene.iblLayout())` renders the sky into a 64² `rgba16Float` environment cube with a compute shader (`ibl_sky_cs.wgsl`). It then convolves irradiance (16²) and 5 GGX specular mips.
- Work is amortized: `request(params)` starts a cycle when the sky changed visibly (`SkyIblParams.differsFrom`), and `update()` runs at most one step per frame. The cubes are double-buffered and the bind group swaps only when a cycle completes.
- `bakeNow` is for start-up. The BRDF LUT is baked into the binary (`assets/shaders/common/brdf_lut_128.bin`); after changing the integrator in `ibl.d`, rebake it with `dub test --config=library --d-version=BakeBrdfLut`.
- Call `scene.setEnvironmentBindGroup(ibl.bindGroup())` every frame.
- The CPU-prefiltered `IblEnvironment` paths remain `rgba8Unorm`.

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

### Material decals (`engine.graphics.decals`)

Decals are part of the surface they sit on. They are culled into the light clusters and change the
surface description **before it is lit**, so there is one lighting path: probes, screen-space
reflections, shadows, ambient occlusion, rain, water caustics and fog treat the decal like the rest of
the surface.

- `DecalSystem.create(capacity)` is a POD ring buffer:
  - `spawn(pos, normal, size, depth, rotation, layer, DecalStyle)` overwrites the oldest decal when full;
  - `spawnAligned(pos, normal, forward, size, depth, layer, style)` sets the decal's local +Y (the texture's top)
    along `forward` on the surface, in place of a rotation;
  - `update(dt)` handles `lifetime` and `fadeOut`; `kill(slot)` removes one.
- `DecalRenderer.create(gpu, scene, albedoLayers, normalLayers, size, capacity, srgbAlbedo, ormLayers)`,
  then `attach(scene)`. `ormLayers` (optional) hold occlusion, roughness and metalness per texel. The normal
  layers' alpha holds an optional height field (see [Parallax](#parallax)).
- Per frame, before `scene.end`: `decals.update(dt); dr.update(decals, camera)`.
- `spawn` places a **world decal**: right for marks on the environment (skid, mud, oil). A world decal
  paints whatever is inside its box, including a car or character passing through it.
- A newer decal covers an older one, in any view. A decal fades by the box edges (`DecalStyle.edgeFade`) and by
  angle (`DecalStyle.angleFade`, against the surface's vertex normal), which prevents stretching on steep faces.
- `proceduralDecalLayers(size, albedo, normal)` gives four demo layers: skid, crack, mud and arrow (with heights).
- `decalNormalFromHeight(height, size, strength, rgba)` turns a `size²` height field into a decal normal map.
  Row 0 is the top of the texture, which the decal maps to its local +Y; the normal leans away from the
  higher side (X right, Y up). Alpha holds the height remapped to 0..1 over the layer's range (1 = highest).
- `openworld-bench --decals=500` and `outdoor --decals=N` exercise the system; `render-check --check=decals`
  checks it (`--bench` times it).

#### `DecalStyle`

| Field | Default | Effect |
|:--|:--|:--|
| `tint`, `opacity` | white, 1 | Color and coverage multipliers. |
| `angleFade` | 0.35 | Cosine below which faces fade out. |
| `normalStrength`, `normalBlend` | 1, 0 | Decal normal strength; 1 = replace the surface detail instead of adding. |
| `roughness`, `metallic` | 0.8, 0 | Material where the decal is opaque (multiply the ORM layer's G and B). |
| `wetness` | 1 | Response to rain (0 = ignores it). |
| `lifetime`, `fadeOut` | 0, 2 | Seconds before fading (0 = permanent) and fade duration. |
| `coatRemoval`, `transmissionBlock` | 1, 1 | Share of the clear coat removed and of the transmission blocked. |
| `channels` | all | Paints surfaces whose `decalChannels` share a bit. |
| `uvScale`, `uvOffset` | (1, 1), (0, 0) | `uv = base * uvScale + uvOffset`; the texture repeats. |
| `edgeFade` | (0.08, 0.08) | Fade width towards the box sides along X and Y (local units); 0 = hard edge. |
| `depthScale` | 0 | Parallax depth, in the units of `size` (0 = off). |
| `cutout` | 0 | Alpha at which the surface is discarded (holes; 0 = off). |
| `group` | 0 | World decal group (quota). |

#### Groups (quotas)

`DecalSystem.create([1536, 512])` splits the world decals into rings of their own, chosen by `DecalStyle.group`
(out of range = the last group, at most `MAX_DECAL_GROUPS` = 8). A full group overwrites its own oldest decal and
never another group's, so driving through mud does not erase bullet holes.

- `groupLiveCount(g)`, `clearGroup(g)`; `create(capacity)` is one group.
- Records still go out in spawn order across groups (a newer decal covers an older one); `gather` merges the rings
  in O(decals × groups).
- One camera shows at most `MAX_VISIBLE_DECALS` (2048) world decals, the newest. Keep the total capacity at or
  under it and no group ever loses a decal to that limit.

#### UV transform and edges

- `DecalStyle.uvScale` / `uvOffset` map the decal to `uv = base * uvScale + uvOffset` (`base` runs 0..1, u along
  the decal's X, v against its Y). The decal sampler repeats, so a pattern continues across decals that meet edge
  to edge.
- `DecalStyle.edgeFade` is the width of the fade towards the box sides; 0 gives a hard edge where decals meet.
  Textures that do not tile should keep alpha at 0 on their border: the fade hides the opposite border that the
  repeating sampler blends in.

#### Trails

`DecalTrail` lays a continuous mark along a path (tire trail, drag mark, paint line) out of world decals:

```d
DecalTrail trail;               // POD: one per wheel, in game state
trail.width = 0.25f;            // across the path
trail.tileLength = 0.6f;        // path length one copy of the texture covers
trail.minSegment = 0.3f;        // spawn a segment once the point moved this far
trail.layer = TREAD;
trail.style.group = 0;          // e.g. the tire quota
// every frame while the wheel skids:
trail.add(decals, contact, groundNormal);
// when it stops skidding:
trail.end();
```

- The texture runs along the path, `v = -distance / tileLength` (it repeats), with its top towards the direction of
  travel; `u` runs across `width`. Make the texture tile along V.
- Segments meet on the bisector of each joint: every box extends `width / 2` past its ends and the shader clips it by
  the miter lines, so a curve has no gap outside and no double cover inside. The previous segment's end joint is
  set when the next segment arrives (only if the ring has not reused its slot).
- A turn sharper than `maxTurn` (at most 90°) between two segments, or `end()`, starts a new trail with square ends.
- Around a curve the texture shifts slightly across a joint, by `width · tan(turn / 2) / tileLength` at the edges:
  keep segments short where the path bends.

#### Parallax

`DecalStyle.depthScale` gives a decal depth: craters, dents and ruts shift with the view angle instead of
looking painted on. Parallax occlusion mapping marches the view ray through the height field held in the
**alpha of the normal map** (1 = surface, 0 = `depthScale` deep), then shades albedo, normal and ORM at the
point it hits.

- `depthScale` is in the units of `size`: mesh space for `spawnOn`, world units for `spawn` and `spawnOnWorld`.
  0 (default) = off. Use `decalNormalFromHeight` to write the height in alpha.
- World and object decals alike: the ray uses the decal's texture frame on the surface, from screen derivatives.
- 6 steps head-on to 16 at grazing angles, plus a secant refinement. At grazing angles the shift is capped at
  about 6 × `depthScale`. No self-shadowing, and the silhouette stays flat.
- It fades out as a texel gets smaller than ~4 pixels, so distant decals pay nothing beyond one branch.
- Shader variant: `DecalRenderer.create` compiles parallax in only when a normal layer has an alpha below 255
  (`DECAL_PARALLAX` override). With height fields present, decals that do not use parallax cost ~5% more in the
  worst case (128 decals stacked on every pixel).

#### Cutout holes

`DecalStyle.cutout` (0 = off) opens the surface where the decal's alpha (texture × tint × opacity × fades) reaches
it: the fragment is discarded and what lies behind shows through. A bullet hole texture with an opaque core and a
softer rim, with `cutout = 0.9f`, makes a hole in glass or sheet metal and keeps its soot ring.

- It works on every surface that receives decals except the terrain, which ignores it.
- The discard runs with the dissolve at the end of the shader: no early-depth loss, and the depth-equal redraw after
  the GTAO prepass stays consistent.
- Limits: shadow maps do not see the hole (light does not pass through it); the edge is binary (aliased up close);
  only the face the decal projects onto opens, the back face of a thin panel fades out by angle.
- A fading decal (`lifetime`) shrinks its hole as its opacity drops below the threshold.
- WGSL: `DecalSurface` has a last field `cut` (pass 0.0); custom hook shaders that build one must add it.

#### GPU record and cost

- One record (`DecalInstanceGpu`, WGSL `DecalData`) is 240 bytes. `model[3].w` holds the bounding radius, next to
  the centre, so the cluster cull's sphere test reads one cache line per decal. `params2.w` / `params5.x` hold the
  parallax depth in UV units, `params5.y` the cutout threshold, `params5.zw` the edge fades, `params6` the trail
  clip `(yStart, kStart, yEnd, kEnd)`.
- `render-check --check=decals --bench` (RX 6600, 640×480, `gpu.scene.opaque`):

| Case | Before decals v2 | Now |
|:--|:--|:--|
| 2048 decals (`burnout`), cluster cull | 0.306 ms | 0.174 ms |
| 2048 decals (`burnout`), opaque pass | 0.221 ms | 0.235 ms |
| 128 decals stacked on every pixel | 0.575 ms (0.605 with height fields) | 0.691 ms (height fields) |
| 128 stacked, parallax on every decal | — | 1.37 ms |

#### Object decals

Marks that belong to an object (bullet holes, scrapes, blood) are bound to a **target** and live in the
mesh-local space of the instances drawn with it (the bind pose of a skinned mesh). They follow rigid motion,
moving pieces, animation and ragdolls with no per-frame update, and never paint a neighbour.

- Storage: `DecalSystem.create(capacity, objectCapacity, maxTargets)` and the same two counts as the last
  arguments of `DecalRenderer.create`. The object decals are a second ring: the oldest is overwritten when full.
- Targets: `createTargets(n)` returns the first of `n` consecutive ids (null when none are free);
  `releaseTargets(first, n)` frees them and removes their decals.
- One target per mesh space:
  - a rigid mesh: its own target;
  - a skinned character: one target for all its sub-meshes (they share the bind pose);
  - a multi-node model: one per node, `ModelInstance.decalTargets = createTargets(asset.nodes.length)`
    (node `i` uses `id + i`), so a door or hood can move on its own.
- Draw with the target: `DecalReceiver(target, channels)` as the last argument of `drawMatrix`, `drawSkinned`,
  `drawSkinnedCharacter` and `drawSubMesh`, `ModelInstance.decalTargets` for `drawModel`, or
  `StaticInstanceDesc.decals`. Every instance drawn with a target shows its decals.
- Spawn:
  - `spawnOn(target, pos, normal, size, depth, rotation, layer, style)` takes target-space values;
  - `spawnOnWorld(target, targetWorld, ...)` takes a world hit, where `targetWorld` maps the target's mesh
    space to the world at the time of the hit: the instance's model matrix, or `model * palette[joint]` of the
    bone that was hit for a skinned mesh.
- A target keeps its newest `perTargetLimit` decals (default 64): spawning past it removes the target's oldest.
- `clearTarget(t)` / `clearTargets(first, n)` remove everything at once (repair, respawn, a window that shatters
  when it is its own target). `killObject(slot)` removes one. `update(dt)` ages them like world decals.
- They pass the same channel test as world decals, and composite over them: per pixel, the target's decals
  (newest first), then the world decals of the cluster.
- Cost: nothing for an instance without a target. With one, a pixel tests every decal of the target (up to
  `perTargetLimit`); no cluster work. The records and ranges are uploaded only when a decal changes (a spawn,
  a removal, a fade).
- Known limits:
  - morph target deltas are not applied to the decal space;
  - `displace` surface shaders place the decal on the undisplaced surface;
  - scene files, asset files and the editor inspector store neither `MaterialParams.decalChannels` nor a
    receiver: set them from code.
- Sizing: one target of `perTargetLimit` decals costs `perTargetLimit × 240` bytes of GPU records at most; the
  ranges are 8 bytes per target. `objectCapacity` bounds the total.

**Design notes.** Why the engine works this way, and what was rejected:

- Receiving decals is a property of the drawn object, not of its material (the Unity HDRP decal layers and
  Unreal "Receives Decals" model): NPCs share materials, and one material can be on a static and on a physics
  prop. A glTF import option for the channels would have had the material's granularity.
- Marks that belong to an object must live in its mesh space. World decals moved every frame by the game
  slide on skinned limbs, paint a neighbour inside the box, and cost a matrix rebuild and a re-cull per frame.
- Rejected:
  - a world decal attached to a bone and followed by the engine (still slides near joints and leaks);
  - mesh decals that clip triangles at spawn (CPU mesh data, a draw per target, and a layer on top of the
    surface again instead of part of its material response);
  - texture-space damage masks (unique UVs and memory per object; no instancing);
  - packing the receiver into the free `w` lanes of the instance matrix (skinned instances have none: they
    hold the palette offset and the culling sphere). The wider stride measured no GPU cost.
- The normal frame of every decal comes from screen derivatives, so world and object decals share one path.
**Who receives decals:** every lit surface that writes depth: dynamic, static, GPU-culled and skinned
meshes, surface shaders, terrain, SSR materials and glass (each pane). Unlit materials get the decal
color. Not painted: blended materials without depth write (puddle films, particles, sprites), water,
and custom hook pipelines.

**What a decal changes** (`DecalStyle`, over the share of the pixel it covers):

| Field | Effect |
|:---|:---|
| `tint`, `opacity` | Base color and coverage (with the albedo layer's alpha) |
| `roughness`, `metallic` | Replace the surface's; with an ORM array they multiply its G and B |
| ORM red | Darkens the surface's ambient occlusion |
| `normalStrength` | Strength of the decal normal map, oriented along the texture's X and Y as they lie on the surface (from screen derivatives, for world and object decals alike) |
| `normalBlend` | 0 adds the decal normal over the surface detail, 1 replaces that detail |
| `coatRemoval` (default 1) | Removes the clear coat: scratches and mud lose the glossy layer of paint |
| `transmissionBlock` (default 1) | Makes glass opaque (holes, paint); 0 leaves it see-through, tinted by the decal |
| `wetness` | Scales the surface's response to rain (0 = stays dry) |

**Channels:** a decal paints a surface when `DecalStyle.channels` shares a bit with the surface's mask:
`MaterialParams.decalChannels` ANDed with the instance's `DecalReceiver.channels`, or
`TerrainRenderSettings.decalChannels` for terrain. Everything defaults to all channels. Example: skid marks
on channel 1, cars and characters drawn with `DecalReceiver.channels = 2`, so tires never paint them, while
bullet holes (all channels) hit everything. A mask of 0 receives nothing.

- Receiving is a property of the drawn object: NPCs that share a material, or one material on a static
  and on a physics prop, take different masks on the instance. Keep the material mask for surfaces that
  must never receive decals.
- Where the instance mask is set: the last argument of `drawMatrix` (after `lod`), `drawSkinned`,
  `drawSkinnedCharacter` and `drawSubMesh`; `ModelInstance.decalChannels` for `drawModel`;
  `StaticInstanceDesc.decals` for a `StaticInstanceBuffer`.

**Limits and cost:**

- One camera shows up to 2048 decals (`MAX_VISIBLE_DECALS`, the newest) and one cluster up to 256 (the
  newest). Far clusters are large, so thousands of overlapping marks reach that limit first.
- The cost of a pixel grows with the decals in its cluster, and stops once newer decals cover it.
- While a decal set is attached, receivers use a pipeline variant (constant `DECALS`), compiled on first
  use: attach at load time. Without an attached set no pipeline reads decals.
- Measured at 1080p on an RX 6600 (`render-check --check=decals --bench --size=1920x1080`, whole GPU
  frame, against the screen-space pass it replaced): decals attached with none visible +0.01 ms; 320 marks
  on a street -0.01 ms; 2048 overlapping skid marks +0.31 ms; 128 decals stacked over the whole screen
  5.0 instead of 14.3 ms.
- A custom pipeline that binds `scene.frameGroup()` can receive decals: include `common/decals.wgsl`,
  call `applyDecals` before lighting and set the pipeline constant `DECALS = 1`.

### Scene draw order

The scene renders in this order:
1. shadows (cascades, local lights and hooks);
2. opaque batches, static buffers and opaque hooks (terrain);
3. post-opaque hooks (`addPostOpaqueHook`, for custom screen-space passes);
4. sky;
5. transparent hooks (`addTransparentHook`: refractive surfaces such as water,
   which need the sky in their opaque snapshot);
6. alpha-blended batches, then additive batches.

## Water (`engine.water`)

Water is being moved from the water demo into the engine
([plan-water-engine-port.md](plan-water-engine-port.md)). Usage and the
current API are in [water-guide.md](water-guide.md).

- **Wave model:** `engine.water.waves` (`WaveSet`, `sampleWaves`,
  `waveHeightAt`) on the CPU.
- **Shared water data (frame binding 10):** `GpuWaterData` holds up to
  `MAX_WATER_BODIES` (4) bodies. Each body has XZ bounds, a water level and
  its own wave set. `Scene3DTextured.setWaterData` uploads it; scenes without
  water keep zero bodies. `common/waves.wgsl` declares the binding and the
  shader-side wave functions (`waterBodyAt`, `waterWaveY`, `waterSurfaceY`,
  `waterEnvelope`, `waterPhaseWarp`, `waterChannelScale`), which match the D
  evaluators. Wave animation uses the frame time (`Scene3DTextured.setTime`).
- **PBR wetline:** materials with `MaterialFlags.waterWetCaustics` get
  wave-contact wet marks only inside a body whose wetline is enabled. Waves,
  time, contact chop and the recent peak scale come from the shared data.
  Outside every body the material is shaded normally. Wet, mossy and
  submerged stone presets: `engine.graphics.material_presets`
  ([water-guide.md](water-guide.md#wet-material-presets-enginegraphicsmaterial_presets)).
- **Sky reflection:** the water surface reflects and fogs toward the engine sky
  (`frameSky`, `common/sky_frame.wgsl`); enable it with
  `scene.setSkyEnabled(true)`. The old demo sky dome is gone.
- **Surface rendering:** `WaterRenderer` (`engine.water.renderer`) draws up to
  4 `WaterBody` values in a transparent hook after the sky (one opaque
  snapshot shared by all bodies), steps a 256² compute wave/foam simulation
  per body and handles up to 16 obstacles per body. The surface shader takes
  per-body uniforms (center, size, level, style, optics), so it no longer
  assumes water at the origin or at Y = 0.
- **Caustics:** `common/caustics.wgsl` (`waterCausticsAt`) adds animated sun
  caustics to every fragment below the level of a body with
  `causticsStrength > 0`. `textured3d_pbr.wgsl` and `common/simple_pbr.wgsl`
  (terrain) call it in their directional-light term, scaled by the
  sun shadow. Rivers scroll the pattern with the current and fade it outside
  the channel. Submerged props reach the water surface already lit through
  the opaque snapshot; the surface shader does not add caustics itself.

## SceneGraph

Transform hierarchy for composite objects (solar systems, body + limbs, cockpit camera, etc.).

- **Nodes** are indices (`uint`) into parallel arrays — `parent[]`, `local[]`, `world[]`
- **Single pass** propagates `world = parent.world × local` in topological order
- **No pointers** — zero GC pressure, cache-friendly, strictly `@nogc` compatible
- Useful with `Scene3DTextured.drawMatrix(mesh, world, material)`

## Camera Controllers

`engine/scene/controllers.d` provides three ready-to-use controllers:

| Controller | Input | Typical Use |
|:---|:---|:---|
| `OrbitCamera` | mouse drag + scroll | editor, model viewer, RTS |
| `FlyCamera` | WASD + mouse look | debug, showcase, editor viewport |
| `FirstPersonCamera` | WASD + mouse look + optional gravity | FPS gameplay |

All controllers update the internal `Camera` via `lookAt` — they are controllers, not cameras themselves.

`OrbitCamera` options: `minDistance` / `maxDistance`, `minPitch` / `maxPitch` (keep the view above ground or water), `wheelZoomSpeed` (0 = wheel ignored) and `dragToRotate` (rotate only while a mouse button is held, for windowed apps without a captured mouse).

## Audio

`engine/audio/engine.d` provides a simple API built on SDL3 audio streams:

- **`AudioEngine.create()`** — initializes the SDL3 audio subsystem
- **`AudioClip.loadWav(path)`** — decodes a WAV file into memory (PCM)
- **`engine.play(clip)`** — plays the clip non-blockingly; multiple instances overlap cleanly

Audio is designed for gameplay systems — it runs outside the graphics frame loop and does not require `@nogc`.

## DevTools

Debugging tools and editor components in `engine/devtools/`:

- **`Gizmos`** — immediate-mode 3D primitives (lines, XYZ axes, grid, bounding box). Uses `lineList` topology with depth overlay so lines remain visible over the scene. `begin/end` per frame, zero allocations on hot paths.
- **`DebugOverlay`** — structured FPS counter and arbitrary labels rendered via `TextRenderer`. Ideal for camera positions, frame counters, and runtime state flags.

## Library Structure

```
libs/
└── libwgpu_native.a    # WGPU-native (Vulkan backend on Linux)
```

Installation:

```bash
curl -sL https://github.com/gfx-rs/wgpu-native/releases/latest/download/wgpu-linux-x86_64-release.zip \
  -o /tmp/wgpu.zip
unzip -o /tmp/wgpu.zip -d /tmp/wgpu
cp /tmp/wgpu/lib/libwgpu_native.a libs/
```

## Build

```bash
# Clear screen demo
dub build --config=demo

# 3D benchmark (1000 cubes + FPS)
dub build --config=benchmark
dub run --config=benchmark

# Crystal Collector (gameplay)
dub run --config=game

# Solar system (scene graph + textures + PCF shadows)
dub run --config=showcase

# OpenPBR Surface v1.1 validation (6×5 spheres + layer maps + transmission + SSS/thin-walled + probes/SSR + IBL + glTF cube)
dub run --config=pbr

# OpenPBR Ocean & River water showcase (Gerstner waves + wet rocks + Fresnel blend)
dub run --config=water -- --river

# Outdoor (OW-3): 3 km terrain, CSM, fog, sky, day/night + rain, dynamic IBL, 500 decals
dub run --config=outdoor -- --headless-frames=600 --assert-no-gc

# Open-world bench: 12k static props over 3 km², 200 multi-node vehicles, LOD + culling stats
dub run --config=openworld-bench
dub run --config=openworld-bench -- --headless-frames=600 --assert-no-gc
# Extra flags: --debug-cascades --fog --tod=H (sky + day/night + dynamic IBL) --rain
#              --wetness=X --no-env-fog --decals=N --screenshot=PATH --props=N --no-cull
#              --no-vsync --gpu-profile (uncapped; prints the GPU pass timings)

# Visual editor (gizmos + debug overlay + shadows + docking)
dub run --config=editor

# Optimized release builds
dub build --config=demo --build=release
dub build --config=benchmark --build=release
```

## Render Checks

`dub run --config=render-check` draws small scenes, reads the frames back and asserts on the pixels (needs a window and a GPU; exit code
0 = all passed).

| Option | |
|:---|:---|
| `--check=<name>` | one check: `unlit`, `srgb`, `aa`, `mask`, `gpucull`, `passinputs`, `ao`, `specaa`, `vcolor`, `volumetric`, `exposure`, `particles`, `bc`, `thin`, `stars`, `antitile`, `shadowbatch`, `backfaces`, `derive`, `thinwall`, `objectlod`, `decals`, `pipelinewarmup` |
| `--dump=DIR` | also write the frames as PNG |
| `--bench --size=1920x1080` | profiler zones of each feature (build with LDC release) |

## Antialiasing and Sharpening

`PostSettings.aaMode` selects the filter applied to the tone-mapped image. Every mode is a single-frame
filter: nothing accumulates between frames. Pipelines and targets are created on first use.

| `AaMode` | Filter | Cost at 1920x1080 (RX 6600) |
|---|---|---|
| `legacy` (default) | `fxaa` when `PostSettings.fxaa` is on, otherwise `off` | — |
| `off` | None: tone map writes the display target | 0 |
| `fxaa` | Original short-blur FXAA | 0.05 ms |
| `fxaaQuality` | FXAA with edge-end search (12 steps each way). `fxaaSubpix` (0..1) sets the smoothing of thin features, `fxaaEdgeThreshold` the minimum relative contrast | 0.09 ms |
| `smaa` | SMAA 1x, preset high: pattern-based, diagonals and corners. `smaaThreshold` (0.05 to 0.15) | 0.10 ms |
| `cmaa2` | CMAA2, preset high (compute): changes the fewest pixels. `cmaa2Threshold` (0.05 to 0.15) | 0.06 ms + 0.03 copy |

`PostSettings.sharpness` (0..1) runs contrast adaptive sharpening (`post_cas.wgsl`) after any mode, including
`off`; 0 skips the pass and 0.05 ms. Profiler zones: `gpu.post.fxaa`, `gpu.post.fxaaQuality`,
`gpu.post.sharpen` (CPU: `post.*`). In the `render-check` scene the edge error is 0.31 px without AA, 0.10 px
with `fxaa`, 0.05 px with `fxaaQuality`, 0.06 px with `smaa` and 0.08 px with `cmaa2`. Error against exact coverage over nine
edge angles (RMS): 0.39, 0.24, 0.19, 0.14 and 0.17. Texture contrast kept (14.5 without AA): 13.1, 13.8, 14.1 and 14.2.

`smaa` and `cmaa2` blend in approximately linear light. Their cost grows with the number of edges; the numbers above are
for a simple scene. CMAA2 keeps about 14 MB of buffers at 1080p, created on first use, and its LDR target is writable by
compute. Zones: `gpu.post.smaa` (`edges`, `weights`, `blend`), `gpu.post.cmaa2` (`edges`, `shapes`, `apply`, `copy`).
Licenses: [third-party-licenses.md](third-party-licenses.md).

### Specular antialiasing

Post filters cannot fix sparkling highlights: those come from shading. Two opt-in sources:

- **Normal maps:** `GltfImportOptions.specularAa` (or `specularAaTexture` in `engine.graphics.specular_aa`) adds the normal
  variation lost in each mip to the roughness of that mip, at load time. No runtime cost; one metallic-roughness texture
  per normal-mapped material. In `render-check` a bumpy plane 16 pixels wide has the brightness of the same plane up close
  within 15% (plain mips: off by 211%, too bright in the mirror direction and too dark elsewhere).
- **Geometry:** `MaterialFlags.geometricSpecularAa` raises the roughness where the vertex normal turns fast on screen.
  A shiny ball a few pixels wide sliding by fractions of a pixel: brightness deviation 2.55 → 0.05. Two derivatives per
  pixel. It slightly widens highlights on curved surfaces.

Verification: `dub run --config=render-check -- --check=aa` and `--check=specaa`.

## Post pass inputs (`PostPassDesc`)

`Renderer.addPostPass(PostPassDesc)` adds a fullscreen pass that can read the scene and write intermediate targets. The older `addPostPass(wgsl, uniformBytes, stage)` is unchanged.

```d
PostPassDesc fog;
fog.wgsl = fogWgsl;                 // fs_main; helpers below are in scope
fog.stage = PostStage.beforeTonemap;
fog.sceneInputs = true;
fog.output = "fog"; fog.scale = 2;  // half resolution, rgba16Float
app.renderer.addPostPass(fog);

PostPassDesc composite;
composite.wgsl = compositeWgsl;     // reads input0 and srcTex
composite.stage = PostStage.beforeTonemap;
composite.inputs[0] = "fog";
app.renderer.addPostPass(composite);
```

| Available with `sceneInputs` (`common/post_scene.wgsl`, `@group(1)`) | |
|:---|:---|
| `sceneCamera` | `view`, `proj`, `viewProj` and their inverses, `position` (w = `setTime` seconds), `planes` (near, far, z = 1 when a scene was drawn this frame), `viewport` |
| `sceneDepthTex`, `sceneDepth(uv)`, `sceneDepthAt(pixel)` | scene depth, 1 = nothing drawn |
| `sceneLinearDepth(depth)` | distance along the view axis |
| `sceneViewPosition(pixel)`, `sceneWorldPosition(pixel)` | position of a depth texel (`scenePixel(uv)`) |
| `sceneViewNormal(pixel)`, `sceneWorldNormal(pixel)` | normal rebuilt from depth: on each axis the neighbor closest in depth. Geometric only, flat per triangle, no normal maps |
| `input0` to `input3` | named targets, in the order of `inputs` |

- Passes of a stage run in insertion order. A pass with `output` does not touch the picture.
- `inputs` must be written by a pass added earlier; otherwise `addPostPass` returns 0. A disabled writer leaves its last content, and a removed one reads as black.
- Target formats: `r8Unorm`, `rg8Unorm`, `rgba8Unorm`, `r16Float`, `rg16Float`, `rgba16Float`. Up to 8 targets, created on first use and recreated on resize.
- The depth is the final scene depth: transparent surfaces that do not write depth are not in it. In `afterUi` it is still the 3D scene's.
- With several scenes in a frame, the camera is the last one ended. World positions lose precision far from the origin (32-bit matrices, 24-bit depth).
- Cost when unused: none. `gpu.post.customBeforeTonemap`, `gpu.post.customAfterTonemap` and `gpu.post.afterUi` time the passes.

Verification: `dub run --config=render-check -- --check=passinputs`.

## Ambient Occlusion (GTAO)

Off by default. Darkens only the ambient light (image-based diffuse, specular, coat and fuzz) of opaque surfaces, between the opaque and transparent passes. No depth prepass, no temporal data.

```d
app.renderer.ambientOcclusion().enabled = true;
app.renderer.ambientOcclusion().radius = 1.5f;        // world units
app.renderer.ambientOcclusion().intensity = 1.0f;     // exponent
app.renderer.ambientOcclusion().quality = AoQuality.medium;
app.renderer.ambientOcclusion().halfResolution = false;
```

- **Who takes part:** `BlendMode.opaque` and `alphaMask` materials with depth write (dynamic, static, GPU-culled, skinned, surface shaders) and terrain. The default `BlendMode.alpha` state takes part with `treatDefaultBlendAsOpaque` (it is then drawn without blending). Materials with `MaterialFlags.ssr` take part too (`AoSettings.ssrMaterials`, on by default): they are drawn once more before the occlusion, so they occlude and their color reaches the opaque snapshot that reflections and refraction read, then darkened again after their own pass. Sky, water hooks, particles, transmissive and unlit materials, and custom opaque hooks are never darkened. Decals are darkened with their surface. Everything that writes depth occludes.
- **How:** opaque pipelines write `1 - ambient share` to the scene alpha (pipeline constant `AMBIENT_ALPHA`, separate pipelines created on first use). Passes: linear depth and 5 mips, horizon search with a fixed 4x4 pattern, two depth-aware blur passes, composite. Alpha is 1 again afterwards.
- **Limits:** the share is one number per pixel (luminance), so with strongly tinted ambient light the hue of occluded areas is approximate. Normals come from depth. The search radius is capped at 160 pixels. Up to 4 scenes per frame (split screen).
- **Accuracy:** `slices` / `steps` override the preset. With 32 x 64 a wall matches the analytic value within 0.02. Presets sample sparsely and underestimate detail much smaller than the radius: with a wall of 1/10 of the radius, 6 pixels away, visibility is 0.87 (`medium`) and 0.82 (`ultra`) instead of 0.72. Pick a radius near the size of the detail that matters.
- **Cost** (RX 6600, 1920x1080, `gpu.gtao`): low 0.39 ms, medium 0.65, high 1.02, ultra 1.81; half resolution: 0.23, 0.29, 0.38, 0.57. CPU (`scene.gtao`) 0.01 ms. It also costs the extra alpha math in opaque shaders. SSR materials: the extra draw (`gpu.scene.opaque.ssrPrepass`) and a second composite (`gpu.gtao.recomposite`, 0.06 ms at 1600x900); a city street with a few dozen cars, 0.14 ms in all.

Verification: `dub run --config=render-check -- --check=ao`; `dub run --config=outdoor -- --ao`.

## Vertex Color

`TexMesh.setVertexColors(gpu, colors)` and `SkinnedMesh.setVertexColors` attach one linear RGBA8 color per vertex
(call again to replace them). The color multiplies base color and opacity on dynamic, static (CPU and GPU culled),
tangent, skinned and surface-shader draws. `GltfImportOptions.vertexColors` imports `COLOR_0` (glTF stores it linear)
in `loadGltfPbr`, `loadGltfAsset` and `loadGltfSkinnedCharacter`; `.meta` optimization and LODs keep the colors.

- **Cost:** 4 bytes per vertex in a separate stream (vertex buffer slot 2, location 12), only for meshes that have
  colors. Other meshes keep their vertex size, shader and pipeline. The `//#VC` lines of `textured3d_pbr.wgsl` make the
  variant, compiled the first time a colored mesh is drawn with a given shader and render state (one-time hitch:
  draw it once while loading). 400 spheres of 3,200 triangles at 1080p (RX 6600): opaque pass 0.429 → 0.443 ms.
- **Surface shaders:** `SurfaceIn.vertexColor` (white without colors). `base.baseColor` already includes it.
- **Alpha:** drives blending and the color pass of `alphaMask`. Shadow masks read only the texture alpha.
- **Static buffers:** attach colors before `StaticInstanceBuffer.build` when `gpuCull` is on (the pool copies them).
- 8 bits per channel: dark linear gradients may band; bake them in the texture if it shows.

Verification: `dub run --config=render-check -- --check=vcolor`.

## Volumetric Light

`Renderer.volumetrics()` returns the `VolumetricSettings` (off by default): single scattering of the sun (with its shadow
map) and of the clustered point and spot lights (with theirs) in a medium with constant or height-based density.

```d
auto v = &app.renderer.volumetrics();
v.enabled = true;
v.density = 0.02f;        // extinction per world unit at baseHeight
v.heightFalloff = 0.05f;  // 0 = uniform
v.anisotropy = 0.6f;      // > 0: brighter toward the light
v.maxDistance = 100;
v.quality = VolumetricQuality.medium;
v.quarterResolution = false;
```

`albedo`, `intensity`, `sunScale`, `localScale` and `ambient` tune the result; `steps` overrides the preset.
`attenuate` also darkens what is behind by the transmittance; it is off by default because the analytic fog usually does it.

The march runs in the opaque depth buffer at half or quarter resolution after the opaque, sky, SSR and water draws, with a
fixed 4x4 spatial jitter cancelled by a depth-aware blur and a depth-aware upsample. Nothing accumulates between frames.

| 1920x1080, RX 6600 | low (12 steps) | medium (20) | high (32) | ultra (64) |
|---|---|---|---|---|
| Sun, half resolution | 0.54 ms | 0.68 ms | 0.86 ms | 1.36 ms |
| Sun, quarter | 0.30 ms | 0.35 ms | 0.40 ms | 0.54 ms |
| Sun + 64 lights, half | 0.84 ms | 1.16 ms | 1.63 ms | 2.86 ms |
| Sun + 64 lights, quarter | 0.39 ms | 0.49 ms | 0.63 ms | 0.99 ms |

CPU cost 0.006 ms. Zones: `scene.volumetric`, `gpu.volumetric` (`march`, `blur`, `composite`).

Limits: transparent and additive draws come after it, so they neither receive nor occlude the effect (analytic fog still
applies to them). Beams narrower than one step need more steps or a smaller `maxDistance`; quarter resolution
softens small cones. Beyond the shadow range the sun counts as unshadowed. Up to four scenes per frame (split screen).
The outdoor demo has `--volumetric`. Verification: `dub run --config=render-check -- --check=volumetric` (open air within 1%
of the exact integral, shadows in the air, silhouettes within 1/255).

## Auto Exposure and Color Table

Both are off by default and add a tone map variant that is only compiled when one is in use.

```d
auto post = &app.renderer.postSettings();
post.autoExposure.enabled = true;
post.autoExposure.minExposure = 0.1f;   // limits of the multiplier
post.autoExposure.maxExposure = 4;
post.autoExposure.lowPercentile = 0.1f; // share of dark / bright pixels left out
post.autoExposure.highPercentile = 0.9f;
post.autoExposure.adaptToBright = 3;    // 1/s
post.autoExposure.adaptToDark = 1;
post.exposure = 1;                      // compensation, multiplies the result
app.renderer.resetAutoExposure();       // camera cut: no adaptation in the next frame

string error;
auto lut = loadCubeLut("assets/grade.cube", error);
if (lut.valid) app.renderer.setColorLut(lut);
post.lutStrength = 1;
app.renderer.clearColorLut();
```

**Auto exposure** builds a 256-bin log-luminance histogram of the HDR image in compute (one pixel of every 4x4), averages
the bins between the percentiles and moves the exposure toward `key / average` (in log2). Only that value survives the
frame, in a GPU buffer; there is no readback. `key` (0.18) is the value the average is brought to and `minEv` / `maxEv` (-12 to 8) the range of the histogram. With
the defaults a city capture came out noticeably darker than with fixed exposure: tune `key`, the limits or `post.exposure`.
The time step is measured; `fixedDt` sets it for reproducible runs.
It meters before bloom and after the `beforeTonemap` passes. `bloomThreshold` stays in scene units, unaffected by
the exposure.

**Color table**: `.cube` 3D tables (2 to 64 entries per side, `DOMAIN_MIN` / `DOMAIN_MAX`), trilinear, stored as
`rgba16Float`. It is applied last in the tone map pass, on the display-encoded color (after `tonemapMode`,
`contrast`, `saturation` and `outputTransfer`), before antialiasing. 1D tables are rejected.

Cost at 1920x1080 on an RX 6600: auto exposure 0.11 ms GPU and 0.01 ms CPU (uniform image, the worst case), table about
0.01 ms. Zones: `post.autoExposure`, `gpu.post.autoExposure`.
Verification: `dub run --config=render-check -- --check=exposure`.

## Soft, Lit and Animated Particles

Three independent `MaterialFlags`, all off by default, for `ParticleSystem` and any other alpha or additive instance:

```d
MaterialParams p;
p.flags = MaterialFlags.litParticle | MaterialFlags.soft | MaterialFlags.flipbook;
p.softDistance = 0.8f;    // world units
p.lightWrap = 0.5f;       // 0 = Lambert, 1 = half Lambert
p.flipbookGrid = [8, 8];  // columns, rows
p.flipbookBlend = 1;      // cross-fade frames (0 = hard steps)
auto smoke = Material.create(gpu, scene.materialLayout(), sampler, atlas, p, null, null, null, null);
smoke.renderState = RenderState(BlendMode.alpha, false, true);

ParticleDesc d;
d.flipbookFrames = 64;    // once over the lifetime; flipbookFps > 0 loops
```

- **`soft`** fades the opacity where the surface comes within `softDistance` in front of the scene. The scene copies its depth
  (water included) only when a soft batch is drawn. Batches of `Scene3DTextured.draw*` only: static buffers are not faded.
- **`litParticle`** shades with wrapped diffuse from the sun, the clustered point and spot lights and the ambient, on the normal
  of a ball (or the `normal` map). Shadows use one filtered comparison per light. No specular.
- **`flipbook`** reads albedo, normal and emissive from an atlas, row by row, first frame at the top left. The frame number is the
  instance `custom.w` (fractional = cross-fade), filled in by `ParticleSystem`; that channel is then not the rain shelter. Samples
  stay inside the frame. `ParticleEmitter` has `flipbookFrames`, `flipbookFps` and `flipbookRandomStart`; `ParticleDesc.flipbookStart` sets the first frame of one particle. Particles with a
  flipbook draw the top of the frame up; plain quads keep V = 1 at their top.

Alpha particles of one batch are drawn back to front (as before).

Cost at 1920x1080 on an RX 6600, 2000 large particles (about 8 full-screen layers): unlit 0.91 ms, soft 1.26 ms + 0.055 ms for
the depth copy, lit by the sun with shadows 1.98 ms, lit by the sun and 16 overlapping point lights 5.1 ms. Lit particles
cost per covered pixel and light: prefer few, small or low-alpha sprites. The depth copy allocates the opaque snapshot
(color pyramid and depth) on first use. Verification: `dub run --config=render-check -- --check=particles`.

## Block-Compressed Textures (BC7, BC5)

KTX2 files with BC7 (color, data, alpha) and BC5 (normal maps) take a quarter of the memory of RGBA8 and need no decoding at
load. Write them with the conversion tool (pure D encoder, every core):

```bash
dub build --config=texc --compiler=ldc2 --build=release
./dawnforge-texc encode wall.png wall.ktx2 --srgb            # color, mips averaged in linear light
./dawnforge-texc encode leaf.png leaf.ktx2 --srgb --alpha-cutoff=0.5   # coverage-preserving mips
./dawnforge-texc encode wall_n.png wall_n.ktx2 --normal      # BC5
./dawnforge-texc gltf car.glb --specular-aa --zstd=3         # every image of a model
./dawnforge-texc info wall.ktx2
./dawnforge-texc verify wall.ktx2 wall.png                   # PSNR
```

```d
auto t = Texture.fromKtx2Bytes(gpu, bytes);      // the file says whether it is sRGB
TextureDesc d = TextureDesc.mippedSrgb();
d.compressed = true;                             // use wall.ktx2 beside wall.png when it exists
auto wall = Texture.fromImageFile(gpu, "wall.png", d);
GltfImportOptions opts;
opts.compressedTextures = true;                  // the files written by `texc gltf`
```

- `gltf` writes `<image>.ktx2` beside each image, `<model>.image<N>.ktx2` for embedded ones and, with `--specular-aa`,
  `<model>.material<N>.specaa.ktx2` (read when `GltfImportOptions.specularAa` is on). Images used both as color and as data are
  skipped. `--linear-color` averages color mips without sRGB, for projects that leave `srgbColor` off. The combined
  layer maps (clearcoat, transmission, sheen...) are still built from the source images.
- `fromImageFile` and glTF keep their own choice of sRGB or linear; the file only supplies the blocks and the mips.
- **BC5 normals** have no blue channel: `Material.create` sets `MaterialFlags.normalXy` and the shader rebuilds Z. Materials
  without it compile the previous shader. Read `normalMap` of a BC5 material in a surface shader as X and Y only. Not for decals, terrain arrays or the coat normal.
- **Fallback:** without the `textureCompressionBC` feature (some web and mobile GPUs), or when the size is not a multiple of 4
  (a WebGPU rule), the levels are decoded to RGBA8 on the CPU with a warning. BC5 decodes to a normal RGBA8 normal map.
- `--zstd=N` (0 off, 1 to 9) shrinks the file; `--quality=fast|normal|high` trades encoding time, `--format=auto|bc7|bc5|rgba8` forces the codec and `--no-mips` writes only the base level (1024x1024 with mips: 0.14, 0.29 and
  0.54 s here). Only 2D textures; KTX2 features such as BasisU, arrays and cube maps are refused.
- Exported bundles and `.pak` files carry `.ktx2` like any other asset (the loader reads through the asset layer; a complete export with
  `.ktx2` files was not run). The source image is not read when its `.ktx2` loads.

Measured on an RX 6600, 2048x2048 color map with mips, LDC release: PNG 117.3 ms and 21.33 MiB on the GPU; KTX2 2.4 ms and
5.33 MiB (5.33 MiB file); KTX2 with zstd 46.6 ms and 5.33 MiB (3.30 MiB file); decoding to RGBA8 on the CPU 91.3 ms. The BC7 decoder
is bit-identical to the GPU in every mode; BC5 differs by up to 3.41 codes on random blocks (RX 6600), checked against a limit of 4.
The files were not checked with an external KTX2 validator. Code API: `engine.assets.ktx2` (`readKtx2`, `writeKtx2`) and `engine.assets.bc`
(`encodeBcLevel`, `decodeBc7Block`, `decodeBc5Block`). Verification: `dub run --config=render-check -- --check=bc`.

## Thin Geometry

Wires, railings and antennas thinner than a pixel break into dots. `MaterialFlags.thin` keeps them at least `thinPixels` wide on
screen: vertices move out along their normals and the coverage drops by the same factor, so distant wires fade instead of
flickering.

```d
MaterialParams p;
p.flags = MaterialFlags.thin;
p.thinRadius = 0.012f; // radius of the tube in world units, after the instance scale
p.thinPixels = 1;      // smallest width (default 1)
auto wire = Material.create(gpu, scene.materialLayout(), sampler, white, p, null, null, null, null);
wire.renderState = RenderState(BlendMode.opaque, true); // dithered coverage, no sorting
```

- With `RenderState.depthWrite` (the default) the coverage is a fixed screen dither: opaque, unsorted, written to depth. FXAA or SMAA
  smooths the dots. Without `depthWrite` the coverage multiplies the opacity (blended, sorted like any alpha batch).
- Made for tubes with smooth normals. Boxes with split normals open at the corners by less than a pixel. Flat grids and
  fences are better as an alpha mask with `TextureDesc.alphaCoverage`.
- Works for `Scene3DTextured.draw*`, skinned meshes, static buffers (CPU and GPU culling) and surface shaders. Shadow maps draw the
  original geometry (the optional expansion in shadow passes is not implemented). Bounds are not widened: an object can be culled when only its extra half pixel is on screen.
- Without an antialiasing filter the light of a wire at exactly 45 degrees varies by up to 41% with its sub-pixel position (one or two
  pixels per step of the lattice); at the other angles measured it stays within 6% (dither) and 2% (alpha).
- Materials without the flag compile the previous shader. Geometry wider than `thinPixels` renders exactly as before.

Cost at 1920x1080 on an RX 6600: 4000 screen-wide wires 0.1 pixels wide, 0.27 ms plain and 0.74 ms thin (ten times more pixels are
drawn). Verification: `dub run --config=render-check -- --check=thin`.
