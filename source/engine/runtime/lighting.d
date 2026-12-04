/// Runtime scene lighting settings, light/shadow budgets, direction helpers, and ECS → LightSet packing.
module engine.runtime.lighting;

import engine.core.log : warn;
import engine.ecs.store : EntityId, noEntity;
import engine.gpu.shadow : directionalLightVP, spotLightVPFromCone;
import engine.math.quat : Quat;
import engine.math.vec : Vec3;
import engine.runtime.components : worldPosition;
import engine.scene.atmosphere : FogSettings;
import engine.scene.graph : Transform;
import engine.scene.lighting_presets : LightingPreset, lightingPresetByName;
import engine.scene.light :
    GpuDirLight, GpuPointLight, GpuSpotLight, Light, LightList, LightSet, LightType,
    MAX_DIR_LIGHTS, MAX_DIR_SHADOW_CASTERS, MAX_POINT_LIGHTS,
    MAX_POINT_SHADOW_CASTERS, MAX_SPOT_LIGHTS, MAX_SPOT_SHADOW_CASTERS;

@safe:

// ---------------------------------------------------------------------------
// IBL / scene settings (global — not a Light component)
// ---------------------------------------------------------------------------

/// Procedural IBL look presets.
enum IblPreset : uint {
    defaultSky = 0,
    studio     = 1,
    outdoor    = 2,
    dusk       = 3,
    night      = 4,
}

/// Scene-level lighting settings shared by runtime rendering and editor panels.
struct SceneLightSettings {
    IblPreset iblPreset = IblPreset.defaultSky;
    float iblIntensity = 1.0f;
    /// Ortho half-extent used when packing directional shadow VPs / gizmos
    /// (fixed shadow map, i.e. `shadowCascades == 0`).
    float dirShadowRadius = 14.0f;
    Vec3 dirShadowCenter = Vec3(0, 1, 0);
    /// Directional shadow cascades (0 = one fixed map around `dirShadowCenter`).
    uint shadowCascades = 4;
    /// View distance covered by the cascades.
    float shadowDistance = 150.0f;
    /// Tint each cascade in the viewport.
    bool debugCascades = false;
    /// Atmospheric height fog (saved in `settings.fog` when enabled).
    FogSettings fog;
    /// Optional named lighting preset (`day_clear`, `golden_hour`, `overcast`, `night_moon`, `studio_neutral`).
    bool hasLightingPreset = false;
    LightingPreset activeLightingPreset;
    char[32] lightingPresetNameBuf = 0;
    ubyte lightingPresetNameLen = 0;

    /// Active lighting preset name, or empty slice if none.
    const(char)[] lightingPresetName() const return pure nothrow @nogc {
        return lightingPresetNameBuf[0 .. lightingPresetNameLen];
    }
}

/// Apply a named `LightingPreset` (`day_clear`, `golden_hour`, `overcast`, `night_moon`, `studio_neutral`).
bool applyLightingPreset(ref SceneLightSettings settings, scope const(char)[] name) pure nothrow @nogc {
    LightingPreset preset;
    if (!lightingPresetByName(name, preset))
        return false;
    applyLightingPreset(settings, preset, name);
    return true;
}

/// Apply an explicit `LightingPreset` into `settings` (`@nogc pure nothrow`).
void applyLightingPreset(
    ref SceneLightSettings settings,
    ref const LightingPreset preset,
    scope const(char)[] name = ""
) pure nothrow @nogc {
    settings.hasLightingPreset = true;
    settings.activeLightingPreset = preset;
    settings.fog = preset.fog;
    settings.iblIntensity = preset.iblIntensity;
    if (name == "golden_hour")
        settings.iblPreset = IblPreset.dusk;
    else if (name == "night_moon")
        settings.iblPreset = IblPreset.night;
    else if (name == "studio_neutral")
        settings.iblPreset = IblPreset.studio;
    else if (name == "day_clear")
        settings.iblPreset = IblPreset.outdoor;
    else
        settings.iblPreset = IblPreset.defaultSky;

    immutable n = name.length > settings.lightingPresetNameBuf.length
        ? settings.lightingPresetNameBuf.length
        : name.length;
    if (n > 0)
        settings.lightingPresetNameBuf[0 .. n] = name[0 .. n];
    settings.lightingPresetNameLen = cast(ubyte) n;
}

/// Copy the scene cascade settings into a directional light.
void applyCascadeSettings(ref GpuDirLight d, ref const SceneLightSettings settings) pure nothrow @nogc {
    d.cascades.count = settings.shadowCascades;
    d.cascades.maxDistance = settings.shadowDistance;
    d.debugCascades = settings.debugCascades;
}

