/// Internal state and batch-table storage for `Scene3DTextured`.
module engine.scene.textured.state;

import bindings.wgpu;
import engine.core.podbuf : PodBuffer;
import engine.gpu.clustered : ClusteredLightCuller;
import engine.gpu.ibl : IblEnvironment;
import engine.gpu.pipeline : Pipeline3D, RenderState, SurfacePipelines, TexInstanceData;
import engine.gpu.shadow : PointShadowMap, ShadowMap, SpotShadowMap, TexShadowPipeline;
import engine.gpu.skinned : SkinnedMesh;
import engine.gpu.sky : SkyRenderer;
import engine.gpu.static_cull : StaticCuller;
import engine.graphics.material : Material;
import engine.graphics.texmesh : TexMesh;
import engine.math.bounds : BoundingSphere;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.scene.camera : Camera;
import engine.scene.cascades : CascadeSet, MAX_CASCADES, ReceiverCull;
import engine.scene.light : MAX_POINT_LIGHTS, MAX_POINT_SHADOW_CASTERS, MAX_SPOT_LIGHTS, MAX_SPOT_SHADOW_CASTERS;
import engine.scene.pipeline_warmup : CreateSite, PipelineCreatedHook;
import engine.scene.static_instances : StaticInstanceBuffer, StaticRun;
import engine.scene.textured.types;

@safe:

package(engine.scene) enum uint INITIAL_POINT_LIGHT_CAP = MAX_POINT_LIGHTS;
package(engine.scene) enum uint INITIAL_SPOT_LIGHT_CAP = MAX_SPOT_LIGHTS;
package(engine.scene) enum DEFAULT_MAX_BATCHES = 256;
package(engine.scene) enum uint MAX_BATCHES_HARD = 1u << 16;
package(engine.scene) enum INITIAL_SHARED_INSTANCES = 16384;
package(engine.scene) enum uint SHADOW_VP_STRIDE = 256;
package(engine.scene) enum uint DIR_SLOTS = MAX_CASCADES;
package(engine.scene) enum uint MAX_SHADOW_PASS_SLOTS = DIR_SLOTS + MAX_POINT_SHADOW_CASTERS * 6 + MAX_SPOT_SHADOW_CASTERS;
package(engine.scene) enum MAX_VARIANTS = 128;
package(engine.scene) enum MAX_SURFACE_SHADERS = 16;
package(engine.scene) enum MAX_SHADOW_HOOKS = 4;

package(engine.scene) enum ShadowViewKind : ubyte {
    fixedDir,
    cascade,
    local,
}

/// One (mesh, material, lod) draw list.
package(engine.scene) struct Batch {
    TexMesh*     mesh;
    SkinnedMesh* skinnedMesh;
    Material*    material;
    ubyte        lod;
    PodBuffer!TexInstanceData instances;
    uint         base;
    uint         regionFrame, regionCount;
    bool         uploaded = false;
    bool         prepared = false;
    uint         colorFirst, colorCount, dirFirst, dirCount;
    bool         aoPrepass = false;
}

package(engine.scene) struct PipelineVariant {
    uint shaderId;
    RenderState state;
    bool colored;
    WGPURenderPipeline pipeline;
    WGPURenderPipeline pipelineTangent;
    WGPURenderPipeline pipelineSkinned;
}

package(engine.scene) struct ColoredShader {
    WGPUShaderModule[3] modules;
    PodBuffer!char[2] source;

    void releaseModules() nothrow @nogc @trusted {
        foreach (ref m; modules) if (m !is null) { wgpuShaderModuleRelease(m); m = null; }
    }
    void setSource(uint i, scope const(char)[] text) nothrow @nogc {
        source[i].resize(text.length);
        source[i][][] = text[];
    }
    void release() nothrow @nogc {
        releaseModules();
        foreach (ref s; source) s.release();
    }
}

/**
 * Open-addressed `(mesh, material, lod) -> batch index` table with linear
 * probing. `reset` bumps an epoch instead of clearing slots, so starting a
 * frame is O(1).
 */
