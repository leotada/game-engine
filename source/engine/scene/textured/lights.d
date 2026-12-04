/// Lighting, environment, sky, atmosphere, SSR, probes, and render hook setters.
module engine.scene.textured.lights;

import std.math : cos, PI;

import bindings.wgpu;
import engine.core.log : warn;
import engine.gpu.buffer : createStorageBuffer, destroyBuffer, updateBuffer;
import engine.gpu.ibl : IblEnvironment;
import engine.gpu.shadow : PointShadowMap, ShadowMap, SpotShadowMap;
import engine.gpu.sky : SkyRenderer;
import engine.math.mat : Mat4;
import engine.math.vec : Vec3;
import engine.runtime.components : MAX_REFLECTION_PROBES, ReflectionProbe;
import engine.scene.atmosphere : FogSettings, packFog;
import engine.scene.cascades : MAX_CASCADES;
import engine.scene.light :
    GpuDirLight, GpuPointLight, GpuSpotLight, LightSet,
    MAX_POINT_LIGHTS, MAX_POINT_SHADOW_CASTERS,
    MAX_SPOT_LIGHTS, MAX_SPOT_SHADOW_CASTERS;
import engine.scene.textured.lifecycle : rebuildFrameBindGroup;
import engine.scene.textured.state;
import engine.scene.textured.types;
import engine.water.gpu_data : GpuWaterData, WATER_DATA_SIZE;

@safe:

package(engine.scene) void setWaterData(ref Scene3DState s, ref const GpuWaterData data) nothrow @nogc @trusted {
    updateBuffer(s.queue, s.waterDataBuf, &data, WATER_DATA_SIZE);
}

package(engine.scene) void setFog(ref Scene3DState s, ref const FogSettings fog) nothrow @nogc {
    packFog(fog, s.frameData.fogColorDensity, s.frameData.fogHeight, s.frameData.fogSun);
}

package(engine.scene) void addPointLight(ref Scene3DState s, GpuPointLight pl) nothrow @nogc {
    if (s.pointLightsStaging.length >= MAX_POINT_LIGHTS) return;
    GpuPointLightUbo gpu;
    gpu.position = [pl.position.x, pl.position.y, pl.position.z];
    gpu.range = pl.range;
    gpu.color = [pl.color.x, pl.color.y, pl.color.z];
    gpu.intensity = pl.intensity;
    gpu.attenuation = pl.attenuation;
    gpu.shadowSlot = -1;
    s.pointLightsStaging.put(gpu);
    s.frameData.pointCount = cast(uint) s.pointLightsStaging.length;
    s.localLightsDirty = true;
}

package(engine.scene) void addSpotLight(ref Scene3DState s, GpuSpotLight sl) nothrow @nogc {
    if (s.spotLightsStaging.length >= MAX_SPOT_LIGHTS) return;
    s.spotLightsStaging.put(packSpotLightUbo(sl, -1));
    s.frameData.spotCount = cast(uint) s.spotLightsStaging.length;
    s.localLightsDirty = true;
}

package(engine.scene) GpuSpotLightUbo packSpotLightUbo(ref const GpuSpotLight sl, int shadowSlot) pure nothrow @nogc {
    immutable dir = sl.direction.normalized();
    immutable innerRad = sl.innerConeDeg * (PI / 180.0f);
    immutable outerRad = sl.outerConeDeg * (PI / 180.0f);
    GpuSpotLightUbo u;
    u.position = [sl.position.x, sl.position.y, sl.position.z];
    u.range = sl.range;
    u.direction = [dir.x, dir.y, dir.z];
    u.intensity = sl.intensity;
    u.attenuation = sl.attenuation;
    u.angleAttenuation = sl.angleAttenuation;
    u.color = [sl.color.x, sl.color.y, sl.color.z];
    u.innerConeCos = cos(innerRad);
    u.outerConeCos = cos(outerRad);
    u.viewProj = sl.viewProj.m;
    u.shadowSlot = shadowSlot;
    return u;
}

