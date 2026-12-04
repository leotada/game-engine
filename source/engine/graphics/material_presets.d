/// Named OpenPBR material presets and water/stone surface helpers.
///
/// Water/stone helpers (`dryStoneParams`, `wetSurfaceParams`, `mossSurfaceParams`,
/// `submergedSurfaceParams`) expect linear albedo/normal/MR/AO texture flags.
/// Named presets (`materialPresetByName`, `materialPresetNames`) provide
/// ready-to-use untextured OpenPBR Surface v1.1 `MaterialParams` for rapid
/// code-first and `.dfscene` prototyping:
///
/// ```d
/// MaterialParams p;
/// if (materialPresetByName("brushed_steel", p)) { ... }
/// ```
module engine.graphics.material_presets;

import engine.graphics.material_params : MaterialFlags, MaterialParams;

@safe:

// ---------------------------------------------------------------------------
// Water-zone stone helpers (preserved verbatim for engine.water / demos)
// ---------------------------------------------------------------------------

/// Rough natural stone. Expects linear albedo, normal, metallic-roughness and
/// occlusion textures (all four flags set).
MaterialParams dryStoneParams() pure nothrow @nogc {
    MaterialParams p;
    p.baseColor = [1.0f, 0.98f, 0.95f];
    p.baseDiffuseRoughness = 0.85f;
    p.specularRoughness = 0.95f;
    p.specularIor = 1.52f;
    p.flags = MaterialFlags.normal | MaterialFlags.metallicRoughness | MaterialFlags.occlusion;
    return p;
}

/// `dry` covered by a thin water film: darker, glossier, clear coat (IOR 1.333).
MaterialParams wetSurfaceParams(MaterialParams dry, bool openPbr = true) pure nothrow @nogc {
    MaterialParams p = dry;
    if (openPbr) {
        p.baseColor = [0.95f, 0.96f, 0.98f];
        p.baseDiffuseRoughness = 0.65f;
        p.specularRoughness = 0.52f;
        p.coatWeight = 0.90f;
        p.coatRoughness = 0.065f;
        p.coatIor = 1.333f;
        p.coatColor = [0.90f, 0.94f, 0.97f];
        p.coatDarkening = 0.72f;
    }
    return p;
}

/// Damp moss over `dry` (use a moss albedo/MR texture): green fuzz sheen and
/// a faint water coat.
MaterialParams mossSurfaceParams(MaterialParams dry, bool openPbr = true) pure nothrow @nogc {
    MaterialParams p = dry;
    p.baseColor = [1.0f, 1.0f, 1.0f];
    if (openPbr) {
        p.baseDiffuseRoughness = 0.82f;
        p.specularRoughness = 0.90f;
        p.coatWeight = 0.12f;
        p.coatRoughness = 0.24f;
        p.coatIor = 1.333f;
        p.coatDarkening = 0.45f;
        p.fuzzWeight = 0.28f;
        p.fuzzColor = [0.20f, 0.28f, 0.11f];
        p.fuzzRoughness = 0.78f;
    } else {
        p.baseDiffuseRoughness = 0.0f;
        p.specularRoughness = 0.85f;
    }
    return p;
}

/// `dry` permanently under water: cool algae tint, smooth saturated coat.
MaterialParams submergedSurfaceParams(MaterialParams dry, bool openPbr = true) pure nothrow @nogc {
    MaterialParams p = dry;
    if (openPbr) {
        p.baseColor = [0.88f, 0.96f, 0.94f];
        p.baseDiffuseRoughness = 0.55f;
        p.specularRoughness = 0.42f;
        p.coatWeight = 0.95f;
        p.coatRoughness = 0.05f;
        p.coatIor = 1.333f;
        p.coatColor = [0.76f, 0.92f, 0.90f];
        p.coatDarkening = 0.72f;
    } else {
        p.baseColor = [0.88f, 0.86f, 0.82f];
        p.baseDiffuseRoughness = 0.0f;
        p.specularRoughness = 0.85f;
    }
    return p;
}

