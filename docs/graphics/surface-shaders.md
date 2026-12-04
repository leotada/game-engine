# Custom Surface Shaders, Foliage & Particles

> Back to [Graphics Topic Map](../graphics.md) · [Documentation Index](../README.md)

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

