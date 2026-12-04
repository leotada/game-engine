/**
 * `SceneRenderer` — draws an editor/player `SceneWorld` through
 * `Scene3DTextured` (OpenPBR, shadows, culling, automatic LOD).
 *
 * Shared by the visual editor and the standalone player so both show the
 * same image:
 * - `Visual` primitives (cube / sphere / plane) use built-in `TexMesh`es with
 *   a white OpenPBR material; `MaterialOverride.baseColor` /
 *   `geometryOpacity` become the instance tint.
 * - `VisualKind.mesh` entities reference a `*.asset.json`; its glTF/GLB
 *   (`render.source`) is loaded once into a cached `GltfAsset` (all nodes,
 *   primitives and materials; `.meta` `settings.lod` builds LOD chains) and
 *   drawn with `drawModel`. Missing or broken assets fall back to a cube.
 * - `Transform` + `WaterSurface` entities become `WaterRenderer` bodies
 *   once `enableWater` was called (up to `MAX_WATER_BODIES`); the engine
 *   sky, which the water reflects, is drawn while any water exists.
 * - `Light` components are packed with `packLightsFromWorld` and rendered
 *   with shadows. A scene without lights gets a default sun so it is never
 *   black.
 *
 * Frame path: `render` allocates nothing once every referenced asset is
 * loaded. A newly referenced asset path is loaded on first sight (load-time
 * work; GC allowed) and remembered, including failures, so it is never
 * retried every frame.
 */
module engine.runtime.scene_renderer;

import std.math : PI;

import engine.assets.asset_file : AssetKind, loadAssetFile;
import engine.core.log;
import engine.core.strings : StringId;
import engine.gpu.ibl : IblEnvironment;
import engine.gpu.pipeline : BlendMode, RenderState;
import engine.graphics.arch_shape_spec : ArchShapeSpec, isProcShapeUri, parseArchShapeUri;
import engine.graphics.arch_shapes : buildArchShape;
import engine.graphics.material_params : MaterialParams;
import engine.runtime.components :
    Camera3D, MaterialOverride, MAX_REFLECTION_PROBES, ReflectionProbe,
    Visual, VisualKind, materialParamsFromOverride, worldMatrix, worldPosition;
import engine.runtime.lighting : applyCascadeSettings, SceneLightSettings, packLightsFromWorld;
import engine.gpu.context : GpuContext;
import engine.gpu.renderer : FrameContext;
import engine.gpu.shadow : directionalLightVP;
import engine.graphics.material : Material;
import engine.graphics.model : GltfAsset, GltfLoadOptions, ModelInstance, drawModel, loadGltfAsset;
import engine.graphics.texmesh : TexMesh;
import engine.graphics.texture : Sampler, SamplerDesc, Texture, TextureFilter, TextureWrap;
import engine.graphics.types : Color4;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.camera : Camera;
import engine.scene.graph : Transform;
import engine.scene.light : LightList, LightSet;
import engine.scene.scene3d_textured : Scene3DTextured;
import engine.ecs.store : EntityId, noEntity;
import engine.gpu.renderer : Renderer;
import engine.water.component : WaterSurface, toWaterBody;
import engine.water.gpu_data : MAX_WATER_BODIES;
import engine.water.renderer : WaterRenderer;
import core.time : MonoTime;

@safe:

/// Asset-table state for one interned `*.asset.json` path.
private enum int ASSET_UNKNOWN = 0;
private enum int ASSET_FAILED = -1;

/// True when `set` has no light at all (the renderer then adds a sun).
bool lightSetIsEmpty(ref const LightSet set) pure nothrow @nogc {
    return !set.dirEnabled && set.pointCount == 0 && set.spotCount == 0;
}

/// Default sun for scenes without lights, fitted to the shadow settings.
LightSet defaultSunLight(ref const SceneLightSettings settings) {
    LightSet set;
    set.dirEnabled = true;
    set.dir.direction = Vec3(0.4f, 1.0f, 0.3f).normalized();
    set.dir.color = Vec3(1.0f, 0.97f, 0.92f);
    set.dir.intensity = 2.5f;
    set.dir.castShadows = true;
    set.dir.viewProj = directionalLightVP(set.dir.direction, settings.dirShadowCenter, settings.dirShadowRadius);
    applyCascadeSettings(set.dir, settings);
    set.shadowBias = 0.0004f;
    return set;
}

