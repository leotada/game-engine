# Material & Object Decals

> Back to [Graphics Topic Map](../graphics.md) · [Documentation Index](../README.md)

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

