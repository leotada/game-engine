/// Named single-call lighting, sky, fog, and IBL presets (`day_clear`,
/// `golden_hour`, `overcast`, `night_moon`, `studio_neutral`).
///
/// Pure-CPU POD module so both `GameApp` / `Scene3DTextured` and link-free
/// CLI tools (`df asset presets`, `validateScene`) share one source of truth.
module engine.scene.lighting_presets;

import engine.core.pod : isPod;
import engine.math.vec : Vec3;
import engine.scene.atmosphere : FogSettings;
import engine.scene.light : GpuPointLight, LightSet;

@safe:

/// Complete POD lighting, fog, sky, and gradient-IBL preset.
struct LightingPreset {
    LightSet lights;
    FogSettings fog;
    float[3] skyZenith = [0.18f, 0.42f, 0.85f];
    float[3] skyHorizon = [0.68f, 0.80f, 0.94f];
    float[3] skyGround = [0.16f, 0.14f, 0.12f];
    float iblIntensity = 1.0f;
    float[4] clearColor = [0.18f, 0.36f, 0.68f, 1.0f];
    float skyExposure = 1.0f;
    float moonIntensity = 0.0f;
    float starIntensity = 0.0f;
    Vec3 moonDir = Vec3(-0.35f, 0.55f, -0.45f);
    bool enableSky = true;
}
static assert(isPod!LightingPreset);

/// Metadata and preset payload (POD, zero GC pointers).
struct LightingPresetInfo {
    char[24] nameBuf = 0;
    ubyte nameLen = 0;
    char[64] summaryBuf = 0;
    ubyte summaryLen = 0;
    LightingPreset preset;

    const(char)[] name() const return pure nothrow @nogc {
        return nameBuf[0 .. nameLen];
    }

    const(char)[] summary() const return pure nothrow @nogc {
        return summaryBuf[0 .. summaryLen];
    }
}
static assert(isPod!LightingPresetInfo);

private LightingPresetInfo makeLightingInfo(string n, string s, LightingPreset p) pure nothrow @nogc {
    LightingPresetInfo info;
    assert(n.length <= info.nameBuf.length);
    assert(s.length <= info.summaryBuf.length);
    info.nameBuf[0 .. n.length] = n[];
    info.nameLen = cast(ubyte) n.length;
    info.summaryBuf[0 .. s.length] = s[];
    info.summaryLen = cast(ubyte) s.length;
    info.preset = p;
    return info;
}

private LightingPreset makeDayClear() pure nothrow @nogc {
    LightingPreset p;
    p.lights.dirEnabled = true;
    p.lights.dir.direction = Vec3(0.40f, 0.85f, 0.34f).normalized();
    p.lights.dir.color = Vec3(1.0f, 0.97f, 0.91f);
    p.lights.dir.intensity = 3.2f;
    p.lights.dir.castShadows = true;
    p.lights.shadowBias = 0.0004f;

    p.fog.enabled = true;
    p.fog.color = Vec3(0.64f, 0.76f, 0.90f);
    p.fog.density = 0.0012f;
    p.fog.heightFalloff = 0.015f;
    p.fog.startDistance = 12.0f;
    p.fog.maxOpacity = 0.75f;
    p.fog.sunColor = Vec3(1.0f, 0.92f, 0.76f);
    p.fog.sunPower = 8.0f;

    p.skyZenith = [0.16f, 0.42f, 0.86f];
    p.skyHorizon = [0.68f, 0.82f, 0.95f];
    p.skyGround = [0.22f, 0.20f, 0.17f];
    p.iblIntensity = 1.0f;
    p.clearColor = [0.22f, 0.46f, 0.78f, 1.0f];
    p.skyExposure = 1.0f;
    p.enableSky = true;
    return p;
}

private LightingPreset makeGoldenHour() pure nothrow @nogc {
    LightingPreset p;
    p.lights.dirEnabled = true;
    p.lights.dir.direction = Vec3(0.76f, 0.24f, 0.60f).normalized();
    p.lights.dir.color = Vec3(1.0f, 0.64f, 0.32f);
    p.lights.dir.intensity = 3.0f;
    p.lights.dir.castShadows = true;
    p.lights.shadowBias = 0.0004f;

    p.fog.enabled = true;
    p.fog.color = Vec3(0.78f, 0.56f, 0.42f);
    p.fog.density = 0.0022f;
    p.fog.heightFalloff = 0.025f;
    p.fog.startDistance = 6.0f;
    p.fog.maxOpacity = 0.85f;
    p.fog.sunColor = Vec3(1.0f, 0.66f, 0.30f);
    p.fog.sunPower = 12.0f;

    p.skyZenith = [0.14f, 0.22f, 0.46f];
    p.skyHorizon = [0.95f, 0.58f, 0.32f];
    p.skyGround = [0.18f, 0.12f, 0.09f];
    p.iblIntensity = 0.95f;
    p.clearColor = [0.46f, 0.31f, 0.26f, 1.0f];
    p.skyExposure = 1.05f;
    p.enableSky = true;
    return p;
}