/// Instance tint from an optional `MaterialOverride` (white when absent).
Color4 overrideTint(bool hasOverride, ref const MaterialOverride m) pure nothrow @nogc {
    if (!hasOverride) return Color4.white;
    return Color4(m.baseColor[0], m.baseColor[1], m.baseColor[2], m.geometryOpacity);
}

/// Renders a `SceneWorld`'s visuals and lights. Move-only; call `destroy()`.
struct SceneRenderer {
    Scene3DTextured scene;
    private Sampler sampler;
    private Texture white;
    private Material defaultMaterial;
    private TexMesh cube, sphere, plane;
    /// Cached GPU meshes for procedural `proc://` architectural primitives.
    private TexMesh*[] procMeshes;
    private int[] procSlot;
    /// Cached OpenPBR `Material`s for `MaterialOverride` components.
    private MaterialParams[] overrideKeys;
    private Material*[] overrideMats;
    /// Cached gradient IBL for `SceneLightSettings.hasLightingPreset`.
    private IblEnvironment presetIbl;
    private bool hasPresetIbl = false;
    private float[3] cachedZenith = [0.0f, 0.0f, 0.0f];
    private float[3] cachedHorizon = [0.0f, 0.0f, 0.0f];
    private float[3] cachedGround = [0.0f, 0.0f, 0.0f];
    /// Heap slots so the move-only assets never relocate.
    private GltfAsset*[] assets;
    /// `StringId.id` → `assets` index + 1, `ASSET_UNKNOWN` or `ASSET_FAILED`.
    private int[] assetSlot;
    /// Per `assets` index: `*.asset.json` path and, when dependency
    /// tracking is on, every file the slot was built from (normalized).
    private string[] slotPath;
    private string[][] slotDeps;
    private bool trackDeps;
    private ModelInstance defaultInstance;
    private bool ready;
    /// Water: one `WaterRenderer` body per `WaterSurface` entity.
    private WaterRenderer water;
    private bool waterReady;
    private EntityId[MAX_WATER_BODIES] waterEntity;
    private int[MAX_WATER_BODIES] waterId = -1;
    private MonoTime waterStart;
    private LightList packedLights;

    @disable this(this);

    static SceneRenderer create(ref GpuContext gpu) @trusted {
        SceneRenderer r;
        r.scene = Scene3DTextured.create(gpu);
        SamplerDesc sd;
        sd.filter = TextureFilter.linear;
        sd.wrap = TextureWrap.repeat;
        sd.maxAnisotropy = 8;
        r.sampler = Sampler.create(gpu, sd);
        r.white = Texture.solid(gpu, 255, 255, 255, 255);
        r.defaultMaterial = Material.create(gpu, r.scene.materialLayout(), r.sampler, r.white);
        r.cube = TexMesh.cube(gpu);
        r.sphere = TexMesh.sphere(gpu);
        r.plane = TexMesh.quad(gpu);
        r.ready = true;
        return r;
    }

    bool valid() const nothrow @nogc { return ready; }

    /// Number of `*.asset.json` models loaded so far.
    size_t loadedAssetCount() const nothrow @nogc { return assets.length; }

    /// True when `path` failed to import and fell back to a placeholder cube.
    bool isAssetFailed(StringId path) const nothrow @nogc {
        if (path.isNull || path.id >= assetSlot.length)
            return false;
        return assetSlot[path.id] == ASSET_FAILED;
    }

    /// Unload a cached `GltfAsset` slot by interned path `StringId.id` so streamed chunks
    /// can release GPU memory when unloaded. Returns true if an asset was destroyed.
    bool unloadAsset(uint stringId) @trusted {
        if (stringId >= assetSlot.length)
            return false;
        immutable slot = assetSlot[stringId];
        if (slot <= 0) {
            assetSlot[stringId] = ASSET_UNKNOWN;
            return false;
        }
        immutable idx = cast(size_t)(slot - 1);
        if (idx < assets.length && assets[idx] !is null) {
            assets[idx].destroy();
            assets[idx] = null;
            slotDeps[idx] = null;
        }
        assetSlot[stringId] = ASSET_UNKNOWN;
        return true;
    }