package(engine.scene) void ensureLocalLightStorageUploaded(ref Scene3DState s) @trusted {
    bool rebuiltBuf = false;
    if (s.pointLightsStaging.length > s.pointLightBufCap) {
        uint newCap = s.pointLightBufCap > 0 ? s.pointLightBufCap : INITIAL_POINT_LIGHT_CAP;
        while (newCap < s.pointLightsStaging.length && newCap < MAX_POINT_LIGHTS)
            newCap *= 2;
        if (newCap > MAX_POINT_LIGHTS) newCap = MAX_POINT_LIGHTS;
        destroyBuffer(s.pointLightsBuf);
        s.pointLightBufCap = newCap;
        s.pointLightsBuf = createStorageBuffer(s.device, s.pointLightBufCap * GpuPointLightUbo.sizeof);
        s.lightBufGen++;
        rebuiltBuf = true;
    }
    if (s.pointLightsStaging.length > 0) {
        updateBuffer(s.queue, s.pointLightsBuf, s.pointLightsStaging[]);
    }

    if (s.spotLightsStaging.length > s.spotLightBufCap) {
        uint newCap = s.spotLightBufCap > 0 ? s.spotLightBufCap : INITIAL_SPOT_LIGHT_CAP;
        while (newCap < s.spotLightsStaging.length && newCap < MAX_SPOT_LIGHTS)
            newCap *= 2;
        if (newCap > MAX_SPOT_LIGHTS) newCap = MAX_SPOT_LIGHTS;
        destroyBuffer(s.spotLightsBuf);
        s.spotLightBufCap = newCap;
        s.spotLightsBuf = createStorageBuffer(s.device, s.spotLightBufCap * GpuSpotLightUbo.sizeof);
        s.lightBufGen++;
        rebuiltBuf = true;
    }
    if (s.spotLightsStaging.length > 0) {
        updateBuffer(s.queue, s.spotLightsBuf, s.spotLightsStaging[]);
    }
    s.localLightsDirty = false;
    if (rebuiltBuf && s.frameBindGroup !is null) {
        rebuildFrameBindGroup(
            s,
            s.boundShadowSampler,
            s.boundShadowViews[0],
            s.boundShadowViews[1], s.boundShadowViews[2],
            s.boundShadowViews[3], s.boundShadowViews[4],
            s.boundShadowViews[5], s.boundShadowViews[6],
            s.boundSceneColorView, s.boundSceneDepthView);
    }
}

package(engine.scene) void setLightsSlices(
    ref Scene3DState s,
    ref const GpuDirLight dirLight,
    bool dirEnabled,
    float shadowBias,
    scope const(GpuPointLight)[] points,
    scope const(GpuSpotLight)[] spots,
    scope ShadowMap* dirShadow,
    scope PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pointShadows,
    scope SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spotShadows) @trusted
{
    s.frameData.shadowBias = shadowBias;
    s.frameData.dirEnabled = dirEnabled ? 1 : 0;
    s.debugCascades = dirLight.debugCascades;
    if (s.debugCascades) s.frameData.debugFlags |= 1u;
    else s.frameData.debugFlags &= ~1u;

    if (dirEnabled) {
        immutable d = dirLight.direction.normalized();
        s.frameData.dirLight.direction = [d.x, d.y, d.z];
        s.frameData.dirLight.color = [
            dirLight.color.x, dirLight.color.y, dirLight.color.z
        ];
        s.frameData.dirLight.intensity = dirLight.intensity;
        s.frameData.dirLight.viewProj = dirLight.viewProj.m;
        immutable wantDirShadow = dirLight.castShadows && dirShadow !is null;
        s.frameData.dirLight.castShadows = wantDirShadow ? 1 : 0;
        if (dirLight.castShadows && dirShadow is null)
            warn("Directional castShadows requested but no ShadowMap provided");
    }
    applyCascadeUniforms(s, s.cascadesPending && dirShadow !is null);

    immutable uint pc = points.length > MAX_POINT_LIGHTS
        ? MAX_POINT_LIGHTS : cast(uint) points.length;
    if (points.length > MAX_POINT_LIGHTS)
        warn("Point light buffer overflow: ", points.length, " > ", MAX_POINT_LIGHTS);
    s.frameData.pointCount = pc;
    s.pointLightsStaging.clear();

    WGPUTextureView[MAX_POINT_SHADOW_CASTERS] boundPoints = [
        s.defaultShadowCubeView, s.defaultShadowCubeView,
        s.defaultShadowCubeView, s.defaultShadowCubeView,
    ];
    uint pointShadowUsed = 0;
    foreach (i; 0 .. pc) {
        immutable pl = points[i];
        GpuPointLightUbo gpu;
        gpu.position = [pl.position.x, pl.position.y, pl.position.z];
        gpu.range = pl.range;
        gpu.color = [pl.color.x, pl.color.y, pl.color.z];
        gpu.intensity = pl.intensity;
        gpu.attenuation = pl.attenuation;
        gpu.shadowSlot = -1;
        if (pl.castShadows) {
            if (pointShadowUsed >= MAX_POINT_SHADOW_CASTERS
                || pointShadows[pointShadowUsed] is null) {
                warn("Point shadow caster budget exceeded (MAX_POINT_SHADOW_CASTERS=",
                     MAX_POINT_SHADOW_CASTERS, "); light ", i, " stays unshadowed");
            } else {
                gpu.shadowSlot = cast(int) pointShadowUsed;
                boundPoints[pointShadowUsed] = pointShadows[pointShadowUsed].cubeView;
                pointShadowUsed++;
            }
        }
        s.pointLightsStaging.put(gpu);
    }

    immutable uint sc = spots.length > MAX_SPOT_LIGHTS
        ? MAX_SPOT_LIGHTS : cast(uint) spots.length;
    if (spots.length > MAX_SPOT_LIGHTS)
        warn("Spot light buffer overflow: ", spots.length, " > ", MAX_SPOT_LIGHTS);
    s.frameData.spotCount = sc;
    s.spotLightsStaging.clear();

    WGPUTextureView[MAX_SPOT_SHADOW_CASTERS] boundSpots = [
        s.defaultShadow2dView, s.defaultShadow2dView,
    ];
    uint spotShadowUsed = 0;
    foreach (i; 0 .. sc) {
        immutable sl = spots[i];
        int sSlot = -1;
        if (sl.castShadows) {
            if (spotShadowUsed >= MAX_SPOT_SHADOW_CASTERS
                || spotShadows[spotShadowUsed] is null) {
                warn("Spot shadow caster budget exceeded (MAX_SPOT_SHADOW_CASTERS=",
                     MAX_SPOT_SHADOW_CASTERS, "); light ", i, " stays unshadowed");
            } else {
                sSlot = cast(int) spotShadowUsed;
                boundSpots[spotShadowUsed] = spotShadows[spotShadowUsed].depthView;
                spotShadowUsed++;
            }
        }
        s.spotLightsStaging.put(packSpotLightUbo(sl, sSlot));
    }

    ensureLocalLightStorageUploaded(s);

    auto dirView = (dirShadow !is null) ? dirShadow.arrayView : s.defaultShadowArrayView;
    auto sampler = s.defaultShadowSampler;
    if (dirShadow !is null)
        sampler = dirShadow.comparisonSampler;
    else if (pointShadowUsed > 0)
        sampler = pointShadows[0].comparisonSampler;
    else if (spotShadowUsed > 0)
        sampler = spotShadows[0].comparisonSampler;

    rebuildFrameBindGroup(
        s,
        sampler, dirView,
        boundPoints[0], boundPoints[1], boundPoints[2], boundPoints[3],
        boundSpots[0], boundSpots[1],
        s.defaultSceneColorView, s.defaultShadow2dView);
}