// ---------------------------------------------------------------------------
// Named OpenPBR preset catalog (Phase AI-5)
// ---------------------------------------------------------------------------

/// Metadata and OpenPBR parameters for one named material preset (POD, zero GC pointers).
struct MaterialPresetInfo {
    char[24] nameBuf = 0;
    ubyte nameLen = 0;
    char[64] summaryBuf = 0;
    ubyte summaryLen = 0;
    MaterialParams params;

    /// Preset identifier.
    const(char)[] name() const return pure nothrow @nogc {
        return nameBuf[0 .. nameLen];
    }

    /// Concise one-line description.
    const(char)[] summary() const return pure nothrow @nogc {
        return summaryBuf[0 .. summaryLen];
    }
}

private MaterialPresetInfo makePresetInfo(string n, string s, MaterialParams p) pure nothrow @nogc {
    MaterialPresetInfo info;
    assert(n.length <= info.nameBuf.length);
    assert(s.length <= info.summaryBuf.length);
    info.nameBuf[0 .. n.length] = n[];
    info.nameLen = cast(ubyte) n.length;
    info.summaryBuf[0 .. s.length] = s[];
    info.summaryLen = cast(ubyte) s.length;
    info.params = p;
    return info;
}

private MaterialParams makeDielectric(
    float[3] baseColor,
    float roughness,
    float diffuseRoughness = 0.25f,
    float ior = 1.5f,
    float specularWeight = 1.0f
) pure nothrow @nogc {
    MaterialParams p;
    p.baseColor = baseColor;
    p.baseDiffuseRoughness = diffuseRoughness;
    p.specularWeight = specularWeight;
    p.specularRoughness = roughness;
    p.specularIor = ior;
    return p;
}

private MaterialParams makeMetal(
    float[3] baseColor,
    float roughness,
    float[3] edgeTint = [1.0f, 1.0f, 1.0f],
    float anisotropy = 0.0f,
    float metalness = 1.0f
) pure nothrow @nogc {
    MaterialParams p;
    p.baseColor = baseColor;
    p.baseMetalness = metalness;
    p.specularColor = edgeTint;
    p.specularRoughness = roughness;
    p.specularAnisotropy = anisotropy;
    return p;
}

private MaterialParams makeStonePreset(MaterialParams src) pure nothrow @nogc {
    // Untextured stone presets clear map flags so solid-color meshes don't expect bound maps.
    src.flags = MaterialFlags.none;
    return src;
}

private MaterialParams makeMatteWhite() pure nothrow @nogc {
    return makeDielectric([0.85f, 0.85f, 0.85f], 0.85f, 0.55f, 1.45f, 0.35f);
}

private MaterialParams makeClayProto() pure nothrow @nogc {
    return makeDielectric([0.74f, 0.67f, 0.59f], 0.78f, 0.65f, 1.48f, 0.45f);
}

private MaterialParams makeConcrete() pure nothrow @nogc {
    return makeDielectric([0.48f, 0.49f, 0.50f], 0.88f, 0.75f, 1.52f, 0.55f);
}

private MaterialParams makeConcreteWet() pure nothrow @nogc {
    auto p = makeDielectric([0.27f, 0.28f, 0.30f], 0.45f, 0.55f, 1.52f, 0.85f);
    p.coatWeight = 0.85f;
    p.coatRoughness = 0.08f;
    p.coatIor = 1.333f;
    p.coatDarkening = 0.72f;
    return p;
}

private MaterialParams makeAsphalt() pure nothrow @nogc {
    return makeDielectric([0.11f, 0.115f, 0.125f], 0.76f, 0.70f, 1.54f, 0.60f);
}

private MaterialParams makeBrick() pure nothrow @nogc {
    return makeDielectric([0.46f, 0.19f, 0.14f], 0.84f, 0.70f, 1.52f, 0.50f);
}

private MaterialParams makeWoodOak() pure nothrow @nogc {
    auto p = makeDielectric([0.42f, 0.27f, 0.15f], 0.62f, 0.45f, 1.52f, 0.70f);
    p.coatWeight = 0.12f;
    p.coatRoughness = 0.28f;
    return p;
}