    /**
     * Record, for every loaded model, the files it was built from
     * (`*.asset.json`, glTF/GLB, `.meta`, external buffers and images) so
     * `reloadChangedFiles` can find the models an edit affects. Off by
     * default because it parses each glTF a second time at load; the editor
     * and dev players turn it on together with `AssetHotReloader`.
     */
    void enableDependencyTracking() @trusted {
        if (trackDeps) return;
        trackDeps = true;
        foreach (idx, a; assets)
            if (a !is null) slotDeps[idx] = assetDependencies(slotPath[idx]);
    }

    /// True once `enableDependencyTracking` was called.
    bool tracksDependencies() const nothrow @nogc { return trackDeps; }

    /// Files the loaded model behind `*.asset.json` `assetPath` depends on.
    const(string)[] dependenciesOf(scope const(char)[] assetPath) const {
        foreach (idx, p; slotPath)
            if (p == assetPath && assets[idx] !is null) return slotDeps[idx];
        return null;
    }

    /**
     * HR-1 hot-reload: re-import every loaded model that depends on one of
     * `changedPaths` and swap it in place. The swap is transactional: when
     * the new import fails, the previous GPU asset stays in use and the error
     * is logged. Models that previously failed to load are retried. Returns
     * the number of models swapped. Load-time work (allocates); call between
     * frames, never inside `render`.
     */
    uint reloadChangedFiles(ref GpuContext gpu, scope const(string)[] changedPaths) @trusted {
        import std.path : buildNormalizedPath;
        if (!ready || changedPaths.length == 0) return 0;
        bool[string] changed;
        foreach (p; changedPaths) changed[buildNormalizedPath(p)] = true;

        uint swapped;
        foreach (idx, a; assets) {
            if (a is null) continue;
            bool hit = (buildNormalizedPath(slotPath[idx]) in changed) !is null;
            foreach (d; slotDeps[idx]) if (!hit && (d in changed)) hit = true;
            if (!hit) continue;

            GltfAsset fresh;
            string[] deps;
            if (!importAsset(gpu, slotPath[idx], fresh, deps)) {
                warn("SceneRenderer: hot-reload kept the previous version of ", slotPath[idx]);
                continue;
            }
            import core.lifetime : move;
            assets[idx].destroy();
            move(fresh, *assets[idx]);
            slotDeps[idx] = deps;
            swapped++;
            info("SceneRenderer: hot-reloaded ", slotPath[idx]);
        }
        // Give failed imports another chance: the edit may have fixed them.
        foreach (id, s; assetSlot)
            if (s == ASSET_FAILED) assetSlot[id] = ASSET_UNKNOWN;
        return swapped;
    }

    /**
     * Load every mesh asset referenced by `world` that has not been seen yet.
     * Called by `render`; call it right after loading a scene to keep the
     * first frame from paying for the imports.
     */
    void syncAssets(W)(ref GpuContext gpu, ref W world) {
        if (!ready) return;
        foreach (e; world.query!(Transform, Visual)()) {
            if (!world.alive(e)) continue;
            immutable v = world.get!Visual(e);
            if (v.kind != VisualKind.mesh || v.assetPath.isNull) continue;
            immutable id = v.assetPath.id;
            immutable hasAsset = id < assetSlot.length && assetSlot[id] != ASSET_UNKNOWN;
            immutable hasProc = id < procSlot.length && procSlot[id] != ASSET_UNKNOWN;
            if (hasAsset || hasProc) continue;
            const rawPath = world.strings.get(v.assetPath);
            if (isProcShapeUri(rawPath)) {
                loadProcSlot(gpu, id, rawPath);
            } else {
                loadAssetSlot(gpu, id, rawPath);
            }
        }
        syncMaterials(gpu, world);
    }

    /// Synchronize OpenPBR `MaterialOverride` GPU materials upfront (before the `@nogc` frame loop).
    void syncMaterials(W)(ref GpuContext gpu, ref W world) @trusted {
        if (!ready) return;
        foreach (e; world.query!(Transform, Visual)()) {
            if (!world.alive(e) || !world.has!MaterialOverride(e)) continue;
            immutable mo = world.get!MaterialOverride(e);
            if (mo.active == 0) continue;
            immutable mp = materialParamsFromOverride(mo);
            findOrCreateOverrideMaterial(gpu, mp);
        }
    }