private LightingPreset makeOvercast() pure nothrow @nogc {
    LightingPreset p;
    p.lights.dirEnabled = true;
    p.lights.dir.direction = Vec3(0.25f, 0.92f, 0.29f).normalized();
    p.lights.dir.color = Vec3(0.84f, 0.89f, 0.96f);
    p.lights.dir.intensity = 1.55f;
    p.lights.dir.castShadows = true;
    p.lights.shadowBias = 0.0005f;

    p.fog.enabled = true;
    p.fog.color = Vec3(0.56f, 0.60f, 0.66f);
    p.fog.density = 0.0045f;
    p.fog.heightFalloff = 0.01f;
    p.fog.startDistance = 4.0f;
    p.fog.maxOpacity = 0.85f;
    p.fog.sunColor = Vec3(0.78f, 0.82f, 0.88f);
    p.fog.sunPower = 2.0f;

    p.skyZenith = [0.36f, 0.41f, 0.48f];
    p.skyHorizon = [0.64f, 0.68f, 0.72f];
    p.skyGround = [0.16f, 0.16f, 0.16f];
    p.iblIntensity = 1.15f;
    p.clearColor = [0.45f, 0.49f, 0.54f, 1.0f];
    p.skyExposure = 0.9f;
    p.enableSky = true;
    return p;
}

private LightingPreset makeNightMoon() pure nothrow @nogc {
    LightingPreset p;
    p.lights.dirEnabled = true;
    p.lights.dir.direction = Vec3(-0.35f, 0.58f, -0.45f).normalized();
    p.lights.dir.color = Vec3(0.54f, 0.66f, 0.95f);
    p.lights.dir.intensity = 0.55f;
    p.lights.dir.castShadows = true;
    p.lights.shadowBias = 0.0005f;

    p.fog.enabled = true;
    p.fog.color = Vec3(0.035f, 0.055f, 0.11f);
    p.fog.density = 0.0032f;
    p.fog.heightFalloff = 0.02f;
    p.fog.startDistance = 4.0f;
    p.fog.maxOpacity = 0.90f;
    p.fog.sunColor = Vec3(0.45f, 0.58f, 0.88f);
    p.fog.sunPower = 4.0f;

    p.skyZenith = [0.015f, 0.025f, 0.065f];
    p.skyHorizon = [0.055f, 0.085f, 0.17f];
    p.skyGround = [0.015f, 0.015f, 0.025f];
    p.iblIntensity = 0.42f;
    p.clearColor = [0.02f, 0.03f, 0.07f, 1.0f];
    p.skyExposure = 0.65f;
    p.moonDir = p.lights.dir.direction;
    p.moonIntensity = 1.0f;
    p.starIntensity = 0.85f;
    p.enableSky = true;
    return p;
}

private LightingPreset makeStudioNeutral() pure nothrow @nogc {
    LightingPreset p;
    p.lights.dirEnabled = true;
    p.lights.dir.direction = Vec3(0.45f, 0.78f, 0.42f).normalized();
    p.lights.dir.color = Vec3(1.0f, 0.99f, 0.97f);
    p.lights.dir.intensity = 2.4f;
    p.lights.dir.castShadows = true;
    p.lights.shadowBias = 0.0004f;

    // Soft cool rim/fill point lights for clean 3-point material readability.
    GpuPointLight fill;
    fill.position = Vec3(-6.0f, 3.5f, 4.0f);
    fill.color = Vec3(0.76f, 0.84f, 1.0f);
    fill.intensity = 18.0f;
    fill.range = 24.0f;
    p.lights.points[0] = fill;

    GpuPointLight rim;
    rim.position = Vec3(4.0f, 4.0f, -6.0f);
    rim.color = Vec3(1.0f, 0.92f, 0.82f);
    rim.intensity = 14.0f;
    rim.range = 24.0f;
    p.lights.points[1] = rim;
    p.lights.pointCount = 2;

    p.fog.enabled = false;
    p.skyZenith = [0.42f, 0.44f, 0.47f];
    p.skyHorizon = [0.28f, 0.30f, 0.33f];
    p.skyGround = [0.14f, 0.14f, 0.15f];
    p.iblIntensity = 0.95f;
    p.clearColor = [0.14f, 0.15f, 0.17f, 1.0f];
    p.skyExposure = 1.0f;
    p.enableSky = false;
    return p;
}