private MaterialParams makeWoodPainted() pure nothrow @nogc {
    auto p = makeDielectric([0.22f, 0.36f, 0.44f], 0.38f, 0.25f, 1.50f, 0.90f);
    p.coatWeight = 0.45f;
    p.coatRoughness = 0.16f;
    p.coatIor = 1.52f;
    return p;
}

private MaterialParams makeBrushedSteel() pure nothrow @nogc {
    return makeMetal([0.74f, 0.76f, 0.79f], 0.32f, [0.88f, 0.90f, 0.93f], 0.55f, 0.95f);
}

private MaterialParams makeChrome() pure nothrow @nogc {
    return makeMetal([0.92f, 0.93f, 0.95f], 0.05f, [0.98f, 0.98f, 0.99f]);
}

private MaterialParams makeCopper() pure nothrow @nogc {
    return makeMetal([0.93f, 0.54f, 0.38f], 0.22f, [0.98f, 0.78f, 0.65f]);
}

private MaterialParams makeGold() pure nothrow @nogc {
    return makeMetal([0.98f, 0.78f, 0.32f], 0.14f, [1.00f, 0.92f, 0.66f]);
}

private MaterialParams makePlasticMatte() pure nothrow @nogc {
    return makeDielectric([0.24f, 0.48f, 0.78f], 0.64f, 0.30f, 1.49f, 0.75f);
}

private MaterialParams makePlasticGloss() pure nothrow @nogc {
    auto p = makeDielectric([0.82f, 0.18f, 0.16f], 0.14f, 0.10f, 1.51f, 1.0f);
    p.coatWeight = 0.35f;
    p.coatRoughness = 0.06f;
    return p;
}

private MaterialParams makeRubber() pure nothrow @nogc {
    return makeDielectric([0.08f, 0.085f, 0.09f], 0.82f, 0.65f, 1.52f, 0.35f);
}

private MaterialParams makeGlassClear() pure nothrow @nogc {
    MaterialParams p;
    p.baseColor = [0.96f, 0.99f, 1.0f];
    p.baseWeight = 0.05f;
    p.specularRoughness = 0.04f;
    p.specularIor = 1.52f;
    p.geometryOpacity = 0.25f;
    p.transmissionWeight = 0.95f;
    p.transmissionColor = [0.93f, 0.98f, 0.97f];
    p.transmissionDepth = 2.0f;
    p.transmissionThickness = 0.08f;
    return p;
}

private MaterialParams makeGlassFrosted() pure nothrow @nogc {
    MaterialParams p;
    p.baseColor = [0.92f, 0.95f, 0.97f];
    p.baseWeight = 0.15f;
    p.specularRoughness = 0.38f;
    p.specularIor = 1.50f;
    p.geometryOpacity = 0.55f;
    p.transmissionWeight = 0.82f;
    p.transmissionColor = [0.88f, 0.93f, 0.96f];
    p.transmissionDepth = 1.2f;
    p.transmissionThickness = 0.10f;
    return p;
}

private MaterialParams makeFoliage() pure nothrow @nogc {
    auto p = makeDielectric([0.16f, 0.42f, 0.14f], 0.68f, 0.50f, 1.46f, 0.65f);
    p.subsurfaceWeight = 0.35f;
    p.subsurfaceColor = [0.35f, 0.68f, 0.18f];
    p.subsurfaceRadius = 0.4f;
    p.fuzzWeight = 0.15f;
    p.fuzzColor = [0.28f, 0.50f, 0.18f];
    p.fuzzRoughness = 0.72f;
    p.flags = MaterialFlags.thinWalled;
    return p;
}

private MaterialParams makeEmissiveWarm() pure nothrow @nogc {
    auto p = makeDielectric([0.98f, 0.72f, 0.36f], 0.35f, 0.20f, 1.50f, 0.60f);
    p.emissionColor = [1.0f, 0.68f, 0.28f];
    p.emissionLuminance = 8.0f;
    return p;
}

