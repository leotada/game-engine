/// Scene3DTextured — batched textured-mesh renderer with multi-light PBR +
/// shadows + IBL. Batches keyed by (TexMesh, Material). Frame uniforms and
/// shadow/IBL bind groups are owned by the scene (group 0 / group 2);
/// materials own group 1.
///
/// Thin public facade forwarding to `engine.scene.textured.*`.
module engine.scene.scene3d_textured;

import bindings.wgpu : WGPUBindGroup, WGPUBindGroupLayout, WGPUBuffer, WGPUSampler, WGPUTextureView;
import engine.gpu.context : GpuContext;
import engine.gpu.ibl : IblEnvironment;
import engine.gpu.pipeline : DecalReceiver;
import engine.gpu.renderer : FrameContext;
import engine.gpu.shadow : PointShadowMap, ShadowMap, SpotShadowMap;
import engine.gpu.skinned : SkinnedMesh;
import engine.graphics.material : Material;
import engine.graphics.texmesh : TexMesh;
import engine.graphics.types : Color4;
import engine.math.bounds : BoundingSphere;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.runtime.components : ReflectionProbe;
import engine.scene.atmosphere : FogSettings;
import engine.scene.camera : Camera;
import engine.scene.cascades : CascadeSet;
import engine.scene.light : GpuPointLight, GpuSpotLight, LightList, LightSet,
    MAX_POINT_SHADOW_CASTERS, MAX_SPOT_SHADOW_CASTERS;
import engine.scene.pipeline_warmup : MeshLayout, PipelineCreatedHook, PipelineKey, WarmupDraw;
import engine.scene.static_instances : StaticInstanceBuffer;
import engine.water.gpu_data : GpuWaterData;

public import engine.scene.textured.types;
public import engine.scene.textured.state : BatchMap;

import engine.scene.textured.draw;
import engine.scene.textured.lifecycle;
import engine.scene.textured.lights;
import engine.scene.textured.pipelines;
import engine.scene.textured.shadows;
import engine.scene.textured.state;

@safe:

/// Batched renderer for textured instanced 3D meshes (PBR path).
struct Scene3DTextured {
    enum uint MAX_BATCHES_HARD = engine.scene.textured.state.MAX_BATCHES_HARD;

    package(engine.scene) Scene3DState st;

    @disable this(this);

    /// Called after every render pipeline this scene builds.
    @property ref PipelineCreatedHook onPipelineCreated() return nothrow @nogc { return st.onPipelineCreated; }
    /// Batch shadow casters of GPU-culled static buffers sharing a surface shader.
    @property ref bool batchShadowCasters() return nothrow @nogc { return st.batchShadowCasters; }
    /// Set while a `PipelineWarmup` builds pipelines.
    package(engine) @property ref bool warmingUp() return nothrow @nogc { return st.warmingUp; }

    static Scene3DTextured create(ref GpuContext gpu, uint maxBatches = DEFAULT_MAX_BATCHES,
                                  bool createIbl = true) @trusted {
        Scene3DTextured s;
        createSceneState(s.st, gpu, maxBatches, createIbl);
        return s;
    }

    auto materialLayout() nothrow @nogc { return st.pipeline.bindGroupLayout; }
    auto bindGroupLayout() nothrow @nogc { return materialLayout(); }
    auto iblLayout() nothrow @nogc { return st.pipeline.iblBindGroupLayout; }
    auto frameLayout() nothrow @nogc { return st.pipeline.frameBindGroupLayout; }
    auto frameGroup() nothrow @nogc { return st.frameBindGroup; }
    auto iblGroup() nothrow @nogc { return st.iblBindGroup; }

    bool reloadShader(scope const(char)[] newWgsl) nothrow @nogc {
        return engine.scene.textured.pipelines.reloadShader(st, newWgsl);
    }
    bool reloadTangentShader(scope const(char)[] newWgsl) nothrow @nogc {
        return engine.scene.textured.pipelines.reloadTangentShader(st, newWgsl);
    }
    uint createSurfaceShader(scope const(char)[] surfaceWgsl) @trusted {
        return engine.scene.textured.pipelines.createSurfaceShader(st, surfaceWgsl);
    }
    bool reloadSurfaceShader(uint id, scope const(char)[] surfaceWgsl) @trusted {
        return engine.scene.textured.pipelines.reloadSurfaceShader(st, id, surfaceWgsl);
    }

