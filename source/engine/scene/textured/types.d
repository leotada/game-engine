/// Public UBOs, hooks, stats, and pure-CPU culling/packing helpers for `Scene3DTextured`.
module engine.scene.textured.types;

import engine.core.podbuf : PodBuffer;
import engine.gpu.pipeline : BlendMode, DecalReceiver, FRAME_UNIFORMS_SIZE, RenderState, TexInstanceData;
import engine.gpu.renderer : FrameContext;
import engine.graphics.material : Material;
import engine.math.bounds : Aabb, BoundingSphere;
import engine.math.frustum : Frustum;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.meshopt.internal.bits : bitsFloat, floatBits;
import engine.runtime.components : MAX_REFLECTION_PROBES;
import engine.scene.cascades : MAX_CASCADES, ReceiverCull;

@safe:

/// GPU mirror of WGSL `DirLight` (96 bytes).
struct GpuDirLightUbo {
    float[3] direction = [0.3f, 1.0f, 0.5f];
    float intensity = 3.5f;
    float[3] color = [1.0f, 0.98f, 0.92f];
    uint castShadows = 0;
    float[16] viewProj;
}
static assert(GpuDirLightUbo.sizeof == 96);

/// GPU mirror of WGSL `PointLight` (48 bytes).
struct GpuPointLightUbo {
    float[3] position = [0, 0, 0];
    float range = 10.0f;
    float[3] color = [1, 1, 1];
    float intensity = 1.0f;
    int shadowSlot = -1;
    float attenuation = 0.0f;
    float _pad1 = 0, _pad2 = 0;
}
static assert(GpuPointLightUbo.sizeof == 48);

/// GPU mirror of WGSL `SpotLight` (128 bytes).
struct GpuSpotLightUbo {
    float[3] position = [0, 0, 0];
    float range = 10.0f;
    float[3] direction = [0, -1, 0];
    float intensity = 1.0f;
    float[3] color = [1, 1, 1];
    float innerConeCos = 0.96f;
    float outerConeCos = 0.9f;
    int shadowSlot = -1;
    float attenuation = 0.0f;
    float angleAttenuation = 0.0f;
    float[16] viewProj;
}
static assert(GpuSpotLightUbo.sizeof == 128);

/**
 * Extra geometry drawn into shadow views (terrain, custom renderers). Called
 * inside each directional shadow pass (fixed map or every cascade) after the
 * batches. `vpBindGroup` + `dynamicOffset` bind the view's light VP with the
 * `shadowVpLayout()` layout at `@group(0)`; `view` is the light frustum for culling.
 */
alias ShadowCasterHook = void delegate(WGPURenderPassEncoder pass, WGPUBindGroup vpBindGroup,
                                       uint dynamicOffset, ref const Frustum view) nothrow @nogc;

import bindings.wgpu : WGPUBindGroup, WGPURenderPassEncoder;

/// Opaque renderer drawn inside `Scene3DTextured.end` (see `addOpaqueHook`).
alias OpaqueDrawHook = void delegate(ref FrameContext frame) nothrow @nogc;

/// `drawMatrix` LOD argument: pick the level from the camera distance and the
/// mesh's simplifier errors (LOD0 for meshes without a chain).
enum ubyte LOD_AUTO = 0xFF;
package(engine.scene) enum ubyte SKINNED_BATCH_LOD = 0xFE;
package(engine.scene) enum size_t INITIAL_SKIN_PALETTE_MATRICES = 4096;
package(engine.scene) enum size_t MAX_SKIN_PALETTE_MATRICES = 65536;

/// Maximum `StaticInstanceBuffer`s submitted per frame.
enum MAX_STATIC_SUBMISSIONS = 8;

/// Per-frame counters from `Scene3DTextured` (reset in `begin`).
struct RenderStats {
    uint batches;
    uint drawCalls;
    uint shadowDrawCalls;
    uint shadowInstancesDrawn;
    uint shadowStaticInstancesDrawn;
    uint[MAX_CASCADES] cascadeDrawCalls;
    uint[MAX_CASCADES] cascadeDynamicInstances;
    uint[MAX_CASCADES] cascadeStaticInstances;
    uint instancesSubmitted;
    uint instancesVisible;
    uint staticInstancesVisible;
    uint staticRangesDrawn;
    uint staticMultiDraws;
    uint[4] lodHistogram;
    uint droppedDraws;
    uint pipelinesOnDemand;
}

