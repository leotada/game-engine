# Plan: Decals v2 — Parallax, Group Quotas, Continuous Trails, Cutout Holes

Follow-up to the material decals of OW-3 ([plan-ow3-outdoor-rendering.md](plan-ow3-outdoor-rendering.md)) and the
object decals. User docs: [graphics.md § Material decals](graphics.md#material-decals-enginegraphicsdecals).

> **Status: Done (2026-11-30).** Branch `feat/decals-v2`. Commits: normal Y fix `2b0dac6`, 240-byte record
> `455c9e3`, parallax `47ba41d`, groups `3c86839`, UV transform `1fd14f8`, trails `3edff89`, cutout `2918dd1`.
>
> Deviations (details under each step):
> - The bounding radius moved to `model[3].w`: the cluster cull is 43% faster than with the old 192-byte record.
> - Parallax is a shader variant (`DECAL_PARALLAX`), compiled in only when a normal layer has a height field.
> - `params6` holds both trail ends; the cutout threshold is `params5.y`.
> - Cumulative decal shading cost of the new features (all off): `burnout` (2048 decals) 0.221 → 0.235 ms,
>   128-decal full-screen stack 0.605 → 0.691 ms (parallax variant), on an RX 6600 at 640×480.

## Context

The game Viatura VI (a consumer of this engine) reported the limits that remain in `engine.graphics.decals` after it
moved its marks to alpha, normal and ORM arrays, channels and object decals. Every feature below stays generic.

| # | Request | Decision |
|:--|:--|:--|
| 1 | Parallax: decals look flat at grazing angles (craters, dents, ruts) | Accepted: parallax occlusion mapping, height in the normal map alpha |
| 2 | Priority between world decals: tire trails overwrite bullet holes (one ring) | Accepted as **groups** (one ring per group, fixed quotas); per-decal priority rejected |
| 3 | Continuous trails: the tread restarts at every segment, curves form corners | Accepted: per-decal UV transform + `DecalTrail` with mitered joints; a true polyline ribbon rejected |
| 4 | See-through holes | Accepted, last: alpha-threshold cutout that discards the surface |
| 5 | Suspected bug: `proceduralDecalLayers` writes the normal map with Y flipped | Confirmed by reading the code; fix with a unit test |

### Rejected alternatives

- **Per-decal priority**: spawning into a full pool becomes an O(n) search for the oldest lowest-priority decal, and
  eviction is hard to predict (many shots could erase every trail). Groups keep spawn O(1) and give each kind a
  guaranteed share.
- **Polyline ribbon decal**: the mapping from a bent strip to texture space is not affine; it needs a per-pixel search
  for the nearest segment. Mitered box segments keep the existing affine box model.
- **Compacting the record to 192 bytes**: dropping `model` (the cluster cull reads it) or packing into halves makes the
  code fragile for ~96 KB saved at 2048 decals.
- **A second (repeat) sampler or `fract()` wrapping**: a new frame binding in every pipeline, or a visible seam at the
  wrap line in low mips. Switching the one decal sampler to `repeat` is invisible on existing decals because the box
  edge fade (0.42–0.5) already zeroes alpha where the opposite border would bleed in.
- **Height in the ORM alpha or a separate height array**: ORM is optional (a 1×1 white slice without it), and a separate
  array costs a binding and memory. The normal map is mandatory and already RGBA8.

## Verified bug (item 5)

The shader samples `uv = (local.x + 0.5, 0.5 - local.y)`: texture row 0 is local +Y. `decalSurfaceFrame` applies the
tangent-space `y` along local +Y. A normal tilts away from the higher side, so `n.y ∝ -dh/dlocalY = h[row+1] - h[row-1]`.
`decals.d` computes `(hd - hu) = h[row-1] - h[row+1]`: the sign is wrong. X (`hl - hr`) is right.

## GPU record layout (192 → 240 bytes)

```wgsl
struct DecalData {
    model: mat4x4<f32>,  // affine; model[3].w = bounding radius (was params2.w)
    invModel: mat4x4<f32>,
    tint: vec4<f32>,
    params: vec4<f32>,   // layer, opacity, angle fade start, normal strength
    params2: vec4<f32>,  // roughness, metalness, wetness, parallax u (gates parallax)
    params3: vec3<f32>,  // coat removal, transmission blocking, normal blend
    channels: u32,
    uvXform: vec4<f32>,  // NEW: uv scale (xy), uv offset (zw)           default (1, 1, 0, 0)
    params5: vec4<f32>,  // NEW: parallax v, cutout threshold, edge fade x, y  default (0, 0, 0.08, 0.08)
    params6: vec4<f32>,  // NEW: trail clip: y start, slope start, y end, slope end
                         //      default (-0.5, 0, 0.5, 0)
};
```

Updated together: `DecalInstanceGpu`, `DECAL_RECORD_SIZE` (`engine/gpu/clustered.d`), `common/decals.wgsl`,
`clustered_cull_cs.wgsl`. With the defaults every existing decal renders identically.

## Steps (one commit each, tests green, docs in the same commit)

### C1 — `fix(decals)`: normal map Y sign

- Extract `decalNormalFromHeight(scope const float[] height, uint size, float strength, scope ubyte[] rgba)`, public: it
  writes the normal in RGB and the height (normalized to 0..1) in alpha, ready for C3. Games stop re-deriving it.
- `proceduralDecalLayers` uses it (fixes the sign).
- Unit test on a bowl (`h = r²`): above the centre (local +Y, smaller rows) the normal tilts towards −Y (green < 128);
  right of the centre it tilts towards −X.
- Visual check: `outdoor --screenshot` before/after on the crack and mud layers.

### C2 — `refactor(gpu)`: 240-byte decal record

- New fields at their defaults, no behaviour change. `render-check` decal checks unchanged.
- Measure `render-check` decal benchmark (`none`, `street (320)`, `burnout (2048)`, `stack of 128`) before and after.
- **Done (deviation):** growing the stride alone made the cluster cull 36% slower at 2048 decals (0.306 → 0.417 ms;
  256 bytes was worse, 0.56 ms): the sphere pretest read the centre (`model[3]`) and the radius (`params2.w`) from two
  cache lines. The radius moved to `model[3].w`; the cull now reads one line per decal: 0.174 ms (−43% vs 192 bytes),
  `gpu.frame` 0.946 → 0.787 ms. Benchmark images pixel-identical.

### C3 — `feat(decals)`: parallax occlusion mapping

- Height = normal map alpha: 1 = surface, 0 = deepest. A normal map without height (alpha 255) does not shift.
- `DecalStyle.depthScale` (units of the decal size space; 0 = off). At spawn it becomes
  `params5.xy = depthScale / size.xy` (UV units), where size and depth share one space (mesh space for `spawnOn`,
  world for `spawn` / `spawnOnWorld`).
- Shader (`accumulateDecal`): the world tangent frame from `decalSurfaceFrame` (moved before sampling) projects
  `V = frame.cameraPos - wP`; world and object decals share the path, no extra per-instance input (the world position
  is passed in). Linear search of 8–16 steps by view angle + one secant refinement, `textureSampleGrad` only (safe in
  non-uniform flow). `V.z` clamped to avoid huge offsets at grazing angles.
- Fade by texel footprint (`textureDimensions` × gradient length): parallax fades out by mip ~2–3, so it is "near the
  camera only" with no distance parameter.
- Off cost: one branch on `params5.xy`.
- Check that normal-map mip generation averages alpha linearly (`downsampleRgba8` with `normalMap`).
- `proceduralDecalLayers` heights in alpha; `outdoor --decals` gets a parallax style on the crack layer.
- `render-check`: the albedo shift of a parallax decal changes with the camera angle and is zero head-on.
- **Done (deviations):** the U depth lives in `params2.w` (freed by C2) and gates the branch; the V depth is
  `params5.x`, `params5.y` is unused. The branch alone (even stubbed out) cost ~5% of the opaque pass in the
  128-decal stack (0.576 → 0.607 ms): the albedo fetch waits on it. It is compiled in only when a normal layer
  has a height field (`DECAL_PARALLAX` override; `RenderState.decalParallax`; terrain variant bit 4); without one
  the stack is back to 0.573 ms. Measured: 13 px shift vs 14 px predicted (oblique), 0 head-on; 128 stacked
  parallax decals: 1.25 ms.

### C4 — `feat(decals)`: world decal groups (quotas)

- `DecalSystem.create(scope const uint[] groupCapacities, uint objectCapacity = 0, uint maxTargets = 0)`;
  `create(capacity, ...)` stays (one group). `MAX_DECAL_GROUPS = 8`.
- Each group is a contiguous range of `ring` with its own head and live count (POD array of `DecalGroup`).
  `DecalStyle.group` (default 0; out of range clamps to the last group, `assert` in debug).
- A 64-bit spawn sequence per decal; `gather` merges the group rings (each already in age order) k-way, so records
  still go out oldest first across groups (a newer decal covers an older one).
- `clearGroup(g)`, `liveCount(g)`; `kill(slot)` and `clear()` unchanged.
- Docs: with the sum of group capacities ≤ `MAX_VISIBLE_DECALS` (2048) no camera ever drops a decal.
- Unit tests: a full group never evicts another; merge order after wraparound; `kill` / `clearGroup` counts.
- **Done.** `DecalSystem.head` removed (per-group `groups[g].head`); one group keeps the old single-ring loop.

### C5 — `feat(decals)`: UV transform, per-axis edge fade, `spawnAligned`

- Shader: `uv = uvXform.zw + base * uvXform.xy`, gradients scaled by `uvXform.xy`; box edge fade widths from
  `params5.zw`.
- Decal sampler `TextureWrap.repeat`.
- `DecalStyle.uvScale`, `uvOffset`, `edgeFade` (`Vec2` each).
- `spawnAligned(pos, normal, forward, size, depth, layer, style)`: local +Y follows `forward` projected on the plane.
- `render-check`: a pattern spans two adjacent decals with matching offsets without a seam.
- **Done.** Two halves match one decal exactly (max diff 0). The repeat sampler changes the benchmark trails by
  at most 7/255 (the skid layer has alpha up to its V border). Cost: 128-decal stack 0.605 → 0.640 ms (edge fade
  ~0.015, UV transform ~0.02), burnout within noise.

### C6 — `feat(decals)`: `DecalTrail`

- POD helper: `start(sys, width, depth, tileLength, layer, style)`, `add(point, normal)`, `end()`.
- A segment starts when the contact moved `minSegment`; the V offset is the accumulated arc length / `tileLength`.
- Each box extends `halfWidth · tan(θ/2)` past its joints; the shader clips it by the joint bisectors
  (`params6`: kept where `-h + kStart·x ≤ y ≤ h + kEnd·x` in local units). The outer side of a curve has no gap,
  the inner side no double cover.
- The end joint of the previous segment is unknown until the next point: `add` rewrites that slot's miter in place
  when the slot still holds the same decal (sequence check). Edge fade 0 along the trail axis.
- `render-check`: a curved trail has no seam and no doubled tread at joints.
- **Done (deviations):** `params6` stores both ends, `(yStart, kStart, yEnd, kEnd)`, default `(-0.5, 0, 0.5, 0)`,
  so the cutout threshold moved to `params5.y`. Every box extends `width / 2` at both ends (miters up to 90°).
  Straight trail vs one decal: max diff 0; curved half-alpha trail: luma 161.0..161.8 (square joints: 120..220).
  Cost: 128-stack 0.640 → 0.676 ms (half the read of `params6`, half the test), burnout 0.230 ms.

### C7 — `feat(decals)`: cutout holes

- `DecalStyle.cutout`: threshold on the composited albedo alpha (0 = off). Where a cutout decal's alpha reaches it,
  the surface is discarded; the rim (lower alpha) still paints.
- `DecalSurface` gains `cut: f32` (last field). In `textured3d_pbr.wgsl` it feeds `dissolveKill`, whose `discard` already
  runs at the end in uniform flow: no early-z regression, and the `depthEqual` redraw after the GTAO prepass stays
  consistent (same shader). Terrain ignores it.
- Breaking: custom hook pipelines that construct `DecalSurface` must add the field (CHANGELOG).
- Known limits (documented): shadow maps do not see the hole; the back face of a thin panel is not cut (angle fade).
- `render-check`: the background colour shows through a cut plane; a non-cutout decal on the same plane does not.
- **Done.** Threshold in `params5.y` (already read for the edge fade): +2% in the 128-stack. A cutout decal stops
  the composite (covered). The dissolve no longer overwrites `dissolveKill`, it ORs into it. Checked on an opaque
  panel and on glass: core blueness 132 cut vs −6 painted, rim unchanged.

### C8 — Wrap-up

- `docs/graphics.md`, `docs/game-development-guide.md`, `CHANGELOG.md` final pass; this plan's status → Done with
  commits and deviations.
- Reply to the Viatura VI inbox (`default/leotada-viatura-vi`) with what was accepted and the commits.

## Verification for every GPU step

- `dub test --config=library`
- `dub run --config=render-check` (decal checks + decal GPU benchmark)
- `dub run --config=outdoor -- --headless-frames=600 --assert-no-gc`
- Zero WebGPU validation errors.