    /// Synchronize gradient IBL and sky state for `SceneLightSettings.activeLightingPreset`.
    void syncLighting(ref GpuContext gpu, ref const SceneLightSettings lightSettings) @trusted {
        if (!ready || !lightSettings.hasLightingPreset) return;
        immutable lp = lightSettings.activeLightingPreset;
        immutable changed = !hasPresetIbl
            || cachedZenith != lp.skyZenith
            || cachedHorizon != lp.skyHorizon
            || cachedGround != lp.skyGround;
        if (changed) {
            if (hasPresetIbl) {
                presetIbl.destroy();
                hasPresetIbl = false;
            }
            presetIbl = IblEnvironment.createGradient(
                gpu, scene.iblLayout(), lp.skyZenith, lp.skyHorizon, lp.skyGround);
            hasPresetIbl = true;
            cachedZenith = lp.skyZenith;
            cachedHorizon = lp.skyHorizon;
            cachedGround = lp.skyGround;
            scene.setEnvironment(presetIbl);
        }
        scene.setSkyEnabled(lp.enableSky);
        if (lp.enableSky) {
            if (lp.moonIntensity > 0.0f)
                scene.setSkySun(Vec3(0.0f, -0.5f, 0.0f), Vec3(0.0f, 0.0f, 0.0f));
            else
                scene.clearSkySun();
            scene.setSkyState(lp.moonDir, lp.moonIntensity, lp.starIntensity, lp.skyExposure);
        }
    }

    /**
     * Draw every visible entity of `world` from `camera` into `frame`, with
     * the world's lights (or a default sun) and shadows. `viewportHeight` is
     * the target height in pixels (LOD selection).
     */
    void render(W)(ref GpuContext gpu, ref W world, ref FrameContext frame, ref const Camera camera,
                   ref const SceneLightSettings lightSettings, float viewportHeight) {
        if (!ready || !frame.valid) return;
        syncAssets(gpu, world);
        if (lightSettings.hasLightingPreset && !hasPresetIbl)
            syncLighting(gpu, lightSettings);
        if (waterReady) syncWater(world, camera);

        packLightsFromWorld(world, lightSettings, packedLights);
        if (packedLights.empty()) {
            if (lightSettings.hasLightingPreset) {
                immutable lp = lightSettings.activeLightingPreset;
                packedLights.dirEnabled = lp.lights.dirEnabled;
                packedLights.dir = lp.lights.dir;
                packedLights.dir.viewProj = directionalLightVP(
                    packedLights.dir.direction, lightSettings.dirShadowCenter, lightSettings.dirShadowRadius);
                applyCascadeSettings(packedLights.dir, lightSettings);
                packedLights.shadowBias = lp.lights.shadowBias;
                foreach (i; 0 .. lp.lights.pointCount)
                    packedLights.addPoint(lp.lights.points[i]);
                foreach (i; 0 .. lp.lights.spotCount)
                    packedLights.addSpot(lp.lights.spots[i]);
            } else {
                auto sun = defaultSunLight(lightSettings);
                packedLights.dirEnabled = true;
                packedLights.dir = sun.dir;
                packedLights.shadowBias = sun.shadowBias;
            }
        }
        scene.setIblIntensity(lightSettings.iblIntensity);
        scene.setFog(lightSettings.fog);
        if (lightSettings.hasLightingPreset && lightSettings.activeLightingPreset.enableSky) {
            immutable lp = lightSettings.activeLightingPreset;
            scene.setSkyEnabled(true);
            if (lp.moonIntensity > 0.0f)
                scene.setSkySun(Vec3(0.0f, -0.5f, 0.0f), Vec3(0.0f, 0.0f, 0.0f));
            else
                scene.clearSkySun();
            scene.setSkyState(lp.moonDir, lp.moonIntensity, lp.starIntensity, lp.skyExposure);
        }
        static if (is(typeof(world.query!(Transform, ReflectionProbe)()))) {
            ReflectionProbe[MAX_REFLECTION_PROBES] probes;
            uint probeCount = 0;
            foreach (e; world.query!(Transform, ReflectionProbe)()) {
                if (!world.alive(e)) continue;
                auto pr = world.get!ReflectionProbe(e);
                immutable tr = world.get!Transform(e);
                pr.position = tr.position;
                probes[probeCount++] = pr;
                if (probeCount >= MAX_REFLECTION_PROBES) break;
            }
            scene.setReflectionProbes(probes[0 .. probeCount]);
        }
        if (viewportHeight >= 1) scene.setLodScreenHeight(viewportHeight);

        scene.begin(camera);
        foreach (e; world.query!(Transform, Visual)()) {
            if (!world.alive(e)) continue;
            immutable v = world.get!Visual(e);
            if (v.kind == VisualKind.none) continue;

            immutable bool hasOverride = world.has!MaterialOverride(e);
            MaterialOverride mo;
            if (hasOverride) mo = world.get!MaterialOverride(e);
            immutable bool useOverrideMat = hasOverride && mo.active != 0;
            Material* matPtr = &defaultMaterial;
            Color4 matTint = Color4.white;
            if (useOverrideMat) {
                immutable mp = materialParamsFromOverride(mo);
                immutable idx = findOverrideMaterialIndex(mp);
                if (idx >= 0) {
                    matPtr = overrideMats[idx];
                } else {
                    matTint = overrideTint(hasOverride, mo);
                }
            } else {
                matTint = overrideTint(hasOverride, mo);
            }
            immutable model = worldMatrix(world, e);

            final switch (v.kind) {
                case VisualKind.none:
                    break;
                case VisualKind.cube:
                    scene.drawMatrix(cube, *matPtr, model, matTint);
                    break;
                case VisualKind.sphere:
                    scene.drawMatrix(sphere, *matPtr, model, matTint);
                    break;
                case VisualKind.plane:
                    scene.drawMatrix(plane, *matPtr, model, matTint);
                    break;
                case VisualKind.mesh:
                    immutable pSlot = v.assetPath.isNull || v.assetPath.id >= procSlot.length
                        ? ASSET_UNKNOWN : procSlot[v.assetPath.id];
                    if (pSlot > 0) {
                        scene.drawMatrix(*procMeshes[pSlot - 1], *matPtr, model, matTint);
                        break;
                    }
                    immutable slot = v.assetPath.isNull || v.assetPath.id >= assetSlot.length
                        ? ASSET_UNKNOWN : assetSlot[v.assetPath.id];
                    if (slot > 0)
                        drawModel(scene, *assets[slot - 1], defaultInstance, model, overrideTint(hasOverride, mo));
                    else
                        scene.drawMatrix(cube, *matPtr, model, matTint);
                    break;
            }
        }
        scene.renderShadows(frame, packedLights);
        scene.end(frame);
    }

