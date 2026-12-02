# Animation Guide

User-facing guide to `engine.animation`, a pure-D port of the [ozz-animation](https://github.com/guillaumeblanc/ozz-animation)
**runtime** (MIT, pinned at `744eb9d`, v0.17.0). Design and porting notes live in
[plan-ozz-animation-port.md](plan-ozz-animation-port.md).

Animation data is authored offline and converted to `.ozz` archives. glTF/GLB files are
converted by the engine's own importer (`engine.animation.offline`, a byte-exact port of
upstream's `gltf2ozz`); FBX still needs upstream's `fbx2ozz`.

## 1. Pipeline

```
 .ozz skeleton ──► Skeleton ─────────────────────────┐
 .ozz animation ─► Animation ─► SamplingJob ─┐        │
                                             ├► BlendingJob ─► LocalToModelJob ─► model matrices
 .ozz animation ─► Animation ─► SamplingJob ─┘                     │
                                                                    ├► IKTwoBoneJob / IKAimJob (corrections)
                                                                    └► SkinningJob (CPU) or palette (GPU)
```

| Stage | Module | Job | Notes |
|:---|:---|:---|:---|
| Load | `skeleton`, `clip`, `track` | `loadSkeleton`, `loadAnimation`, `loadTrack` | All archives are validated on load; a corrupt file returns `false`, never traps. |
| Sample | `sampling` | `SamplingJob` + `SamplingContext` | The context caches keyframe cursors per animation (`uid`); reuse one per playing clip. |
| Blend | `blending` | `BlendingJob` | Normal, partial (per-joint weights) and additive layers; rest-pose fallback. |
| Local to model | `local_to_model` | `LocalToModelJob` | `from` / `to` / `fromExcluded` for partial updates. |
| IK | `ik` | `IKTwoBoneJob`, `IKAimJob` | Produce joint-local corrections, applied with `applyCorrection`. |
| Root motion | `motion_blending`, `track_sampling` | `MotionBlendingJob`, `TrackSamplingJob` | Sample a motion track, blend deltas, apply to the entity transform. |
| Events | `track_triggering` | `TrackTriggeringJob` | Edge-detected events from float tracks between two ratios. |
| Skin | `skinning`, `gltf_skin` | `SkinningJob` | `model[remap[j]] * inverseBind[j]` palette; CPU skinning of positions/normals/tangents. |

Every `run()` is `@nogc nothrow` and allocation-free; buffers are owned by the caller.

## 2. Using the jobs directly

```d
import engine.animation;

auto ar = InputArchive(readBytes("pab/skeleton.ozz"));
Skeleton skeleton;  loadSkeleton(ar, skeleton);
// ... load `Animation anim` the same way ...

auto ctx   = SamplingContext(skeleton.numJoints);
auto local = new SoaTransform[skeleton.numSoaJoints];
auto model = new Float4x4[skeleton.numJoints];   // layout-identical to engine.math.Mat4

SamplingJob s;  s.animation = &anim; s.context = &ctx; s.ratio = t / anim.duration; s.output = local;
s.run();
LocalToModelJob l; l.skeleton = &skeleton; l.input = local; l.output = model;
l.run();
```

`asMat4(model)` (in `engine.animation.ecs`) views the result as `const(Mat4)[]` for GPU upload.

## 3. ECS integration (`engine.animation.ecs`)

Assets contain slices, so they are **not** components. They live in `AnimAssets` stores and
components reference them through generational handles:

```d
AnimAssets assets;  PosePool pool;
AnimWorld world;   // World!(AnimSkeleton, AnimPlayback, AnimBlend2, AnimAdditive, AnimLookAt, AnimTwoBoneIK)

auto sk   = loadSkeletonFile(assets.skeletons, "skeleton.ozz", err);
auto walk = loadAnimationFile(assets.animations, "walk.ozz", err);

auto e = world.spawn();
world.set(e, AnimSkeleton(sk, pool.acquire(numJoints)));   // PosePool allocates once, at spawn
world.set(e, AnimPlayback(walk, 0, 1, true));
```

Frame loop (all `@nogc`, zero GC allocations measured by `--assert-no-gc`):

```d
advancePlaybackSystem(world, assets, dt);
sampleSystem(world, assets, pool);
blendSystem(world, assets, pool);
localToModelSystem(world, assets, pool);
ikSystem(world, assets, pool);            // optional, entities with AnimTwoBoneIK
lookAtSystem(world, assets, pool);        // optional, entities with AnimLookAt
skinPaletteSystem(world, assets, pool);   // pool.get(slot).palette -> GPU
```

| Component | Purpose |
|:---|:---|
| `AnimSkeleton` | skeleton handle, pose slot, optional skin handle |
| `AnimPlayback` | one clip: `time`, `speed`, `loop` |
| `AnimBlend2` | two clips mixed by `weight` (idle/walk) |
| `AnimAdditive` | additive layer on top |
| `AnimTwoBoneIK` | arm/leg IK toward a model-space target |
| `AnimLookAt` | aim a joint at a model-space target |
| `AnimLayerOverride` | partial-body override clip blended over `AnimPlayback` using a `JointMaskHandle` |
| `BoneSocket` | attaches an entity's `Transform` to a skeleton joint on `targetEntity` in world space |
| `RagdollComponent` | bidirectional Box3D ragdoll state (`animated` / `ragdoll` / `blendingToAnim`) |

### Partial Bone Masks, Sockets & Ragdoll Bridge (`OW-5`)

- **Partial masks (`blending`, `ecs.assets`):** `buildSubtreeMask(skeleton, "Spine1", 1.0f, 0.0f)` builds a `SimdFloat4[]` mask for `AnimAssets.jointMasks`, usable on `AnimBlend2.maskA`/`maskB`, `AnimAdditive.mask`, or `AnimLayerOverride.mask`.
- **World-space sockets (`ecs.systems`):** Attach props/weapons to a character joint via `BoneSocket(targetEntity, jointIndex, localOffset, localRot, localScale)` and run `boneSocketSystem(world, pool)` after `localToModelSystem` / `ikSystem` / `lookAtSystem`.
- **Bidirectional ragdoll (`engine.animation.ragdoll`):** Define a `RagdollAsset` mapping joints to Box3D shapes/spherical joints, spawn kinematic bodies with `spawnRagdollBodies(...)`, switch to dynamic simulation via `activateRagdoll(...)` (inheriting linear/angular velocity), and blend back to a face-up/face-down get-up clip via `beginRagdollGetUp(...)`. Run `ragdollSystem(world, ragdollAssets, animAssets, pool, dt)` after `localToModelSystem` and before `skinPaletteSystem`.

Hot reload: `reloadAnimationFile` replaces an asset under the same handle; the new `uid` makes
sampling contexts rebuild themselves on the next run.
`.ozz` files are registered by `AssetDatabase` with importer `"ozz"`.

Skins: `loadGltfSkin(path, skeleton, binding, vertices, err)` reads the first skin of a glTF file
and matches joints to the skeleton **by node name**; an unmatched joint fails the load and names it.

Debug: `drawSkeleton(gizmos, skeleton, pose.model)` draws bones and joint axes through any sink
with `line(Vec3, Vec3, Color4)`, including `GizmoRenderer`.

## 4. Performance

`tools/ozz/bench.sh 1000 300 pab` builds the whole pipeline with LDC (`-O3 -release`) and prints
per-stage times; `dub run --config=anim -- --headless-frames=600 --assert-no-gc --characters=1000`
is the DMD functional run (also asserts zero GC allocations). The baseline is upstream C++ built
with `clang++ -O3 -msse4.1` (the plan's baseline) through `golden_gen ... --bench`: same machine,
single thread, 1000 characters, 2-clip blend, continuous playback. Microseconds per character,
median of three runs (about 5 percent run-to-run noise):

| Stage | pab (67 joints) D | clang | D/C++ | ruby (368 joints) D | clang | D/C++ |
|:---|---:|---:|---:|---:|---:|---:|
| sampling (2 clips) | 3.63 | 3.5-3.6 | ~1.02 | 10.2 | 11.1 | ~0.95 |
| blending (2 layers) | 0.97 | 0.88 | ~1.10 | 4.0 | 3.9 | ~1.03 |
| local to model | 0.97 | 0.88 | ~1.10 | 4.4 | 4.5-5.0 | ~0.95 |

Other workloads (`tools/ozz/bench_jobs.sh` vs `golden_gen --bench-jobs`, same data; 3 runs each):

| Workload | D | clang | D/C++ |
|:---|---:|---:|---:|
| random-seek sampling, pab/walk (us/char) | 2.7-2.9 | 3.0-3.4 | ~0.9 |
| 3 layers + 1 additive blend (us/char) | 0.60 | 0.62 | ~0.97 |
| skinning, 4 influences, pos + normals (us / 1000 vertices) | 11.0-11.9 | 12.2-12.5 | ~0.92 |

Plan targets (section 10) are **met** for every listed workload.

What made the difference (all measured):
1. Building vectors lane by lane through a union made every following 16-byte load miss store
   forwarding. The transpose and the matrix-product broadcasts use register shuffles (`SHUFPS`):
   local-to-model 10.4 -> 1.2 us/char.
2. `transpose16x16`, `toAos` and `fromAffine` were not inlined into the local-to-model loop (a call
   plus a `memcpy` of 64-byte matrices per joint); `pragma(inline, true)`: 1.2 -> 1.0.
3. On LDC, `rcpEst` / `rsqrtEst` were exact `1/sqrt` divisions; they now use `rcpps` / `rsqrtps`
   (`ldc.gccbuiltins_x86`) like upstream, which also makes LDC match the upstream goldens to 1e-5.
4. Narrow `@trusted` unchecked paths in the local-to-model loop and the four blend passes, justified
   by `validate()` (documented at each function): a few percent.

Full ECS pipeline, 1000 pab characters, LDC: ~6.5 ms per frame (sampling 3.6, blend 1.0, local to
model 1.0, look-at on 1/8 of characters, palette 0.7 us/char), zero GC allocations.

The `core.simd` backend (default on DMD x86_64 and LDC) is selected in `math/simd.d`;
`-version=EngineAnimScalarMath` forces the scalar reference backend. Both are checked against each
other by `math/simd_diff_tests.d`, and against upstream by `golden_tests.d`.

Perf notes (measured, kept in the code): building vectors lane-by-lane through a union made every
following 16-byte load miss store forwarding. The 4x4 transpose and the matrix-product broadcasts
therefore use register shuffles (`SHUFPS`), which made local-to-model ~8.7x faster.

**Compiler caveats.** DMD 2.1xx crashes (segfault) compiling `math/soa.d` with `-inline` when the
vector backend is active; DMD release builds of this module must not use `-inline` (or use
`-version=EngineAnimScalarMath`). Release builds should use LDC, per `AGENTS.md`. `dub
--compiler=ldc2` cannot link this repository because `libs/libsymgc` is built with DMD, hence the
standalone `tools/ozz/bench.sh`.

## 5. Conventions

- Matrices are column-major and `Float4x4` is layout-identical to `Mat4`.
- Rotations are quaternions `(x, y, z, w)`; IK corrections are joint-local, applied as
  `local.rotation * correction`.
- The runtime does not change handedness or units: they are whatever the source asset used.

### Importing glTF animations

The `.ozz` archives are a **cache** of their glTF: `<stem>.gltf` owns `<stem>_skeleton.ozz`,
one `<stem>_<clip>.ozz` per clip (and `<stem>_<clip>_motion_track.ozz` with motion) next to it.
The cache is stale when the skeleton archive is missing or older than the glTF, its `.meta` or its
`<stem>.bin` (`engine.animation.offline.ozz_cache`). It is refreshed:

- **Development builds** (`debug`, the default of `dub build` / `dub run`): `loadSkeletonFile` /
  `loadAnimationFile` regenerate a stale cache before reading it, so dropping a re-exported glTF
  into the folder is enough: the game never plays the old archives. A failed import (broken glTF)
  is the load error, instead of a silent fallback to the old cache. No editor needed.
- **Release export** (`dub run --config=export`): every stale cache under the assets (and
  `--pak-dir`) folders is regenerated before bundling; a failed import fails the export. Release
  builds only read `.ozz` (no import code is reached).
- **Editor**: `AssetDatabase.scanAssets` and the **Import animations** button (not yet on file
  change while the editor runs).

The settings live in the `.meta` sidecar under `settings.animation` (written with the defaults
when the asset database creates the `.meta`; without a `.meta` the defaults apply):

| Key | Default | Meaning |
|:---|:---|:---|
| `clip` | `"*"` | clips to import (`*` / `?` wildcards) |
| `samplingRate` | `0` (30 Hz) | sampling rate of `CUBICSPLINE` channels |
| `iframeInterval` | `10` | seconds between seek iframes, `0` for none |
| `optimize`, `tolerance`, `distance` | `true`, `0.001`, `0.1` | keyframe reduction: max error (m) measured at `distance` (m) from each joint |
| `overrides` | `[]` | per-joint `{name, tolerance, distance}`, first matching pattern wins |
| `additive`, `additiveReference` | `false`, `"animation"` | write delta clips for `BlendingJob` additive layers, against each track's first key or the skeleton rest pose (`"skeleton"`) |
| `motion.enable`, `motion.jointName` | `false`, `""` (joint 0) | extract root motion into `<stem>_<clip>_motion_track.ozz` (a float3 position track then a quaternion rotation track, for `MotionBlendingJob`) |
| `motion.position` / `motion.rotation` | `"xz"` / `"y"`, `"skeleton"`, bake, no loop | per component: `components`, `reference` (`absolute` / `skeleton` / `animation`), `bake` (remove the motion from the clip), `loop`, `optimize`, `tolerance` |

From code: `importGltfAnimations(path, AnimImportSettings.forStem(stem), outDir, message, written)`
(`engine.animation.offline`); from the shell: `dawnforge-animc --file=model.gltf` (§6).

## 6. Tools

| Tool | Purpose |
|:---|:---|
| `dub run --config=anim-viewer` | windowed viewer: skeleton gizmos, Left/Right blend walk/jog, Up/Down speed, G look-at, overlay line `anim: N chars, X ms` |
| `dub run --config=anim` / `anim-bench` | headless demo / benchmark (`--assert-no-gc`) |
| `tools/ozz/bench.sh` | LDC benchmark |
| `tools/ozz/golden/` | C++ golden generator (see its README) |
| `dub build --config=animc` | `dawnforge-animc --file=<gltf> [--out=<dir>] [--clip=] [--sampling-rate=] [--iframe-interval=] [--no-optimize] [--tolerance=] [--distance=] [--additive[=skeleton]] [--motion[=<joint>]] [--motion-position=xyz] [--motion-rotation=xyz] [--motion-reference=] [--motion-no-bake] [--motion-loop] [--upstream-names]`: native glTF → `.ozz` |
| Editor, Project panel | with a `.gltf`/`.glb` selected, **Import animations** re-runs the native importer with the `.meta` settings |

## 7. GPU skinning

### OpenPBR skinning in `Scene3DTextured` (recommended)

`Scene3DTextured.drawSkinned` renders skeletal meshes through the full **OpenPBR Surface v1.1** pipeline (`textured3d_pbr.wgsl` with `SKINNED` + `MESH_TANGENT`) and casts shadows into directional/CSM, point cubemap, and spot shadow maps (`shadow_depth.wgsl` with `SKINNED`):

- **Vertex format (`engine.graphics.types.SkinnedVertex`, 80 bytes):** `position` (`float[3]`), `normal` (`float[3]`), `uv` (`float[2]`), `tangent` (`float[4]`), `joints` (`uint[4]`), `weights` (`float[4]`). Upload via `SkinnedMesh.fromData(gpu, verts, indices)` (`engine.gpu.skinned`).
- **Instanced batching:** Draws sharing `(SkinnedMesh*, Material*)` batch into one draw call per color/shadow pass; per-character palettes (`asMat4(pose.palette)`) are concatenated into a single GPU storage buffer (`@group(3) @binding(0)` in PBR, `@group(1) @binding(0)` in shadow passes) with a 16-bit base offset packed per instance.
- **Pose-aware culling:** Pass `poseBoundingSphere(pose.model)` (`engine.animation.ecs.systems`) to `drawSkinned` so frustum, distance, and shadow-caster culling track the live pose (e.g. a fallen ragdoll or root-motion character) instead of bind-pose bounds.
- **Multi-mesh / multi-primitive glTF/GLB characters (`engine.graphics.skinned_model`):**
  ```d
  import engine.animation, engine.animation.ecs, engine.graphics.skinned_model;

  SkinnedCharacterAsset hero;
  string err;
  loadGltfSkinnedCharacter(app.gpu, "assets/models/officer.glb",
                           *animAssets.skeletons.get(sk),
                           scene.materialLayout(), sampler, hero, err);

  // Swap a material by glTF material name (e.g. uniform variant):
  Material*[8] overrides;
  setCharacterMaterialOverride(hero, "farda", altUniformMat, overrides[0 .. hero.subMeshes.length]);

  // Per frame (zero GC):
  immutable poseSphere = poseBoundingSphere(pose.model);
  drawSkinnedCharacter(scene, hero, charWorld, asMat4(pose.palette),
                       poseSphere, overrides[0 .. hero.subMeshes.length]);
  ```
  CPU-only loading (no GPU) uses `loadGltfSkinnedCharacterCpu` / `loadGltfSkinnedCharacterCpuFromBytes` (`engine.animation.gltf_skin`), which reads all meshes and primitives carrying `JOINTS_0`/`WEIGHTS_0`, material names and `doubleSided` flags, interleaved `byteStride` accessors, normalized weights, and auto-generates smooth tangents when `TANGENT` is absent.
- **Attaching rigid props / cameras to a joint:**
  - Direct matrix helper (`@nogc`): `Mat4 handWorld = jointWorldMatrix(pose, handJointIdx, charWorld, localGripOffset);`
  - Or ECS component: `BoneSocket(charEntity, handJointIdx, offset, rot, scale)` updated by `boneSocketSystem(world, pool)`.
- **Benchmark (`dub run --config=anim-viewer -- --pbr --crowd=40 --bench=120`, DMD debug):** 40 animated characters + ground plane, 3-cascade directional + point + spot shadows: `drawCalls=2`, `shadowDrawCalls=19`, `instancesVisible=41`, `avgFrameMs=8.037` (`avgAnimMs=6.760`), `gcDelta=0`.

### Legacy fallback (`SkinnedRenderer`)

`engine.gpu.skinned.SkinnedRenderer` (`assets/shaders/skinned.wgsl`) remains available as a lightweight single-directional-diffuse fallback (used by default `dub run --config=anim-viewer`). It accepts the same 80-byte `SkinnedVertex` and up to `maxJoints` (1024) palette entries via `updatePalette`. `buildBoneMesh` (`engine.animation.bone_mesh`) generates a tapered prism per bone for any skeleton.

## 8. Known gaps

- The GPU skinning path was verified on screen through the engine's own frame readback
  (`Renderer.requestCapture` / `readCapture`: the presented swapchain texture is copied to a mapped
  buffer, so nothing but the engine's own output is captured):
  `dub run --config=anim-viewer -- --capture=out.ppm [--capture-frame=N]`. The result,
  `docs/images/anim-viewer.png`, shows the WGSL-skinned prisms following the sampled pose, matching
  the skeleton gizmos drawn from the CPU-side model matrices; frames 30 and 90 differ as the walk
  cycle advances. `bone_mesh.d` additionally asserts on the CPU that each prism ring stays centred
  on its posed joint.
- Goldens cover sampling, blending, local-to-model, IK, tracks, triggering, motion blending and
  skinning. Not covered: track types other than float/float3, additive/partial blending paths, and
  the `SamplingJob` on animations other than pab/ruby.
- The offline pipeline covers glTF only; FBX sources still go through upstream's `fbx2ozz`.
  User-defined property tracks (`tracks.properties` in upstream configs) are not imported: glTF
  has none.
- Per-character jobs are independent but run serially; they are ready for
  [plan-parallel-ecs.md](plan-parallel-ecs.md).