    void setTime(float seconds) nothrow @nogc { st.frameData.time = seconds; }
    void setWaterData(ref const GpuWaterData data) nothrow @nogc @trusted {
        engine.scene.textured.lights.setWaterData(st, data);
    }
    void setIblIntensity(float intensity) nothrow @nogc {
        st.frameData.iblIntensity = intensity < 0.0f ? 0.0f : intensity;
    }
    void setFog(ref const FogSettings fog) nothrow @nogc {
        engine.scene.textured.lights.setFog(st, fog);
    }
    void setClusteredCulling(bool enabled) nothrow @nogc {
        st.clusteredEnabled = enabled;
        st.frameData.clusteredFlags = enabled ? 1u : 0u;
    }
    bool clusteredCullingEnabled() const nothrow @nogc { return st.clusteredEnabled; }

    void addPointLight(GpuPointLight pl) nothrow @nogc {
        engine.scene.textured.lights.addPointLight(st, pl);
    }
    void addSpotLight(GpuSpotLight sl) nothrow @nogc {
        engine.scene.textured.lights.addSpotLight(st, sl);
    }

    void setLights(ref const LightSet lights,
                   scope ShadowMap* dirShadow,
                   scope PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pointShadows,
                   scope SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spotShadows) @trusted {
        st.cascadesPending = false;
        setLightsSlices(st, lights.dir, lights.dirEnabled, lights.shadowBias,
            lights.points[0 .. (lights.pointCount < lights.points.length ? lights.pointCount : lights.points.length)],
            lights.spots[0 .. (lights.spotCount < lights.spots.length ? lights.spotCount : lights.spots.length)],
            dirShadow, pointShadows, spotShadows);
    }

    void setLights(ref const LightList lights,
                   scope ShadowMap* dirShadow,
                   scope PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pointShadows,
                   scope SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spotShadows) @trusted {
        st.cascadesPending = false;
        setLightsSlices(st, lights.dir, lights.dirEnabled, lights.shadowBias,
            lights.points[], lights.spots[],
            dirShadow, pointShadows, spotShadows);
    }

    ref const(CascadeSet) cascades() const return nothrow @nogc { return st.cascadeSet; }

    void addShadowCasterHook(ShadowCasterHook hook) nothrow @nogc {
        engine.scene.textured.lights.addShadowCasterHook(st, hook);
    }
    void clearShadowCasterHooks() nothrow @nogc { st.shadowHookCount = 0; }
    void addOpaqueHook(OpaqueDrawHook hook) nothrow @nogc {
        engine.scene.textured.lights.addOpaqueHook(st, hook);
    }
    void clearOpaqueHooks() nothrow @nogc {
        st.opaqueHookCount = 0;
        st.postOpaqueHookCount = 0;
        st.transparentHookCount = 0;
    }
    void addTransparentHook(OpaqueDrawHook hook) nothrow @nogc {
        engine.scene.textured.lights.addTransparentHook(st, hook);
    }
    void addPostOpaqueHook(OpaqueDrawHook hook) nothrow @nogc {
        engine.scene.textured.lights.addPostOpaqueHook(st, hook);
    }

    WGPUBindGroupLayout shadowVpLayout() @trusted {
        ensureShadowResources(st);
        return st.shadowPipe.bindGroupLayout;
    }