    /**
     * Draw `WaterSurface` entities from now on. Call once, after this
     * renderer and `renderer` reached their final addresses (the water draw
     * hook keeps pointers to both). Allocates GPU resources.
     */
    void enableWater(ref GpuContext gpu, ref Renderer renderer) @trusted {
        if (!ready || waterReady) return;
        water = WaterRenderer.create(gpu, scene);
        water.attach(scene, renderer);
        waterId[] = -1;
        waterStart = MonoTime.currTime;
        waterReady = true;
    }

    /// Adds, updates and removes water bodies to match the world's
    /// `WaterSurface` entities, then uploads the water frame data. Adding a
    /// body allocates GPU resources (first frame it appears only).
    private void syncWater(W)(ref W world, ref const Camera camera) @trusted {
        bool[MAX_WATER_BODIES] seen;
        foreach (e; world.query!(Transform, WaterSurface)()) {
            if (!world.alive(e)) continue;
            immutable ws = world.get!WaterSurface(e);
            immutable tr = world.get!Transform(e);
            immutable wb = toWaterBody(ws, tr);
            int slot = -1;
            foreach (i; 0 .. MAX_WATER_BODIES)
                if (waterId[i] >= 0 && waterEntity[i] == e) { slot = cast(int) i; break; }
            if (slot < 0) {
                foreach (i; 0 .. MAX_WATER_BODIES)
                    if (waterId[i] < 0) { slot = cast(int) i; break; }
                if (slot < 0) continue;   // every body slot is in use
                waterId[slot] = water.addBody(wb);
                if (waterId[slot] < 0) continue;
                waterEntity[slot] = e;
            } else {
                water.setBody(waterId[slot], wb);
                water.setGridResolution(waterId[slot], wb.gridResolution);   // no-op when unchanged
            }
            seen[slot] = true;
        }
        foreach (i; 0 .. MAX_WATER_BODIES) {
            if (waterId[i] < 0 || seen[i]) continue;
            water.removeBody(waterId[i]);
            waterId[i] = -1;
        }
        // The water reflects the engine sky: show it while any water exists.
        scene.setSkyEnabled(water.bodyCount() > 0);
        immutable float t = (MonoTime.currTime - waterStart).total!"usecs" * 1e-6f;
        water.update(camera, t);
    }