package(engine) struct BatchMap {
    enum uint none = uint.max;

    private static struct Slot {
        size_t mesh;
        size_t material;
        uint lod;
        uint epoch;
        uint batch;
    }
    private PodBuffer!Slot slots;
    private uint epoch = 1;

    void reserve(size_t maxBatches) nothrow @nogc {
        size_t cap = 16;
        while (cap < maxBatches * 2) cap <<= 1;
        slots.resize(cap);
        slots[][] = Slot.init;
        epoch = 1;
    }

    size_t batchCapacity() const nothrow @nogc { return slots.length / 2; }

    void release() nothrow @nogc {
        slots.release();
        epoch = 1;
    }

    void reset() nothrow @nogc {
        epoch++;
        if (epoch == 0) {
            foreach (ref sl; slots[]) sl.epoch = 0;
            epoch = 1;
        }
    }

    private size_t home(size_t mesh, size_t material, uint lod) const pure nothrow @nogc {
        ulong h = cast(ulong) mesh * 0x9E37_79B9_7F4A_7C15UL;
        h ^= (cast(ulong) material + 0x632B_E59B_D9B4_E019UL) * 0xC2B2_AE3D_27D4_EB4FUL;
        h ^= cast(ulong) lod * 0x1656_67B1_9E37_79F9UL;
        h ^= h >> 29;
        return cast(size_t) h & (slots.length - 1);
    }

    uint find(size_t mesh, size_t material, uint lod) const pure nothrow @nogc {
        if (slots.length == 0) return none;
        size_t i = home(mesh, material, lod);
        foreach (_; 0 .. slots.length) {
            auto sl = &slots[i];
            if (sl.epoch != epoch) return none;
            if (sl.mesh == mesh && sl.material == material && sl.lod == lod) return sl.batch;
            i = (i + 1) & (slots.length - 1);
        }
        return none;
    }

    bool insert(size_t mesh, size_t material, uint lod, uint batch) pure nothrow @nogc {
        if (slots.length == 0) return false;
        size_t i = home(mesh, material, lod);
        foreach (_; 0 .. slots.length) {
            auto sl = &slots[i];
            if (sl.epoch != epoch) {
                *sl = Slot(mesh, material, lod, epoch, batch);
                return true;
            }
            i = (i + 1) & (slots.length - 1);
        }
        return false;
    }
}

