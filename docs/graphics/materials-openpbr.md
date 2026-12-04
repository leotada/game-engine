# Materials (OpenPBR v1.1), Textures & Mesh Geometry

> Back to [Graphics Topic Map](../graphics.md) · [Documentation Index](../README.md)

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


## Textures and Materials

`engine/graphics/texture.d` encapsulates GPU RGBA8 texture creation, configurable samplers, and uncompressed TGA loading. It also provides procedural helpers (`checker`, `solid`) for testing.

`engine/graphics/material.d` creates a `@group(1)` bind group with the 240-byte OpenPBR Surface v1.1 `MaterialParams` UBO (Base, Specular/IOR/Anisotropy, Coat, Fuzz/Sheen, Thin-Film Iridescence, Emission, Geometry Opacity, Transmission/Volume/Dispersion, Subsurface/Thin-Walled Translucency, `flags`, surface options) + sampler + albedo, optional standard maps (`2..6`), surface params (`7`, a 64-byte slot of a buffer shared by up to 256 materials, uploaded once per frame), and optional `MaterialLayerMaps` (`8..12`). Missing maps use default 1×1 textures (`MaterialDefaults`).

### Supported Image Formats

| Format | Module | Notes |
|:---|:---|:---|
| TGA (uncompressed) | `engine.graphics.texture` | 24/32-bpp, minimal loader |
| BMP (24/32-bpp, uncompressed) | `engine.assets.bmp` | Flips row order vertically |
| glTF 2.0 / GLB (mesh + OpenPBR) | `engine.assets.gltf`, `engine.graphics.model` | `loadGltfMesh` / `loadGltfPbr` (first primitive) and `loadGltfAsset` (all meshes, primitives, materials, node tree; `.glb`, `data:` buffers, embedded images) with `KHR_materials_{ior,specular,clearcoat,sheen,iridescence,emissive_strength,anisotropy,transmission,volume,dispersion,diffuse_transmission}` + layer texture maps |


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


### Multi-node glTF / GLB assets (`engine.graphics.model`)

- `parseGltfDocument` reads `.gltf` and `.glb` (binary chunk), `data:` base64 buffers, and images from a URI, a `bufferView` or a data URI. `parseGltfScene` returns every mesh, primitive, material and the node tree **without baking node transforms**. The legacy `parseGltfMesh` / `loadGltfMesh` / `loadGltfPbr` keep their first-primitive, baked-transform behavior.
- `GltfAsset` (move-only, shared): one `TexMesh` per primitive, materials (plus a trailing default, carrying `doubleSided` from glTF and lookup by name via `findMaterial` / `materialName`), textures, a parents-first `GltfNode` table (≤ `MAX_MODEL_NODES = 256`) and node names in a `StringTable`. Load with `loadGltfAsset(gpu, path, scene.materialLayout(), sampler, GltfLoadOptions)`.
- `ModelInstance` (POD, `isPod`): a 256-bit hidden-node mask (hiding a node hides its subtree), up to 8 `MaterialHandle` overrides per sub-mesh and 8 local transform overrides.
- `MaterialPool` (`engine.graphics.material_pool`): fixed-capacity generational pool; `add` moves a `Material` in and returns a `MaterialHandle`, `get` returns null for stale handles (the asset material is used instead).
- `drawModel(scene, asset, inst, world, pool)` computes node worlds on the stack and submits each visible sub-mesh through `drawMatrix` (culling + auto LOD apply).
- `detachSubMesh(asset, inst, "door_fl", world)` hides the node in the instance and returns a `DetachedPart` (world matrix, sub-mesh range, local bounds) to spawn an independent rigid body; draw it with `drawSubMesh`.
- For GPU-skinned characters (`SkinnedCharacterAsset`, `loadGltfSkinnedCharacter`, `drawSkinnedCharacter`, `Scene3DTextured.drawSkinned`), see [animation-guide.md §7](animation-guide.md#7-gpu-skinning).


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