/// Occupancy of the `Scene3DTextured` (mesh, material, lod) batch table.
struct BatchStats {
    uint used;
    uint peak;
    uint capacity;
    uint growths;
    ulong droppedDraws;
}

/// Instance range of one batch in one local (point face / spot) shadow view.
struct CasterRange {
    uint first;
    uint count;
    bool all;
}

/// GPU mirror of WGSL `ReflectionProbeData` (48 bytes = 3 x vec4<f32>).
struct GpuReflectionProbeUbo {
    float[4] posRadius = [0, 1, 0, 8];
    float[4] boxBlend = [8, 4, 8, 2];
    float[4] tintIntensity = [1, 1, 1, 0];
}
static assert(GpuReflectionProbeUbo.sizeof == 48);

/// CPU mirror of WGSL FrameUniforms (`FRAME_UNIFORMS_SIZE` bytes).
struct FrameUniforms {
    float[16] viewProj;
    float[3] cameraPos = [0, 5, 10];
    float shadowBias = 0.0004f;
    GpuDirLightUbo dirLight;
    uint pointCount = 0;
    uint spotCount = 0;
    uint dirEnabled = 1;
    float time = 0.0f;
    float iblIntensity = 1.0f;
    float globalWetness = 0.0f;
    float rainIntensity = 0.0f;
    float cloudCoverage = 0.0f;

    float[16][MAX_CASCADES] cascadeViewProj;
    float[4] cascadeSplits = [0, 0, 0, 0];
    float[4] cascadeParams = [0, 0.1f, 0, 0];
    float[4][MAX_CASCADES] cascadeTexel;

    float[16] invViewProj;
    float[3] cameraForward = [0, 0, -1];
    float cameraNear = 0.1f;
    float[2] viewportSize = [1920, 1080];
    float cameraFar = 100.0f;
    uint debugFlags = 0;

    float[4] fogColorDensity = [0.6f, 0.7f, 0.8f, 0.0f];
    float[4] fogHeight = [0, 0.05f, 0, 1];
    float[4] fogSun = [1.0f, 0.9f, 0.7f, 8.0f];
    float[4] moonDir = [0, -1, 0, 0];
    float[4] skyParams = [0, 1, 0, 0];
    float[4] skySunDir = [0, 1, 0, 0];
    float[4] skySunColor = [1, 0.97f, 0.92f, 0];

    float[4] ssrParams = [0.0f, 16.0f, 0.35f, 1.0f];
    uint probeCount = 0;
    uint clusteredFlags = 1;
    uint decalCount = 0;
    uint _probePad2 = 0;
    GpuReflectionProbeUbo[MAX_REFLECTION_PROBES] probes;

    float[4] viewportRect = [0.0f, 0.0f, 1920.0f, 1080.0f];
    float[4] clusterZParams = [0.0f, 0.0f, 0.1f, 100.0f];
}
static assert(FrameUniforms.sizeof == FRAME_UNIFORMS_SIZE);

/// Stable counting sort of `items` by `classes[i] in 0..3` through `scratch`.
uint[4] partitionByClass(TexInstanceData[] items, scope const(ubyte)[] classes,
                         TexInstanceData[] scratch) pure nothrow @nogc {
    assert(classes.length >= items.length && scratch.length >= items.length);
    uint[4] counts;
    foreach (c; classes[0 .. items.length]) counts[c & 3]++;
    uint[4] cursor = [0, counts[0], counts[0] + counts[1], counts[0] + counts[1] + counts[2]];
    foreach (i, ref it; items) scratch[cursor[classes[i] & 3]++] = it;
    items[] = scratch[0 .. items.length];
    return counts;
}