// ---------------------------------------------------------------------------
// Budget counting
// ---------------------------------------------------------------------------

/// Live counts of lights / shadow casters in the world.
struct LightBudgetCounts {
    uint dir;
    uint point;
    uint spot;
    uint dirShadows;
    uint pointShadows;
    uint spotShadows;
}

/// Count lights of each type. Pass `exclude` to ignore an entity (type change).
LightBudgetCounts countLightBudgets(W)(ref W world, EntityId exclude = noEntity)
        nothrow @nogc {
    LightBudgetCounts c;
    foreach (id; world.query!(Light)()) {
        if (!world.alive(id) || id == exclude) continue;
        immutable light = world.get!Light(id);
        final switch (light.type) {
            case LightType.directional:
                c.dir++;
                if (light.castShadows) c.dirShadows++;
                break;
            case LightType.point:
                c.point++;
                if (light.castShadows) c.pointShadows++;
                break;
            case LightType.spot:
                c.spot++;
                if (light.castShadows) c.spotShadows++;
                break;
        }
    }
    return c;
}

/// True if a new light of `type` fits in the UBO slot budget.
bool canSpawnLightType(W)(ref W world, LightType type) nothrow @nogc {
    immutable c = countLightBudgets(world);
    final switch (type) {
        case LightType.directional: return c.dir < MAX_DIR_LIGHTS;
        case LightType.point:       return c.point < MAX_POINT_LIGHTS;
        case LightType.spot:        return c.spot < MAX_SPOT_LIGHTS;
    }
}

/// True if any light type still has a free UBO slot.
bool canSpawnAnyLight(W)(ref W world) nothrow @nogc {
    immutable c = countLightBudgets(world);
    return c.dir < MAX_DIR_LIGHTS
        || c.point < MAX_POINT_LIGHTS
        || c.spot < MAX_SPOT_LIGHTS;
}

/// Pick a default Light for spawn: prefer free dir, then point, then spot.
Light defaultLightForSpawn(W)(ref W world) nothrow @nogc {
    immutable c = countLightBudgets(world);
    Light light;
    if (c.dir < MAX_DIR_LIGHTS) {
        light.type = LightType.directional;
        light.intensity = 2.5f;
        light.castShadows = c.dirShadows < MAX_DIR_SHADOW_CASTERS ? 1 : 0;
        return light;
    }
    if (c.point < MAX_POINT_LIGHTS) {
        light.type = LightType.point;
        light.intensity = 8.0f;
        light.range = 12.0f;
        light.castShadows = c.pointShadows < MAX_POINT_SHADOW_CASTERS ? 1 : 0;
        return light;
    }
    light.type = LightType.spot;
    light.intensity = 12.0f;
    light.range = 16.0f;
    light.innerConeDeg = 15.0f;
    light.outerConeDeg = 25.0f;
    light.castShadows = c.spotShadows < MAX_SPOT_SHADOW_CASTERS ? 1 : 0;
    return light;
}

/// True if enabling `castShadows` on `type` fits the caster budget
/// (counts exclude `exclude`, typically the entity being edited).
bool canEnableCastShadows(W)(ref W world, LightType type, EntityId exclude = noEntity)
        nothrow @nogc {
    immutable c = countLightBudgets(world, exclude);
    final switch (type) {
        case LightType.directional: return c.dirShadows < MAX_DIR_SHADOW_CASTERS;
        case LightType.point:       return c.pointShadows < MAX_POINT_SHADOW_CASTERS;
        case LightType.spot:        return c.spotShadows < MAX_SPOT_SHADOW_CASTERS;
    }
}

/// True if changing `exclude`'s type to `newType` still fits UBO caps.
bool canChangeLightType(W)(ref W world, EntityId exclude, LightType newType) nothrow @nogc {
    if (exclude != noEntity && world.alive(exclude) && world.has!Light(exclude)) {
        if (world.get!Light(exclude).type == newType)
            return true;
    }
    return canSpawnLightTypeCountingExclude(world, newType, exclude);
}

private bool canSpawnLightTypeCountingExclude(W)(
    ref W world, LightType type, EntityId exclude
) nothrow @nogc {
    immutable c = countLightBudgets(world, exclude);
    final switch (type) {
        case LightType.directional: return c.dir < MAX_DIR_LIGHTS;
        case LightType.point:       return c.point < MAX_POINT_LIGHTS;
        case LightType.spot:        return c.spot < MAX_SPOT_LIGHTS;
    }
}

