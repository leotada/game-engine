# Post-Processing, Antialiasing, GTAO, Volumetrics & Exposure

> Back to [Graphics Topic Map](../graphics.md) · [Documentation Index](../README.md)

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

