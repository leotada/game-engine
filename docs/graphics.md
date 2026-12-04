# Graphics & Rendering Reference

> Concise topic map. Deep-dive sections live under `docs/graphics/` (~2–6k tokens each) so you only read what your task needs.
> See also: [Documentation Index](README.md) · [Game Development Guide §3–4](game-development-guide.md)

| Topic | Read | Key Modules |
|:---|:---|:---|
| 3-layer GPU model, WGPU-native, SDL3, `Pipeline3D`, `PipelineText`, `SpriteRenderer`, WGSL shaders, build & render checks | [graphics/architecture.md](graphics/architecture.md) | `engine.gpu.*`, `engine.graphics.sprite`, `source/demo/render_checks/` |
| OpenPBR Surface v1.1 (`Pipeline3D Textured`), alpha mask, anti-tiling, textures, BC7/BC5, vertex colors, thin geometry, `TexMesh.derive`, glTF models | [graphics/materials-openpbr.md](graphics/materials-openpbr.md) | `engine.graphics.material*`, `texmesh`, `texture`, `model` |
| Custom surface shaders (`surface`, `displace`, `displaceEx`), foliage & displaced shadow batching, soft/lit/animated particles | [graphics/surface-shaders.md](graphics/surface-shaders.md) | `engine.gpu.shaders`, `engine.graphics.particles`, `surface_params` |
| `ShadowMap`, `FrameUniforms` (1024 B), Clustered Forward Lighting, Cascaded Shadow Maps (CSM), runtime HDR IBL, draw order | [graphics/shadows-and-lights.md](graphics/shadows-and-lights.md) | `engine.gpu.shadow`, `clustered`, `ibl_dynamic`, `engine.scene.cascades` |
| Antialiasing & sharpening (FXAA/SMAA/CMAA2/CAS), specular AA, `PostPassDesc`, GTAO, volumetric light, auto exposure & LUT | [graphics/post-processing.md](graphics/post-processing.md) | `engine.gpu.post*`, `gtao`, `volumetric`, `auto_exposure` |
| Zero-GC `Scene3DTextured`, dynamic culling & LOD, batch table, pipeline warmup, static instancing & GPU culling, `SpatialGrid`, fog, sky, weather | [graphics/open-world-and-outdoor.md](graphics/open-world-and-outdoor.md) | `engine.scene.textured.*`, `static_instances`, `pipeline_warmup`, `atmosphere`, `time_of_day`, `engine.gpu.sky` |
| Material & object decals: `DecalStyle`, group quotas, UV transform, trails, parallax, cutout holes | [graphics/decals.md](graphics/decals.md) | `engine.graphics.decals` |