private MaterialParams makeEmissiveCyan() pure nothrow @nogc {
    auto p = makeDielectric([0.22f, 0.86f, 0.95f], 0.28f, 0.15f, 1.50f, 0.70f);
    p.emissionColor = [0.18f, 0.88f, 1.0f];
    p.emissionLuminance = 10.0f;
    return p;
}

private immutable MaterialPresetInfo[24] materialPresetCatalog = [
    makePresetInfo("matte_white",     "Neutral matte plaster/cardboard for blockouts",     makeMatteWhite()),
    makePresetInfo("clay_proto",      "Warm neutral modeling clay for greybox scenes",     makeClayProto()),
    makePresetInfo("concrete",        "Dry architectural poured concrete",                 makeConcrete()),
    makePresetInfo("concrete_wet",    "Rain-slicked concrete with water clear coat",       makeConcreteWet()),
    makePresetInfo("asphalt",         "Dark weathered road asphalt",                       makeAsphalt()),
    makePresetInfo("brick",           "Terracotta masonry brick",                          makeBrick()),
    makePresetInfo("wood_oak",        "Natural oiled oak timber",                          makeWoodOak()),
    makePresetInfo("wood_painted",    "Satin painted architectural woodwork",              makeWoodPainted()),
    makePresetInfo("brushed_steel",   "Anisotropic brushed stainless steel",               makeBrushedSteel()),
    makePresetInfo("chrome",          "Mirror-polished chrome metal",                      makeChrome()),
    makePresetInfo("copper",          "Warm satin architectural copper",                   makeCopper()),
    makePresetInfo("gold",            "Polished metallic gold",                            makeGold()),
    makePresetInfo("plastic_matte",   "Matte injection-molded polymer",                    makePlasticMatte()),
    makePresetInfo("plastic_gloss",   "High-gloss coated polymer",                         makePlasticGloss()),
    makePresetInfo("rubber",          "Dark vulcanized tire/bumper rubber",                makeRubber()),
    makePresetInfo("glass_clear",     "Clear refractive architectural glass",              makeGlassClear()),
    makePresetInfo("glass_frosted",   "Frosted translucent glass",                         makeGlassFrosted()),
    makePresetInfo("foliage",         "Thin-walled leaf material with subsurface & fuzz",  makeFoliage()),
    makePresetInfo("emissive_warm",   "Warm amber luminaire / sconce",                     makeEmissiveWarm()),
    makePresetInfo("emissive_cyan",   "Cool cyan sci-fi / indicator emitter",              makeEmissiveCyan()),
    makePresetInfo("dry_stone",       "Natural rough stone (solid OpenPBR variant)",       makeStonePreset(dryStoneParams())),
    makePresetInfo("wet_stone",       "Splash-zone stone with water coat",                 makeStonePreset(wetSurfaceParams(dryStoneParams()))),
    makePresetInfo("moss_stone",      "Damp mossy stone with green fuzz",                  makeStonePreset(mossSurfaceParams(dryStoneParams()))),
    makePresetInfo("submerged_stone", "Submerged algae-tinted stone",                      makeStonePreset(submergedSurfaceParams(dryStoneParams()))),
];

private immutable string[24] materialPresetNameList = [
    "matte_white",
    "clay_proto",
    "concrete",
    "concrete_wet",
    "asphalt",
    "brick",
    "wood_oak",
    "wood_painted",
    "brushed_steel",
    "chrome",
    "copper",
    "gold",
    "plastic_matte",
    "plastic_gloss",
    "rubber",
    "glass_clear",
    "glass_frosted",
    "foliage",
    "emissive_warm",
    "emissive_cyan",
    "dry_stone",
    "wet_stone",
    "moss_stone",
    "submerged_stone",
];

/// Look up a named OpenPBR material preset (`@nogc pure nothrow`).
/// Returns `true` and populates `outParams` if `name` exists; `false` otherwise.
bool materialPresetByName(scope const(char)[] name, out MaterialParams outParams) pure nothrow @nogc {
    foreach (ref entry; materialPresetCatalog) {
        if (entry.name() == name) {
            outParams = entry.params;
            return true;
        }
    }
    return false;
}