private immutable LightingPresetInfo[5] lightingPresetCatalog = [
    makeLightingInfo("day_clear",      "Crisp midday sun, azure sky, subtle distance haze",      makeDayClear()),
    makeLightingInfo("golden_hour",    "Low warm amber sun, sunset horizon, warm fog",           makeGoldenHour()),
    makeLightingInfo("overcast",       "Soft cool diffused sky light and misty horizon",         makeOvercast()),
    makeLightingInfo("night_moon",     "Cool moonlight, deep indigo sky, stars, night fog",      makeNightMoon()),
    makeLightingInfo("studio_neutral", "Neutral 3-point studio lookdev lighting without fog",    makeStudioNeutral()),
];

private immutable string[5] lightingPresetNameList = [
    "day_clear",
    "golden_hour",
    "overcast",
    "night_moon",
    "studio_neutral",
];

/// Look up a named lighting preset (`@nogc pure nothrow`).
bool lightingPresetByName(scope const(char)[] name, out LightingPreset outPreset) pure nothrow @nogc {
    foreach (ref entry; lightingPresetCatalog) {
        if (entry.name() == name) {
            outPreset = entry.preset;
            return true;
        }
    }
    return false;
}

/// Ordered list of all built-in lighting preset names (`@nogc pure nothrow`).
const(string)[] lightingPresetNames() pure nothrow @nogc {
    return lightingPresetNameList[];
}

/// Full lighting preset catalog with summaries and POD payloads (`@nogc pure nothrow`).
const(LightingPresetInfo)[] allLightingPresets() pure nothrow @nogc {
    return lightingPresetCatalog[];
}

/// Apply `preset` directly to a `Scene3DTextured`-compatible scene in one call
/// (fog, IBL intensity, sky sun/state, and lights).
void applyLightingPresetToScene(S)(ref const LightingPreset preset, ref S scene) {
    scene.setFog(preset.fog);
    scene.setIblIntensity(preset.iblIntensity);
    scene.setSkyEnabled(preset.enableSky);
    if (preset.enableSky) {
        if (preset.moonIntensity > 0.0f) {
            scene.setSkySun(Vec3(0.0f, -0.5f, 0.0f), Vec3(0.0f, 0.0f, 0.0f));
        } else {
            scene.clearSkySun();
        }
        scene.setSkyState(preset.moonDir, preset.moonIntensity, preset.starIntensity, preset.skyExposure);
    }
    scene.setLights(preset.lights);
}

@("lightingPresets.catalogAndValidity")
@safe pure nothrow @nogc unittest {
    import std.math : abs, isFinite;

    immutable names = lightingPresetNames();
    immutable all = allLightingPresets();
    assert(names.length == 5);
    assert(all.length == 5);

    foreach (i, name; names) {
        assert(all[i].name() == name);
        LightingPreset p;
        assert(lightingPresetByName(name, p));
        assert(p.lights.dirEnabled);
        assert(abs(p.lights.dir.direction.length() - 1.0f) < 1e-4f);
        assert(isFinite(p.lights.dir.intensity) && p.lights.dir.intensity > 0.0f);
        assert(isFinite(p.iblIntensity) && p.iblIntensity >= 0.0f);
        assert(isFinite(p.fog.density) && p.fog.density >= 0.0f);
        assert(isFinite(p.fog.maxOpacity) && p.fog.maxOpacity >= 0.0f && p.fog.maxOpacity <= 1.0f);
        foreach (k; 0 .. 3) {
            assert(isFinite(p.skyZenith[k]) && p.skyZenith[k] >= 0.0f && p.skyZenith[k] <= 1.0f);
            assert(isFinite(p.skyHorizon[k]) && p.skyHorizon[k] >= 0.0f && p.skyHorizon[k] <= 1.0f);
            assert(isFinite(p.skyGround[k]) && p.skyGround[k] >= 0.0f && p.skyGround[k] <= 1.0f);
        }
    }

    LightingPreset missing;
    assert(!lightingPresetByName("unknown_lighting", missing));
}