    void setLighting(Vec3 lightDir, Mat4 lightVP, ref ShadowMap shadow, float bias = 0.0004f) @trusted {
        engine.scene.textured.lights.setLighting(st, lightDir, lightVP, shadow, bias);
    }
    void setEnvironment(ref IblEnvironment ibl) nothrow @nogc { st.iblBindGroup = ibl.bindGroup; }
    void setEnvironmentBindGroup(WGPUBindGroup group) nothrow @nogc {
        if (group !is null) st.iblBindGroup = group;
    }
    void setSkyEnabled(bool enabled) @trusted {
        engine.scene.textured.lights.setSkyEnabled(st, enabled);
    }
    void setSkyState(Vec3 moonDir, float moonIntensity, float starIntensity, float exposure = 1.0f) nothrow @nogc {
        engine.scene.textured.lights.setSkyState(st, moonDir, moonIntensity, starIntensity, exposure);
    }
    void setSkySun(Vec3 sunDir, Vec3 sunColor) nothrow @nogc {
        engine.scene.textured.lights.setSkySun(st, sunDir, sunColor);
    }
    void clearSkySun() nothrow @nogc { st.frameData.skySunDir[3] = 0; }
    void setSsr(bool enabled, float maxDistance = 16.0f, float thickness = 0.35f, float intensity = 1.0f) nothrow @nogc {
        engine.scene.textured.lights.setSsr(st, enabled, maxDistance, thickness, intensity);
    }
    void setReflectionProbes(scope const(ReflectionProbe)[] probes) nothrow @nogc {
        engine.scene.textured.lights.setReflectionProbes(st, probes);
    }
    void setWeather(float wetness, float rain, float clouds) nothrow @nogc {
        engine.scene.textured.lights.setWeather(st, wetness, rain, clouds);
    }
    void setLodScreenHeight(float pixels) nothrow @nogc { st.lodScreenHeight = pixels > 1 ? pixels : 1; }
    void setLodBias(float bias) nothrow @nogc { st.lodBias = bias > 0 ? bias : 1; }
    void setCulling(bool enabled) nothrow @nogc { st.cullingEnabled = enabled; }
    void setDistanceCull(float maxDistance, float minPixelSize = 0) nothrow @nogc {
        st.cullMaxDistance = maxDistance > 0 ? maxDistance : 0;
        st.cullMinPixels = minPixelSize > 0 ? minPixelSize : 0;
    }

    RenderStats stats() const nothrow @nogc { return st.frameStats; }
    BatchStats batchStats() const nothrow @nogc {
        return BatchStats(st.batchCount, st.batchPeak, cast(uint) st.batches.length,
                          st.batchGrowths, st.droppedDrawsTotal);
    }
    ref const(Frustum) frustum() const return nothrow @nogc { return st.cameraFrustum; }

    void begin(ref const Camera camera) @trusted { beginScene(st, camera); }
    void submitStatic(ref StaticInstanceBuffer sib) nothrow @nogc @trusted {
        engine.scene.textured.draw.submitStatic(st, sib);
    }

    void renderShadows(ref FrameContext frame, ref const LightSet lights) @trusted {
        immutable pc = lights.pointCount < lights.points.length ? lights.pointCount : cast(uint) lights.points.length;
        immutable sc = lights.spotCount < lights.spots.length ? lights.spotCount : cast(uint) lights.spots.length;
        renderShadowsAuto(st, frame, lights.dir, lights.dirEnabled, lights.shadowBias,
            lights.points[0 .. pc], lights.spots[0 .. sc]);
    }

    void renderShadows(ref FrameContext frame, ref const LightList lights) @trusted {
        renderShadowsAuto(st, frame, lights.dir, lights.dirEnabled, lights.shadowBias,
            lights.points[], lights.spots[]);
    }

    void renderShadows(ref FrameContext frame,
                       ref const LightSet lights,
                       scope ShadowMap* dirShadow,
                       scope PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pointShadows,
                       scope SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spotShadows) @trusted {
        immutable pc = lights.pointCount < lights.points.length ? lights.pointCount : cast(uint) lights.points.length;
        immutable sc = lights.spotCount < lights.spots.length ? lights.spotCount : cast(uint) lights.spots.length;
        renderShadowsImpl(st, frame, lights.dir, lights.dirEnabled, lights.shadowBias,
            lights.points[0 .. pc], lights.spots[0 .. sc],
            dirShadow, pointShadows, spotShadows, false);
    }