/// Ordered list of all built-in material preset names (`@nogc pure nothrow`).
const(string)[] materialPresetNames() pure nothrow @nogc {
    return materialPresetNameList[];
}

/// Full preset catalog with summaries and OpenPBR parameters (`@nogc pure nothrow`).
const(MaterialPresetInfo)[] allMaterialPresets() pure nothrow @nogc {
    return materialPresetCatalog[];
}

unittest {
    immutable dry = dryStoneParams();
    assert(dry.flags & MaterialFlags.normal);

    // Variants keep the dry texture flags and IOR, and add a water coat.
    MaterialParams custom = dry;
    custom.flags |= MaterialFlags.waterWetCaustics;
    immutable wet = wetSurfaceParams(custom);
    assert(wet.flags == custom.flags && wet.specularIor == 1.52f);
    assert(wet.coatWeight > 0.5f && wet.specularRoughness < dry.specularRoughness);

    immutable sub = submergedSurfaceParams(dry);
    assert(sub.coatWeight > wet.coatWeight && sub.coatIor == 1.333f);

    immutable moss = mossSurfaceParams(dry);
    assert(moss.fuzzWeight > 0.0f);

    // Without OpenPBR there is no coat or fuzz.
    assert(wetSurfaceParams(dry, false).coatWeight == dry.coatWeight);
    assert(mossSurfaceParams(dry, false).fuzzWeight == dry.fuzzWeight);
    assert(submergedSurfaceParams(dry, false).coatWeight == dry.coatWeight);
}

@("materialPresets.catalogAndRanges")
@safe pure nothrow @nogc unittest {
    import std.math : isFinite;

    static bool in01(float v) pure nothrow @nogc {
        return isFinite(v) && v >= 0.0f && v <= 1.0f;
    }

    static bool rgb01(const float[3] c) pure nothrow @nogc {
        return in01(c[0]) && in01(c[1]) && in01(c[2]);
    }

    immutable names = materialPresetNames();
    immutable all = allMaterialPresets();
    assert(names.length >= 24);
    assert(all.length == names.length);

    foreach (i, name; names) {
        assert(all[i].name() == name);
        MaterialParams p;
        assert(materialPresetByName(name, p));
        assert(rgb01(p.baseColor));
        assert(in01(p.baseWeight));
        assert(in01(p.baseMetalness));
        assert(in01(p.baseDiffuseRoughness));
        assert(in01(p.specularWeight));
        assert(in01(p.specularRoughness));
        assert(rgb01(p.specularColor));
        assert(isFinite(p.specularIor) && p.specularIor >= 1.0f);
        assert(isFinite(p.specularAnisotropy) && p.specularAnisotropy >= -1.0f && p.specularAnisotropy <= 1.0f);
        assert(in01(p.coatWeight));
        assert(in01(p.coatRoughness));
        assert(isFinite(p.coatIor) && p.coatIor >= 1.0f);
        assert(rgb01(p.coatColor));
        assert(in01(p.coatDarkening));
        assert(in01(p.fuzzWeight));
        assert(rgb01(p.fuzzColor));
        assert(in01(p.fuzzRoughness));
        assert(rgb01(p.emissionColor));
        assert(isFinite(p.emissionLuminance) && p.emissionLuminance >= 0.0f);
        assert(in01(p.geometryOpacity));
        assert(rgb01(p.transmissionColor));
        assert(in01(p.transmissionWeight));
        assert(isFinite(p.transmissionDepth) && p.transmissionDepth >= 0.0f);
        assert(isFinite(p.transmissionThickness) && p.transmissionThickness >= 0.0f);
        assert(in01(p.subsurfaceWeight));
        assert(rgb01(p.subsurfaceColor));
        assert(isFinite(p.subsurfaceRadius) && p.subsurfaceRadius >= 0.0f);
    }

    MaterialParams missing;
    assert(!materialPresetByName("does_not_exist", missing));
}