package(engine.scene) struct Scene3DState {
    Pipeline3D pipeline;
    WGPUBuffer frameUniformBuf;
    WGPUBuffer pointLightsBuf;
    WGPUBuffer spotLightsBuf;
    WGPUBuffer waterDataBuf;
    ClusteredLightCuller clusterCuller;

    WGPUBuffer defaultDecalBuf;
    WGPUTexture defaultDecalTex;
    WGPUTextureView defaultDecalView;
    WGPUSampler defaultDecalSampler;
    WGPUBuffer decalBuf;
    ulong decalBufBytes;
    WGPUBuffer decalRangeBuf;
    ulong decalRangeBytes;
    WGPUTextureView decalAlbedoView, decalNormalView, decalOrmView;
    WGPUSampler decalSampler;
    uint decalCount;
    bool decalsAttached;
    bool decalParallax;
    bool clusteredEnabled = true;
    WGPUBindGroup frameBindGroup;
    WGPUBindGroup iblBindGroup;
    IblEnvironment ownedIbl;
    bool ownsIbl = true;
    WGPUDevice device;
    WGPUQueue queue;

    WGPUTexture defaultShadow2dTex;
    WGPUTextureView defaultShadow2dView;
    WGPUTexture defaultShadowCubeTex;
    WGPUTextureView defaultShadowCubeView;
    WGPUSampler defaultShadowSampler;

    FrameUniforms frameData;
    PodBuffer!GpuPointLightUbo pointLightsStaging;
    PodBuffer!GpuSpotLightUbo spotLightsStaging;
    uint pointLightBufCap = 0;
    uint spotLightBufCap = 0;
    uint lightBufGen = 0;
    uint boundLightBufGen = uint.max;
    bool localLightsDirty = false;
    WGPUBuffer boundPointLightsBuf;
    WGPUBuffer boundSpotLightsBuf;

    BatchMap batchMap;

    PodBuffer!Mat4 skinPaletteStaging;
    WGPUBuffer skinPaletteBuf;
    size_t skinPaletteCapacity;
    WGPUBindGroup skinPaletteBg;
    bool skinPalettesUploaded = false;
    bool warnedSkinPaletteOverflow = false;

    Frustum cameraFrustum;
    bool cullingEnabled = true;
    float cullMaxDistance = 0;
    float cullMinPixels = 0;
    RenderStats frameStats;
    PodBuffer!TexInstanceData partitionScratch;
    PodBuffer!ubyte partitionClasses;

    PodBuffer!TexInstanceData casterStaging;
    PodBuffer!TexInstanceData sharedStaging;
    WGPUBuffer sharedInstBuf;
    size_t sharedCapacity;
    size_t sharedFlushed;
    uint frameSerial;
    PodBuffer!CasterRange casterRanges;
    PodBuffer!uint casterCandidates;
    PodBuffer!BoundingSphere casterSpheres;
    bool[MAX_SHADOW_PASS_SLOTS] localCulled;
    WGPUBuffer casterBuf;
    size_t casterCapacity;

    StaticInstanceBuffer*[MAX_STATIC_SUBMISSIONS] staticBufs;
    uint staticCount;
    StaticCuller staticCuller;
    uint gpuCameraCulled;
    PodBuffer!StaticRun staticRuns;
    PodBuffer!bool staticCellVisible;

    bool shadowPipeReady = false;
    TexShadowPipeline shadowPipe;
    WGPUBuffer shadowVpBuf;
    WGPUBindGroup shadowVpBg;
    WGPUBindGroup shadowSurfaceBg;
    ubyte[MAX_SHADOW_PASS_SLOTS * SHADOW_VP_STRIDE] shadowVpStaging;
    ShadowMap ownedDirShadow;
    bool hasOwnedDirShadow = false;
    PointShadowMap[MAX_POINT_SHADOW_CASTERS] ownedPointShadows;
    bool[MAX_POINT_SHADOW_CASTERS] hasOwnedPointShadow;
    SpotShadowMap[MAX_SPOT_SHADOW_CASTERS] ownedSpotShadows;
    bool[MAX_SPOT_SHADOW_CASTERS] hasOwnedSpotShadow;

    ubyte ambientAlphaPass;
    PipelineVariant[MAX_VARIANTS] variants;
    uint variantCount = 0;
    bool variantTableFullWarned;

    PipelineCreatedHook onPipelineCreated;
    bool warmingUp;
    CreateSite createSite = CreateSite.setup;
    uint onDemandPending;
    ulong onDemandTotal;

    bool batchShadowCasters = true;
    SurfacePipelines[MAX_SURFACE_SHADERS] surfaceShaders;
    ColoredShader[MAX_SURFACE_SHADERS + 1] coloredShaders;
    uint surfaceShaderCount = 0;

    Batch[] batches;
    PodBuffer!uint sortOrder;
    PodBuffer!float sortFarthest;
    uint batchCount = 0;
    uint batchPeak = 0;
    uint batchGrowths = 0;
    ulong droppedDrawsTotal = 0;

    Vec3 lodCameraPos;
    float lodFovY = 0.9f;
    float lodScreenHeight = 1080.0f;
    float lodBias = 1.0f;

    WGPUSampler boundShadowSampler;
    WGPUTextureView[7] boundShadowViews;
    WGPUTextureView defaultShadowArrayView;
    WGPUTexture defaultSceneColorTex;
    WGPUTextureView defaultSceneColorView;
    WGPUTextureView boundSceneColorView;
    WGPUTextureView boundSceneDepthView;

    Camera frameCamera;
    CascadeSet cascadeSet;
    bool cascadesPending = false;
    bool debugCascades = false;
    float cascadeBlend = 0.1f;
    ReceiverCull[MAX_CASCADES] cascadeReceivers;
    bool cascadeReceiverCulling;

    SkyRenderer sky;
    bool skyEnabled = false;

    ShadowCasterHook[MAX_SHADOW_HOOKS] shadowHooks;
    uint shadowHookCount = 0;
    OpaqueDrawHook[MAX_SHADOW_HOOKS] opaqueHooks;
    uint opaqueHookCount = 0;
    OpaqueDrawHook[MAX_SHADOW_HOOKS] postOpaqueHooks;
    uint postOpaqueHookCount = 0;
    OpaqueDrawHook[MAX_SHADOW_HOOKS] transparentHooks;
    uint transparentHookCount = 0;

    @disable this(this);
}