package(engine.scene) void applyCascadeUniforms(ref Scene3DState s, bool useCascades) nothrow @nogc {
    if (!useCascades || s.cascadeSet.count == 0) {
        s.frameData.cascadeParams[0] = 0;
        return;
    }
    immutable n = s.cascadeSet.count;
    foreach (i; 0 .. MAX_CASCADES) {
        immutable k = i < n ? i : n - 1;
        s.frameData.cascadeViewProj[i] = s.cascadeSet.viewProj[k].m;
        s.frameData.cascadeSplits[i] = s.cascadeSet.splitFar[k];
        s.frameData.cascadeTexel[i] = [s.cascadeSet.texelWorld[k],
            s.cascadeSet.depthRange[k] > 0 ? 1.0f / s.cascadeSet.depthRange[k] : 0.0f, 0, 0];
    }
    s.frameData.cascadeParams = [cast(float) n, s.cascadeBlend, s.cascadeSet.fadeStart, s.cascadeSet.fadeEnd];
    s.frameData.dirLight.viewProj = s.cascadeSet.viewProj[0].m;
}

package(engine.scene) void setLighting(ref Scene3DState s, Vec3 lightDir, Mat4 lightVP, ref ShadowMap shadow,
                                       float bias = 0.0004f) @trusted {
    LightSet ls;
    ls.dirEnabled = true;
    ls.dir.direction = lightDir;
    ls.dir.viewProj = lightVP;
    ls.dir.color = Vec3(1.0f, 0.98f, 0.92f);
    ls.dir.intensity = 3.5f;
    ls.dir.castShadows = true;
    ls.shadowBias = bias;
    ls.pointCount = 0;
    ls.spotCount = 0;
    PointShadowMap*[MAX_POINT_SHADOW_CASTERS] pts;
    SpotShadowMap*[MAX_SPOT_SHADOW_CASTERS] spts;
    s.cascadesPending = false;
    setLightsSlices(s, ls.dir, ls.dirEnabled, ls.shadowBias,
        ls.points[0 .. 0], ls.spots[0 .. 0], &shadow, pts, spts);
}