    package(engine) void warmupKeys(ref const Material m, MeshLayout layout, bool closed, bool colored,
                                    WarmupDraw draw, ubyte aoPass, bool ssrAo, bool shadows,
                                    scope void delegate(PipelineKey) nothrow @nogc @safe sink) const nothrow @nogc {
        engine.scene.textured.pipelines.warmupKeys(st, m, layout, closed, colored, draw, aoPass, ssrAo, shadows, sink);
    }
    package(engine) bool pipelineReady(ref const PipelineKey key) nothrow @nogc @trusted {
        return engine.scene.textured.pipelines.pipelineReady(st, key);
    }
    package(engine) void warmPipeline(ref const PipelineKey key) @trusted {
        st.warmingUp = true;
        scope (exit) st.warmingUp = false;
        immutable stride = key.layout == MeshLayout.stride48 ? 48u : 32u;
        import engine.scene.pipeline_warmup : PipelineKind;
        final switch (key.kind) {
            case PipelineKind.color:
                colorPipeline(st, key.shaderId, key.state, key.layout, key.colored);
                break;
            case PipelineKind.shadowBase:
                ensureShadowResources(st);
                break;
            case PipelineKind.staticCull:
                if (!st.staticCuller.ready) {
                    import core.time : MonoTime;
                    immutable t0 = MonoTime.currTime;
                    st.staticCuller.init(st.device, st.queue);
                    notePipelineCreated(st, shadowKey(PipelineKind.staticCull, 0, MeshLayout.stride32, false), t0);
                }
                break;
            case PipelineKind.shadowMasked:
                ensureShadowResources(st);
                maskedShadowPipeline(st, key.layout, key.doubleSided);
                break;
            case PipelineKind.shadowDisplaced:
                ensureShadowResources(st);
                displacedShadowPipeline(st, key.shaderId, stride, key.doubleSided, key.mask);
                break;
            case PipelineKind.shadowTable:
                ensureShadowResources(st);
                tableShadowPipeline(st, key.shaderId, stride, key.doubleSided);
                break;
        }
    }

    ulong pipelinesOnDemandTotal() const nothrow @nogc { return st.onDemandTotal; }

    void draw(ref TexMesh mesh, ref Material material,
              Vec3 pos, Vec3 scale, Color4 tint = Color4.white, float rotationY = 0) {
        auto model = Mat4.translation(pos.x, pos.y, pos.z)
                   * Mat4.rotationY(rotationY)
                   * Mat4.scaling(scale.x, scale.y, scale.z);
        drawMatrix(mesh, material, model, tint);
    }

    void drawMatrix(ref TexMesh mesh, ref Material material, Mat4 model, Color4 tint) {
        drawMatrix(mesh, material, model, tint, [1.0f, 0.0f, 0.0f, 0.0f]);
    }

    void drawMatrix(ref TexMesh mesh, ref Material material, Mat4 model, Color4 tint, float[4] custom) nothrow @nogc {
        drawMatrix(mesh, material, model, tint, custom, LOD_AUTO);
    }

    void drawMatrix(ref TexMesh mesh, ref Material material, Mat4 model, Color4 tint,
                    float[4] custom, ubyte lod, DecalReceiver decals = DecalReceiver.init) nothrow @nogc {
        engine.scene.textured.draw.drawMatrix(st, mesh, material, model, tint, custom, lod, decals);
    }

    void drawSkinned(ref SkinnedMesh mesh, ref Material material, Mat4 model, Color4 tint,
                     scope const(Mat4)[] palette, BoundingSphere modelPoseSphere,
                     float[4] custom = [1.0f, 0.0f, 0.0f, 0.0f],
                     DecalReceiver decals = DecalReceiver.init) nothrow @nogc {
        engine.scene.textured.draw.drawSkinned(st, mesh, material, model, tint, palette, modelPoseSphere, custom, decals);
    }

    void drawSkinned(ref SkinnedMesh mesh, ref Material material, Mat4 model, Color4 tint,
                     scope const(Mat4)[] palette,
                     float[4] custom = [1.0f, 0.0f, 0.0f, 0.0f],
                     DecalReceiver decals = DecalReceiver.init) nothrow @nogc {
        drawSkinned(mesh, material, model, tint, palette,
                    estimatePoseSphereFromPalette(mesh.localSphere, palette), custom, decals);
    }

    void end(ref FrameContext frame) @trusted { endScene(st, frame); }

    package(engine) bool writesAmbientAlpha() const nothrow @nogc { return st.ambientAlphaPass != 0; }
    package(engine) void setDecalResources(WGPUBuffer records, ulong bytes, WGPUBuffer ranges, ulong rangeBytes,
                                           WGPUTextureView albedo, WGPUTextureView normal, WGPUTextureView orm,
                                           WGPUSampler sampler, bool parallax = false) nothrow @nogc {
        engine.scene.textured.lifecycle.setDecalResources(st, records, bytes, ranges, rangeBytes, albedo, normal, orm, sampler, parallax);
    }
    package(engine) bool receivesDecals() const nothrow @nogc { return st.decalsAttached; }
    package(engine) bool receivesDecalParallax() const nothrow @nogc { return st.decalParallax; }
    package(engine) void setDecalCount(uint count) nothrow @nogc { st.decalCount = count; }

    void destroy() nothrow @nogc @trusted { destroySceneState(st); }
}