    void destroy() @trusted {
        if (!ready) return;
        if (waterReady) {
            water.destroy();
            waterReady = false;
        }
        foreach (a; assets) if (a !is null) a.destroy();
        assets = null;
        assetSlot = null;
        slotPath = null;
        slotDeps = null;
        foreach (pm; procMeshes) if (pm !is null) pm.destroy();
        procMeshes = null;
        procSlot = null;
        foreach (om; overrideMats) if (om !is null) om.destroy();
        overrideMats = null;
        overrideKeys = null;
        if (hasPresetIbl) {
            presetIbl.destroy();
            hasPresetIbl = false;
        }
        plane.destroy();
        sphere.destroy();
        cube.destroy();
        defaultMaterial.destroy();
        white.destroy();
        sampler.destroy();
        packedLights.release();
        scene.destroy();
        ready = false;
    }

    private void loadProcSlot(ref GpuContext gpu, uint id, scope const(char)[] uri) @trusted {
        if (id >= procSlot.length) procSlot.length = id + 1;
        procSlot[id] = ASSET_FAILED;
        ArchShapeSpec spec;
        string errMsg;
        if (!parseArchShapeUri(uri, spec, errMsg)) {
            warn("SceneRenderer: invalid proc:// URI '", uri, "': ", errMsg);
            return;
        }
        auto shape = buildArchShape(spec);
        auto mesh = shape.mesh.toTexMesh(gpu);
        import core.lifetime : move;
        auto slot = new TexMesh;
        move(mesh, *slot);
        procMeshes ~= slot;
        procSlot[id] = cast(int) procMeshes.length;
    }

    private ptrdiff_t findOverrideMaterialIndex(ref const MaterialParams mp) const nothrow @nogc {
        foreach (i, ref k; overrideKeys) {
            if (k == mp) return cast(ptrdiff_t) i;
        }
        return -1;
    }

    private size_t findOrCreateOverrideMaterial(ref GpuContext gpu, ref const MaterialParams mp) @trusted {
        immutable existing = findOverrideMaterialIndex(mp);
        if (existing >= 0) return cast(size_t) existing;

        auto mat = Material.create(
            gpu, scene.materialLayout(), sampler, white, mp, null, null, null, null);
        if (mp.transmissionWeight > 0.0f) {
            mat.renderState = RenderState(BlendMode.alpha, true);
        } else if (mp.geometryOpacity < 0.999f) {
            mat.renderState = RenderState(BlendMode.alpha, false);
        }
        import core.lifetime : move;
        auto slot = new Material;
        move(mat, *slot);
        overrideKeys ~= mp;
        overrideMats ~= slot;
        return overrideMats.length - 1;
    }

    private void loadAssetSlot(ref GpuContext gpu, uint id, scope const(char)[] assetPath) @trusted {
        if (id >= assetSlot.length) assetSlot.length = id + 1;
        assetSlot[id] = ASSET_FAILED;
        immutable path = assetPath.idup;
        GltfAsset loaded;
        string[] deps;
        if (!importAsset(gpu, path, loaded, deps)) return;
        import core.lifetime : move;
        auto slot = new GltfAsset;
        move(loaded, *slot);
        assets ~= slot;
        slotPath ~= path;
        slotDeps ~= deps;
        assetSlot[id] = cast(int) assets.length;
        info("SceneRenderer: loaded ", path, " (", assets[$ - 1].subMeshes.length, " sub-meshes, ",
             assets[$ - 1].nodes.length, " nodes)");
    }