package(engine.scene) void setSkyEnabled(ref Scene3DState s, bool enabled) @trusted {
    s.skyEnabled = enabled;
    if (enabled && !s.sky.valid) s.sky = SkyRenderer.create(s.device, s.pipeline.frameBindGroupLayout);
}

package(engine.scene) void setSkyState(ref Scene3DState s, Vec3 moonDir, float moonIntensity, float starIntensity,
                                       float exposure = 1.0f) nothrow @nogc {
    immutable m = moonDir.normalized();
    s.frameData.moonDir = [m.x, m.y, m.z, moonIntensity > 0 ? moonIntensity : 0];
    s.frameData.skyParams[0] = starIntensity > 0 ? starIntensity : 0;
    s.frameData.skyParams[1] = exposure > 0 ? exposure : 0;
}

package(engine.scene) void setSkySun(ref Scene3DState s, Vec3 sunDir, Vec3 sunColor) nothrow @nogc {
    immutable d = sunDir.normalized();
    s.frameData.skySunDir = [d.x, d.y, d.z, 1];
    s.frameData.skySunColor = [sunColor.x, sunColor.y, sunColor.z, 0];
}

package(engine.scene) void setSsr(ref Scene3DState s, bool enabled, float maxDistance = 16.0f, float thickness = 0.35f, float intensity = 1.0f) nothrow @nogc {
    s.frameData.ssrParams = [
        enabled ? 1.0f : 0.0f,
        maxDistance > 1.0f ? maxDistance : 1.0f,
        thickness > 0.01f ? thickness : 0.01f,
        intensity > 0.0f ? intensity : 0.0f,
    ];
}

package(engine.scene) void setReflectionProbes(ref Scene3DState s, scope const(ReflectionProbe)[] probes) nothrow @nogc {
    uint count = 0;
    foreach (ref const p; probes) {
        if (count >= MAX_REFLECTION_PROBES) break;
        if (p.enabled == 0 || p.intensity <= 0.0f) continue;
        immutable float rad = p.radius > 0.01f ? p.radius : 0.01f;
        auto gpu = &s.frameData.probes[count];
        gpu.posRadius = [p.position.x, p.position.y, p.position.z, p.boxProjection != 0 ? rad : -rad];
        gpu.boxBlend = [
            p.boxExtents.x > 0.01f ? p.boxExtents.x : 0.01f,
            p.boxExtents.y > 0.01f ? p.boxExtents.y : 0.01f,
            p.boxExtents.z > 0.01f ? p.boxExtents.z : 0.01f,
            p.blendDistance > 0.001f ? p.blendDistance : 0.001f,
        ];
        gpu.tintIntensity = [p.tint[0], p.tint[1], p.tint[2], p.intensity];
        count++;
    }
    s.frameData.probeCount = count;
}

package(engine.scene) void setWeather(ref Scene3DState s, float wetness, float rain, float clouds) nothrow @nogc {
    static float sat(float v) pure nothrow @nogc { return v < 0 ? 0 : (v > 1 ? 1 : v); }
    s.frameData.globalWetness = sat(wetness);
    s.frameData.rainIntensity = sat(rain);
    s.frameData.cloudCoverage = sat(clouds);
}

package(engine.scene) void addShadowCasterHook(ref Scene3DState s, ShadowCasterHook hook) nothrow @nogc {
    if (s.shadowHookCount >= MAX_SHADOW_HOOKS) {
        warn("Scene3DTextured: shadow caster hook table full");
        return;
    }
    s.shadowHooks[s.shadowHookCount++] = hook;
}

package(engine.scene) void addOpaqueHook(ref Scene3DState s, OpaqueDrawHook hook) nothrow @nogc {
    if (s.opaqueHookCount >= MAX_SHADOW_HOOKS) {
        warn("Scene3DTextured: opaque hook table full");
        return;
    }
    s.opaqueHooks[s.opaqueHookCount++] = hook;
}

package(engine.scene) void addTransparentHook(ref Scene3DState s, OpaqueDrawHook hook) nothrow @nogc {
    if (s.transparentHookCount >= MAX_SHADOW_HOOKS) {
        warn("Scene3DTextured: transparent hook table full");
        return;
    }
    s.transparentHooks[s.transparentHookCount++] = hook;
}

package(engine.scene) void addPostOpaqueHook(ref Scene3DState s, OpaqueDrawHook hook) nothrow @nogc {
    if (s.postOpaqueHookCount >= MAX_SHADOW_HOOKS) {
        warn("Scene3DTextured: post-opaque hook table full");
        return;
    }
    s.postOpaqueHooks[s.postOpaqueHookCount++] = hook;
}