/// Cull `items` for the shadow views of one local light.
void gatherLightCasters(scope const(TexInstanceData)[] items, BoundingSphere localSphere,
                        Vec3 lightPos, float range, scope const(Frustum)[] views,
                        ref PodBuffer!TexInstanceData staging, scope CasterRange[] outRanges,
                        ref PodBuffer!uint candScratch, ref PodBuffer!BoundingSphere sphereScratch,
                        bool isSkinned = false, scope const(ReceiverCull)[] receivers = null) nothrow @nogc {
    assert(outRanges.length >= views.length);
    candScratch.clear();
    sphereScratch.clear();
    foreach (i, ref inst; items) {
        BoundingSphere ws;
        if (isSkinned) {
            ws = unpackSkinnedWorldSphere(inst);
        } else {
            Mat4 model;
            model.m = inst.model;
            ws = localSphere.transformed(model);
        }
        if (range > 0 && (ws.center - lightPos).length() > range + ws.radius) continue;
        candScratch.put(cast(uint) i);
        sphereScratch.put(ws);
    }
    foreach (k, ref f; views) {
        immutable first = cast(uint) staging.length;
        immutable bool rc = receivers.length > k;
        foreach (c, idx; candScratch[]) {
            immutable sp = sphereScratch[c];
            if (!f.intersectsSphere(sp)) continue;
            if (rc && !receivers[k].keeps(Aabb(sp.center - Vec3(sp.radius, sp.radius, sp.radius),
                                               sp.center + Vec3(sp.radius, sp.radius, sp.radius))))
                continue;
            staging.put(items[idx]);
        }
        outRanges[k] = CasterRange(first, cast(uint) staging.length - first, false);
    }
}

/// Packs a 16-bit palette base offset and rounded-up bfloat16 radius into `model[3]`.
package(engine) float packSkinnedOffsetAndRadius(uint paletteOffset, float worldRadius) pure nothrow @nogc {
    uint bf16 = 0;
    if (worldRadius > 0.0f) {
        immutable rBits = floatBits(worldRadius);
        bf16 = (rBits + 0x7FFFu) >> 16;
        if (bf16 == 0) bf16 = 1;
        if (bf16 > 0x7F7Fu) bf16 = 0x7F7Fu;
    }
    return bitsFloat((paletteOffset & 0xFFFFu) | (bf16 << 16));
}

package(engine) uint unpackSkinnedPaletteOffset(ref const TexInstanceData inst) pure nothrow @nogc {
    return floatBits(inst.model[3]) & 0xFFFFu;
}

package(engine) BoundingSphere unpackSkinnedWorldSphere(ref const TexInstanceData inst) pure nothrow @nogc {
    immutable packed = floatBits(inst.model[3]);
    immutable float radius = bitsFloat(packed & 0xFFFF_0000u);
    return BoundingSphere(Vec3(inst.model[7], inst.model[11], inst.model[15]), radius);
}

package(engine) BoundingSphere estimatePoseSphereFromPalette(BoundingSphere bindSphere,
                                                             scope const(Mat4)[] palette) pure nothrow @nogc {
    if (palette.length == 0) return bindSphere;
    Aabb centers;
    immutable c = bindSphere.center;
    foreach (ref m; palette) {
        centers.extend(Vec3(
            m.m[0] * c.x + m.m[4] * c.y + m.m[8]  * c.z + m.m[12],
            m.m[1] * c.x + m.m[5] * c.y + m.m[9]  * c.z + m.m[13],
            m.m[2] * c.x + m.m[6] * c.y + m.m[10] * c.z + m.m[14]
        ));
    }
    return BoundingSphere(centers.center(), centers.halfExtents().length() + bindSphere.radius);
}

/// Classify a material into Scene3DTextured's 4 draw passes:
/// 0 = opaque depth-writing, 1 = SSR opaque depth-writing,
/// 2 = alpha / transmissive (back-to-front after snapshot), 3 = additive.
package(engine) uint renderPassOf(ref const Material m) pure nothrow @nogc {
    immutable st = m.renderState;
    if (m.transmissive) return st.blend == BlendMode.additive ? 3 : 2;
    if (st.depthWrite) return m.ssr ? 1 : 0;
    return st.blend == BlendMode.additive ? 3 : 2;
}