    /// Import `*.asset.json` `path` into `result`; false (logged) on failure.
    private bool importAsset(ref GpuContext gpu, string path, out GltfAsset result,
                             out string[] deps) @trusted {
        try {
            auto file = loadAssetFile(path);
            immutable source = file.renderGltfPath();
            if (file.kind != AssetKind.model || source.length == 0) {
                warn("SceneRenderer: asset has no glTF render source, drawing a cube: ", path);
                return false;
            }
            GltfLoadOptions opts; // mips on; LODs from the glTF's `.meta` settings.lod
            import core.lifetime : move;
            auto loaded = loadGltfAsset(gpu, source, scene.materialLayout(), sampler, opts);
            move(loaded, result);
            if (trackDeps) deps = assetDependencies(path);
            return true;
        } catch (Exception ex) {
            err("SceneRenderer: failed to load ", path, ": ", ex.msg);
            return false;
        }
    }
}

/**
 * Files a `*.asset.json` model depends on: the asset file, its glTF render
 * source and that glTF's own dependencies (`gltfFileDependencies`), as
 * normalized paths. Load-time only.
 */
string[] assetDependencies(string assetJsonPath) @trusted {
    import std.path : buildNormalizedPath;
    import engine.assets.gltf : gltfFileDependencies;
    string[] deps = [buildNormalizedPath(assetJsonPath)];
    try {
        auto file = loadAssetFile(assetJsonPath);
        immutable source = file.renderGltfPath();
        if (source.length) deps ~= gltfFileDependencies(source);
    } catch (Exception) {}
    return deps;
}

/// GPU lens for the entity `Camera3D` on `id`. Looks along local -Z.
Camera sceneCameraToGpu(W)(ref W world, EntityId id, float viewW, float viewH) {
    Camera3D lens = Camera3D.init;
    Transform xform = Transform.init;
    if (world.alive(id)) {
        if (world.has!Camera3D(id))
            lens = world.get!Camera3D(id);
        if (world.has!Transform(id))
            xform = world.get!Transform(id);
    }
    float aspect = 16.0f / 9.0f;
    if (viewH > 1.0f)
        aspect = viewW / viewH;
    immutable fov = lens.fovYDeg * (cast(float) PI / 180.0f);
    Camera cam = Camera.create(fov, aspect, lens.nearPlane, lens.farPlane);
    immutable eye = world.alive(id) && world.has!Transform(id)
        ? worldPosition(world, id)
        : xform.position;
    immutable q = xform.rotation;
    cam.up = q.rotate(Vec3(0, 1, 0));
    cam.lookAt(eye, eye + q.rotate(Vec3(0, 0, -1)));
    return cam;
}

/// First `Camera3D` with `current != 0`, or `noEntity`.
EntityId findCurrentCamera(W)(ref W world) {
    foreach (e; world.query!Camera3D()) {
        if (!world.alive(e))
            continue;
        if (world.get!Camera3D(e).current != 0)
            return e;
    }
    return noEntity;
}

@("sceneRenderer.assetDependencies") unittest {
    import std.algorithm.searching : canFind;
    auto deps = assetDependencies("assets/models/crate.asset.json");
    assert(deps[0] == "assets/models/crate.asset.json");
    assert(deps.canFind("assets/models/pbr_cube.gltf"));
    assert(deps.canFind("assets/models/pbr_cube_albedo.bmp"));
    assert(assetDependencies("build/missing.asset.json") == ["build/missing.asset.json"]);
}

@("sceneRenderer.lightFallback") unittest {
    LightSet empty; // `LightSet.init` enables the directional light; packed sets clear it
    empty.dirEnabled = false;
    assert(lightSetIsEmpty(empty));
    SceneLightSettings settings;
    auto sun = defaultSunLight(settings);
    assert(!lightSetIsEmpty(sun) && sun.dirEnabled && sun.dir.castShadows);
    assert(sun.dir.direction.y > 0.8f);
    LightSet point;
    point.dirEnabled = false;
    point.pointCount = 1;
    assert(!lightSetIsEmpty(point));
}

@("sceneRenderer.tint") nothrow @nogc unittest {
    MaterialOverride m;
    assert(overrideTint(false, m) == Color4.white);
    m.baseColor = [0.2f, 0.4f, 0.6f];
    m.geometryOpacity = 0.5f;
    immutable t = overrideTint(true, m);
    assert(t.r == 0.2f && t.g == 0.4f && t.b == 0.6f && t.a == 0.5f);
}