/// Apply `castShadows` request; if over budget, leave off and return false.
bool trySetCastShadows(W)(
    ref W world,
    EntityId id,
    ref Light light,
    bool want
) nothrow @nogc {
    if (!want) {
        light.castShadows = 0;
        return true;
    }
    if (!canEnableCastShadows(world, light.type, id)) {
        light.castShadows = 0;
        warn("Light castShadows blocked: shadow caster budget full");
        return false;
    }
    light.castShadows = 1;
    return true;
}

// ---------------------------------------------------------------------------
// Direction helpers (Transform local -Y = ray into scene)
// ---------------------------------------------------------------------------

/// Illumination ray direction (light → scene). Local −Y.
Vec3 lightRayDirection(Quat rotation) {
    return rotation.rotate(Vec3(0, -1, 0)).normalized();
}

/// Shading L vector for directional lights (surface → light).
Vec3 lightShadingDirection(Quat rotation) {
    return -lightRayDirection(rotation);
}

Vec3 lightRayDirection(ref const Transform t) {
    return lightRayDirection(t.rotation);
}

// ---------------------------------------------------------------------------
// Pack ECS → LightSet
// ---------------------------------------------------------------------------

/// Pack world lights into a `LightSet` for `Scene3DTextured.setLights`.
/// UBO overflow lights are skipped. Shadow flags that exceed caster budgets
/// are cleared in the packed set (ECS component unchanged — call
/// `reconcileShadowBudgets` to write back warnings).
LightSet packLightsFromWorld(W)(
    ref W world,
    ref const SceneLightSettings settings
) {
    LightSet set;
    set.dirEnabled = false;
    set.pointCount = 0;
    set.spotCount = 0;
    set.shadowBias = 0.0004f;

    uint dirShadows = 0, pointShadows = 0, spotShadows = 0;

    foreach (id; world.query!(Light)()) {
        if (!world.alive(id) || !world.has!Transform(id)) continue;
        immutable light = world.get!Light(id);
        immutable t = world.get!Transform(id);
        immutable pos = worldPosition(world, id);
        immutable ray = lightRayDirection(t);
        immutable col = Vec3(light.color[0], light.color[1], light.color[2]);

        final switch (light.type) {
            case LightType.directional: {
                if (set.dirEnabled) break; // UBO: only first dir
                GpuDirLight d;
                d.direction = -ray;
                d.color = col;
                d.intensity = light.intensity;
                immutable radius = light.range > 0.1f ? light.range : settings.dirShadowRadius;
                d.viewProj = directionalLightVP(d.direction, settings.dirShadowCenter, radius);
                applyCascadeSettings(d, settings);
                d.castShadows = light.castShadows != 0
                    && dirShadows < MAX_DIR_SHADOW_CASTERS;
                if (d.castShadows) dirShadows++;
                set.dir = d;
                set.dirEnabled = true;
                break;
            }
            case LightType.point: {
                if (set.pointCount >= set.points.length) break;
                GpuPointLight p;
                p.position = pos;
                p.color = col;
                p.intensity = light.intensity;
                p.range = light.range;
                p.castShadows = light.castShadows != 0
                    && pointShadows < MAX_POINT_SHADOW_CASTERS;
                if (p.castShadows) pointShadows++;
                set.points[set.pointCount++] = p;
                break;
            }
            case LightType.spot: {
                if (set.spotCount >= set.spots.length) break;
                GpuSpotLight s;
                s.position = pos;
                s.direction = ray;
                s.color = col;
                s.intensity = light.intensity;
                s.range = light.range;
                s.innerConeDeg = light.innerConeDeg;
                s.outerConeDeg = light.outerConeDeg;
                s.viewProj = spotLightVPFromCone(
                    pos, ray, light.outerConeDeg, 0.1f, light.range > 0.1f ? light.range : 25.0f);
                s.castShadows = light.castShadows != 0
                    && spotShadows < MAX_SPOT_SHADOW_CASTERS;
                if (s.castShadows) spotShadows++;
                set.spots[set.spotCount++] = s;
                break;
            }
        }
    }
    return set;
}

/// Zero-GC overload packing up to `MAX_POINT_LIGHTS` (1024) and `MAX_SPOT_LIGHTS` (256)
/// from ECS into a reusable `PodBuffer`-backed `LightList`.
void packLightsFromWorld(W)(
    ref W world,
    ref const SceneLightSettings settings,
    ref LightList dst
) {
    dst.clear();

    uint dirShadows = 0, pointShadows = 0, spotShadows = 0;

    foreach (id; world.query!(Light)()) {
        if (!world.alive(id) || !world.has!Transform(id)) continue;
        immutable light = world.get!Light(id);
        immutable t = world.get!Transform(id);
        immutable pos = worldPosition(world, id);
        immutable ray = lightRayDirection(t);
        immutable col = Vec3(light.color[0], light.color[1], light.color[2]);

        final switch (light.type) {
            case LightType.directional: {
                if (dst.dirEnabled) break;
                GpuDirLight d;
                d.direction = -ray;
                d.color = col;
                d.intensity = light.intensity;
                immutable radius = light.range > 0.1f ? light.range : settings.dirShadowRadius;
                d.viewProj = directionalLightVP(d.direction, settings.dirShadowCenter, radius);
                applyCascadeSettings(d, settings);
                d.castShadows = light.castShadows != 0
                    && dirShadows < MAX_DIR_SHADOW_CASTERS;
                if (d.castShadows) dirShadows++;
                dst.dir = d;
                dst.dirEnabled = true;
                break;
            }
            case LightType.point: {
                if (dst.points.length >= MAX_POINT_LIGHTS) break;
                GpuPointLight p;
                p.position = pos;
                p.color = col;
                p.intensity = light.intensity;
                p.range = light.range;
                p.castShadows = light.castShadows != 0
                    && pointShadows < MAX_POINT_SHADOW_CASTERS;
                if (p.castShadows) pointShadows++;
                dst.addPoint(p);
                break;
            }
            case LightType.spot: {
                if (dst.spots.length >= MAX_SPOT_LIGHTS) break;
                GpuSpotLight s;
                s.position = pos;
                s.direction = ray;
                s.color = col;
                s.intensity = light.intensity;
                s.range = light.range;
                s.innerConeDeg = light.innerConeDeg;
                s.outerConeDeg = light.outerConeDeg;
                s.viewProj = spotLightVPFromCone(
                    pos, ray, light.outerConeDeg, 0.1f, light.range > 0.1f ? light.range : 25.0f);
                s.castShadows = light.castShadows != 0
                    && spotShadows < MAX_SPOT_SHADOW_CASTERS;
                if (s.castShadows) spotShadows++;
                dst.addSpot(s);
                break;
            }
        }
    }
}

/// Clear `castShadows` on lights that exceed caster budgets (stable entity order).
/// Returns number of lights demoted. Logs once per demotion.
uint reconcileShadowBudgets(W)(ref W world) {
    uint dirS, pointS, spotS;
    uint demoted = 0;
    foreach (id; world.query!(Light)()) {
        if (!world.alive(id)) continue;
        auto light = world.get!Light(id);
        if (light.castShadows == 0) continue;

        bool ok = false;
        final switch (light.type) {
            case LightType.directional:
                ok = dirS < MAX_DIR_SHADOW_CASTERS;
                if (ok) dirS++;
                break;
            case LightType.point:
                ok = pointS < MAX_POINT_SHADOW_CASTERS;
                if (ok) pointS++;
                break;
            case LightType.spot:
                ok = spotS < MAX_SPOT_SHADOW_CASTERS;
                if (ok) spotS++;
                break;
        }
        if (!ok) {
            light.castShadows = 0;
            world.set(id, light);
            demoted++;
            warn("Light castShadows cleared: shadow caster budget exceeded");
        }
    }
    return demoted;
}

@safe unittest {
    import engine.runtime.components : RuntimeWorld;

    RuntimeWorld world;
    SceneLightSettings settings;

    assert(canSpawnAnyLight(world));

    auto a = world.spawn();
    world.set(a, Transform(Vec3(0, 2, 0)));
    world.set(a, defaultLightForSpawn(world));
    assert(world.has!Light(a));
    assert(world.has!Transform(a));

    // Fill directional slot — second dir spawn must fail via canSpawn.
    assert(!canSpawnLightType(world, LightType.directional));

    auto b = world.spawn();
    Light point = Light.init;
    point.type = LightType.point;
    world.set(b, Transform(Vec3(1, 2, 0)));
    world.set(b, point);

    auto counts = countLightBudgets(world);
    assert(counts.dir == 1);
    assert(counts.point == 1);

    auto la = world.get!Light(a);
    assert(trySetCastShadows(world, a, la, true));
    world.set(a, la);

    auto packed = packLightsFromWorld(world, settings);
    assert(packed.dirEnabled);
    assert(packed.pointCount == 1);
}
