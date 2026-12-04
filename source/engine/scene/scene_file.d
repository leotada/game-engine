/// Dawnforge declarative scene format (`*.dfscene`, KDL subset) & validation.
///
/// Disk format holds entities (transforms as Euler degrees `rot=(p,y,r)` or
/// `quat=(x,y,z,w)`), visual/material/light/physics components, and scene
/// settings (gravity / IBL / fog). Geometry lives in `*.asset.json`.
/// GC is allowed (assets/scene layer).
module engine.scene.scene_file;

import std.algorithm : canFind;
import std.conv : to;
import std.file : exists, readText, write;
import std.json : JSONValue;
import std.math : floor;

import engine.graphics.arch_shape_spec : ArchShapeSpec, isProcShapeUri, parseArchShapeUri;
import engine.graphics.material_params : MaterialParams;
import engine.graphics.material_presets : materialPresetByName;
import engine.reflect.attrs : attrRange = range, choices;
import engine.reflect.schema;
import engine.scene.kdl : SourceSpan;
import engine.scene.lighting_presets : LightingPreset, lightingPresetByName;
import engine.scene.scene_kdl : parseSceneKdl, parseSceneKdlWithSpans, sceneToKdl,
    SceneKdlParseResult, SceneSourceMap;

@safe:

enum string sceneFormatId = "game-engine.scene";
enum int sceneSchemaVersion = 1;
enum int sceneSchemaVersionV2 = 2;

/// Parent / name sentinel in the file: `0` means none (entity ids are 1-based).
enum uint sceneNoParent = 0;
enum int sceneNoString = -1;

/// Light / shadow budgets — must stay in sync with `engine.scene.light`.
enum uint SCENE_MAX_DIR_LIGHTS = 1;
enum uint SCENE_MAX_POINT_LIGHTS = 1024;
enum uint SCENE_MAX_SPOT_LIGHTS = 256;
enum uint SCENE_MAX_DIR_SHADOW_CASTERS = 1;
enum uint SCENE_MAX_POINT_SHADOW_CASTERS = 4;
enum uint SCENE_MAX_SPOT_SHADOW_CASTERS = 2;

// ---------------------------------------------------------------------------
// Data model
// ---------------------------------------------------------------------------

struct SceneMeta {
    string name;
    string units = "meters";
}

struct SceneSettingsData {
    float[3] gravity = [0, -9.81f, 0];
    string iblPreset = "procedural_default";
    string lightingPreset;
    /// Optional `fog` child block (written only when `hasFog`).
    bool hasFog = false;
    SceneFogData fog;
}

/// Atmospheric fog stored in `scene { fog ... }` (see `engine.scene.atmosphere.FogSettings`).
struct SceneFogData {
    bool enabled = true;
    @attrRange(0, 1) float[3] color = [0.62f, 0.72f, 0.84f];
    @attrRange(0, 10) float density = 0.002f;
    float heightBase = 0;
    @attrRange(0, 10) float heightFalloff = 0.02f;
    @attrRange(0, 10000) float startDistance = 0;
    @attrRange(0, 1) float maxOpacity = 1;
}

struct SceneTransformData {
    float[3] pos = [0, 0, 0];
    float[4] rot = [0, 0, 0, 1]; /// Quaternion `[x,y,z,w]`
    float[3] scale = [1, 1, 1];
}

struct SceneVisualData {
    bool hasAsset;
    int asset = sceneNoString; /// Index into `SceneFile.strings`
    bool hasAssetGuid;
    string assetGuid; /// Optional v2 32-char hex AssetGuid
    bool hasKind;
    @choices(["cube", "sphere", "plane", "mesh", "none"]) string kind;
    bool hasHalfExtents;
    float[3] halfExtents = [0.5f, 0.5f, 0.5f];
}

struct SceneMaterialData {
    string preset;
    /// Transient parse flag: true when `preset` already seeded the fields below.
    bool presetApplied = false;
    @attrRange(0, 1) float[3] baseColor = [1.0f, 1.0f, 1.0f];
    @attrRange(0, 1) float    baseWeight = 1.0f;
    @attrRange(0, 1) float    baseMetalness = 0.0f;
    @attrRange(0, 1) float    baseDiffuseRoughness = 0.0f;
    @attrRange(0, 1) float    specularWeight = 1.0f;
    @attrRange(0, 1) float    specularRoughness = 0.5f;
    @attrRange(0, 1) float[3] specularColor = [1.0f, 1.0f, 1.0f];
    @attrRange(1, 3) float    specularIor = 1.5f;
    @attrRange(-1, 1) float   specularAnisotropy = 0.0f;
    @attrRange(0, 1) float    coatWeight = 0.0f;
    @attrRange(0, 1) float[3] coatColor = [1.0f, 1.0f, 1.0f];
    @attrRange(0, 1) float    coatRoughness = 0.1f;
    @attrRange(1, 3) float    coatIor = 1.6f;
    @attrRange(0, 1) float    coatDarkening = 1.0f;
    @attrRange(0, 1) float    fuzzWeight = 0.0f;
    @attrRange(0, 1) float[3] fuzzColor = [1.0f, 1.0f, 1.0f];
    @attrRange(0, 1) float    fuzzRoughness = 0.5f;
    @attrRange(0, 1) float    thinFilmWeight = 0.0f;
    @attrRange(0, 2000) float thinFilmThickness = 500.0f;
    @attrRange(1, 3) float    thinFilmIor = 1.4f;
    @attrRange(0, 1) float[3] emissionColor = [1.0f, 1.0f, 1.0f];
    @attrRange(0, 1000) float emissionLuminance = 0.0f;
    @attrRange(0, 1) float    geometryOpacity = 1.0f;
    @attrRange(0, 6.283185f) float anisotropyRotation = 0.0f;
    @attrRange(0, 2000) float thinFilmThicknessMin = 300.0f;
    @attrRange(0, 1) float[3] transmissionColor = [1.0f, 1.0f, 1.0f];
    @attrRange(0, 1) float    transmissionWeight = 0.0f;
    @attrRange(0, 100) float  transmissionDepth = 0.0f;
    @attrRange(0, 10) float   transmissionDispersion = 0.0f;
    @attrRange(0, 100) float  transmissionThickness = 0.0f;
    @attrRange(0, 1) float    subsurfaceWeight = 0.0f;
    @attrRange(0, 1) float[3] subsurfaceColor = [1.0f, 0.4f, 0.25f];
    @attrRange(0, 100) float  subsurfaceRadius = 1.0f;
    @attrRange(0, 10) float[3] subsurfaceRadiusScale = [1.0f, 0.35f, 0.15f];
    @attrRange(-1, 1) float   subsurfaceAnisotropy = 0.0f;
    uint     flags = 0;
}

struct ScenePhysicsData {
    bool enabled = true;
    @choices(["static", "dynamic", "kinematic"]) string motion = "static";
    @choices(["primitive", "convexHull", "triangleMesh"]) string shape = "primitive";
    @attrRange(0, 10) float friction = 0.5f;
    @attrRange(0, 1) float restitution = 0;
    @attrRange(0.001f, 100000.0f) float mass = 1;
    @attrRange(0, 100) float linearDamping = 0;
    @attrRange(0, 100) float angularDamping = 0;
    @attrRange(4, 1024) uint maxHullVertices = 64;
}

struct SceneLightData {
    @choices(["directional", "point", "spot"]) string type = "directional";
    @attrRange(0, 1) float[3] color = [1, 1, 1];
    @attrRange(0, 10000) float intensity = 1;
    @attrRange(0.01f, 10000) float range = 10;
    @attrRange(0, 89) float innerConeDeg = 15;
    @attrRange(1, 90) float outerConeDeg = 25;
    bool castShadows = false;
}

struct SceneComponentData {
    string typeName;
    JSONValue data;
}

struct SceneEntityData {
    uint id;
    bool hasName;
    int name = sceneNoString; /// Index into `strings`
    uint parent = sceneNoParent;
    SceneTransformData transform;
    bool hasVisual;
    SceneVisualData visual;
    bool hasMaterial;
    SceneMaterialData material;
    bool hasPhysics;
    ScenePhysicsData physics;
    bool hasLight;
    SceneLightData light;
    /// Arbitrary / script components for SceneWorld and v2 scene files.
    SceneComponentData[] customComponents;
}

/// Spatial AABB bounds for a v2 scene or streamed chunk cell.
struct SceneCellBounds {
    float[3] min = [0, 0, 0];
    float[3] max = [0, 0, 0];
}

/// Persistent asset reference in a v2 scene (`AssetGuid` + `strings[]` path index).
struct SceneAssetLink {
    string guid;
    int path = sceneNoString;
    string kind = "model"; /// `"model"` | `"texture"` | `"navmesh"` | `"prefab"`
}

/// Descriptor for one streamed world chunk in `ChunkManifest`.
struct SceneChunkDescriptor {
    int coordX = 0;
    int coordZ = 0;
    SceneCellBounds bounds;
    string scenePath;
    string navmeshPath;
}

/// World streaming manifest embedded in v2 root scenes.
struct ChunkManifest {
    float cellSize = 256.0f;
    float loadRadius = 512.0f;
    float unloadRadius = 640.0f;
    SceneChunkDescriptor[] chunks;
}

/// Parsed `*.dfscene` scene.
struct SceneFile {
    int schemaVersion = sceneSchemaVersion;
    SceneMeta meta;
    string[] strings;
    SceneSettingsData settings;
    SceneEntityData[] entities;
    /// Optional v2 fields:
    bool hasCellBounds = false;
    SceneCellBounds cellBounds;
    SceneAssetLink[] assetLinks;
    bool hasChunkManifest = false;
    ChunkManifest chunkManifest;
}

// ---------------------------------------------------------------------------
// Reflection Schema
// ---------------------------------------------------------------------------

/// Build the reflection-derived `SchemaTable` for all built-in scene node types.
SchemaTable buildSceneBuiltinSchema() {
    SchemaTable table;
    table.components ~= describeStructSchema!SceneSettingsData("Settings", "scene");
    table.components ~= describeStructSchema!SceneFogData("Fog", "fog");
    table.components ~= describeStructSchema!SceneVisualData("Visual", "visual");
    table.components ~= describeStructSchema!SceneMaterialData("Material", "material");
    table.components ~= describeStructSchema!ScenePhysicsData("Physics", "physics");
    table.components ~= describeStructSchema!SceneLightData("Light", "light");
    return table;
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

enum SceneValidationCode : uint {
    ok = 0,
    tooManyDirLights = 1,
    tooManyPointLights = 2,
    tooManySpotLights = 3,
    meshDynamicForbidden = 4,
    missingAsset = 5,
    badStringIndex = 6,
    shadowBudgetExceeded = 7,
    duplicateEntityId = 8,
    parentCycle = 9,
    syntaxError = 10,
    unknownNode = 11,
    unknownProperty = 12,
    invalidType = 13,
    outOfRange = 14,
    invalidEnum = 15,
    missingParent = 16,
    conflictingProperty = 17,
}

struct SceneValidationIssue {
    SceneValidationCode code;
    string message;
    uint entityId;
    SourceSpan span;
}

alias SceneValidationError = SceneValidationIssue;

struct SceneValidationResult {
    SceneValidationIssue[] errors;
    SceneValidationIssue[] warnings;

    bool ok() const pure nothrow @nogc {
        return errors.length == 0;
    }
}

private SourceSpan lookupEntitySpan(scope const(SceneSourceMap)* spans, uint entityId, string propKey = "") @trusted {
    if (spans is null)
        return SourceSpan.init;
    if (entityId == 0) {
        if (propKey.length > 0) {
            if (auto p = propKey in spans.sceneProps)
                return *p;
        }
        return spans.sceneSpan;
    }
    if (auto esp = entityId in spans.entities) {
        if (propKey.length > 0) {
            if (auto p = propKey in esp.propSpans)
                return *p;
        }
        if (propKey == "visual.asset" && esp.visualAsset.valid())
            return esp.visualAsset;
        if (propKey == "parent" && esp.parent.valid())
            return esp.parent;
        return esp.entity;
    }
    return SourceSpan.init;
}

private bool isValidPresetId(string s) pure nothrow @nogc {
    if (s.length == 0)
        return false;
    foreach (char ch; s) {
        immutable ok = (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z')
            || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-';
        if (!ok)
            return false;
    }
    return true;
}

private void checkParentCycles(
    const ref SceneFile scene,
    ref SceneValidationResult result,
    scope const(SceneSourceMap)* spans
) {
    uint[uint] parentOf;
    foreach (ref e; scene.entities)
        parentOf[e.id] = e.parent;
    // 1 = on the current chain, 2 = known to reach a root.
    ubyte[uint] state;
    foreach (ref e; scene.entities) {
        uint id = e.id;
        uint[] chain;
        while (id != sceneNoParent && id in parentOf && id !in state) {
            state[id] = 1;
            chain ~= id;
            id = parentOf[id];
        }
        if (auto st = id in state) {
            if (*st == 1)
                result.errors ~= SceneValidationIssue(
                    SceneValidationCode.parentCycle,
                    "entity " ~ id.to!string ~ " is its own ancestor",
                    id,
                    lookupEntitySpan(spans, id, "parent"));
        }
        foreach (c; chain)
            state[c] = 2;
    }
}

/// Validate light UBO limits, mesh+dynamic, string indices, missing assets,
/// parent references, reflection-driven `@range` / `@choices` constraints,
/// and shadow-caster budget (budget overflow → warning).
SceneValidationResult validateScene(
    const ref SceneFile scene,
    bool checkAssetFiles = true,
    scope const(SceneSourceMap)* spans = null,
    scope const(SchemaTable)* extraSchema = null
) {
    SceneValidationResult result;
    const schema = buildSceneBuiltinSchema();
    uint dir, point, spot;
    uint dirSh, pointSh, spotSh;
    bool[uint] seenIds;

    if (scene.settings.lightingPreset.length > 0) {
        LightingPreset lp;
        if (!isValidPresetId(scene.settings.lightingPreset)) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.invalidEnum,
                "scene lighting preset '" ~ scene.settings.lightingPreset ~ "' must match [A-Za-z0-9_-]+",
                0,
                lookupEntitySpan(spans, 0, "lighting"));
        } else if (!lightingPresetByName(scene.settings.lightingPreset, lp)) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.invalidEnum,
                "unknown lighting preset '" ~ scene.settings.lightingPreset ~ "' (run 'df asset presets')",
                0,
                lookupEntitySpan(spans, 0, "lighting"));
        }
    }

    if (scene.settings.hasFog) {
        validateFogData(scene.settings.fog, schema, spans, result);
    }

    foreach (ref e; scene.entities) {
        if (e.id in seenIds) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.duplicateEntityId,
                "duplicate entity id " ~ e.id.to!string,
                e.id,
                lookupEntitySpan(spans, e.id));
        }
        seenIds[e.id] = true;

        if (e.hasName)
            checkStringIndex(scene, e.name, e.id, "name", result, spans);
        if (e.hasVisual) {
            if (e.visual.hasAsset)
                checkStringIndex(scene, e.visual.asset, e.id, "visual.asset", result, spans);
            if (e.visual.hasKind) {
                if (auto kf = schema.findField("Visual", "kind")) {
                    string reason;
                    if (!validateChoice(*kf, e.visual.kind, reason)) {
                        result.errors ~= SceneValidationIssue(
                            SceneValidationCode.invalidEnum,
                            "visual.kind=" ~ e.visual.kind ~ ": " ~ reason,
                            e.id,
                            lookupEntitySpan(spans, e.id, "visual.kind"));
                    }
                }
            }
            if (e.visual.hasAsset && e.visual.asset >= 0
                    && e.visual.asset < cast(int) scene.strings.length) {
                immutable path = scene.strings[e.visual.asset];
                if (isProcShapeUri(path)) {
                    ArchShapeSpec spec;
                    string procErr;
                    if (!parseArchShapeUri(path, spec, procErr)) {
                        result.errors ~= SceneValidationIssue(
                            SceneValidationCode.invalidEnum,
                            "invalid procedural shape URI '" ~ path ~ "': " ~ procErr,
                            e.id,
                            lookupEntitySpan(spans, e.id, "visual.asset"));
                    }
                } else if (checkAssetFiles && path.length && !exists(path)) {
                    result.errors ~= SceneValidationIssue(
                        SceneValidationCode.missingAsset,
                        "missing asset '" ~ path ~ "'",
                        e.id,
                        lookupEntitySpan(spans, e.id, "visual.asset"));
                }
            }
        }

        if (e.hasMaterial) {
            validateMaterialData(e.material, e.id, schema, spans, result);
        }

        if (e.hasPhysics) {
            validatePhysicsData(e.physics, e.id, schema, spans, result);
            immutable meshDyn = e.physics.shape == "triangleMesh"
                && e.physics.motion == "dynamic";
            if (meshDyn) {
                result.errors ~= SceneValidationIssue(
                    SceneValidationCode.meshDynamicForbidden,
                    "triangleMesh + dynamic is forbidden",
                    e.id,
                    lookupEntitySpan(spans, e.id, "physics.shape"));
            }
        }

        if (e.hasLight) {
            validateLightData(e.light, e.id, schema, spans, result);
            immutable t = e.light.type;
            if (t == "directional") {
                dir++;
                if (e.light.castShadows)
                    dirSh++;
            } else if (t == "point") {
                point++;
                if (e.light.castShadows)
                    pointSh++;
            } else if (t == "spot") {
                spot++;
                if (e.light.castShadows)
                    spotSh++;
            }
        }

        if (extraSchema !is null) {
            foreach (ref const comp; e.customComponents) {
                if (auto cs = extraSchema.findComponent(comp.typeName)) {
                    foreach (ref issue; validateCustomComponentJson(*cs, comp.data)) {
                        result.errors ~= SceneValidationIssue(
                            SceneValidationCode.outOfRange,
                            "component '" ~ comp.typeName ~ "' " ~ issue.message,
                            e.id,
                            lookupEntitySpan(spans, e.id, "component." ~ comp.typeName ~ "." ~ issue.field));
                    }
                }
            }
        }
    }

    foreach (ref e; scene.entities) {
        if (e.parent != sceneNoParent && (e.parent !in seenIds)) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.missingParent,
                "entity " ~ e.id.to!string ~ " references missing parent id " ~ e.parent.to!string,
                e.id,
                lookupEntitySpan(spans, e.id, "parent"));
        }
    }

    checkParentCycles(scene, result, spans);

    if (dir > SCENE_MAX_DIR_LIGHTS) {
        result.errors ~= SceneValidationIssue(
            SceneValidationCode.tooManyDirLights,
            "directional lights " ~ dir.to!string ~ " exceed MAX_DIR_LIGHTS="
                ~ SCENE_MAX_DIR_LIGHTS.to!string,
            0);
    }

    immutable bool perChunkLights = scene.schemaVersion >= sceneSchemaVersionV2
        || scene.hasChunkManifest || scene.hasCellBounds;
    if (perChunkLights) {
        immutable float cellSize = (scene.hasChunkManifest && scene.chunkManifest.cellSize > 0.0f)
            ? scene.chunkManifest.cellSize : 256.0f;
        uint[ulong] pointPerCell;
        uint[ulong] spotPerCell;
        foreach (ref e; scene.entities) {
            if (!e.hasLight) continue;
            immutable int cx = cast(int) floor(e.transform.pos[0] / cellSize);
            immutable int cz = cast(int) floor(e.transform.pos[2] / cellSize);
            immutable ulong cellKey = (cast(ulong) cast(uint) cx << 32) | cast(ulong) cast(uint) cz;
            if (e.light.type == "point") {
                pointPerCell[cellKey] = (cellKey in pointPerCell ? pointPerCell[cellKey] : 0) + 1;
            } else if (e.light.type == "spot") {
                spotPerCell[cellKey] = (cellKey in spotPerCell ? spotPerCell[cellKey] : 0) + 1;
            }
        }
        foreach (k, cnt; pointPerCell) {
            if (cnt > SCENE_MAX_POINT_LIGHTS) {
                result.errors ~= SceneValidationIssue(
                    SceneValidationCode.tooManyPointLights,
                    "chunk point lights " ~ cnt.to!string ~ " exceed MAX_POINT_LIGHTS="
                        ~ SCENE_MAX_POINT_LIGHTS.to!string,
                    0);
                break;
            }
        }
        foreach (k, cnt; spotPerCell) {
            if (cnt > SCENE_MAX_SPOT_LIGHTS) {
                result.errors ~= SceneValidationIssue(
                    SceneValidationCode.tooManySpotLights,
                    "chunk spot lights " ~ cnt.to!string ~ " exceed MAX_SPOT_LIGHTS="
                        ~ SCENE_MAX_SPOT_LIGHTS.to!string,
                    0);
                break;
            }
        }
    } else {
        if (point > SCENE_MAX_POINT_LIGHTS) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.tooManyPointLights,
                "point lights " ~ point.to!string ~ " exceed MAX_POINT_LIGHTS="
                    ~ SCENE_MAX_POINT_LIGHTS.to!string,
                0);
        }
        if (spot > SCENE_MAX_SPOT_LIGHTS) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.tooManySpotLights,
                "spot lights " ~ spot.to!string ~ " exceed MAX_SPOT_LIGHTS="
                    ~ SCENE_MAX_SPOT_LIGHTS.to!string,
                0);
        }
    }

    if (dirSh > SCENE_MAX_DIR_SHADOW_CASTERS || pointSh > SCENE_MAX_POINT_SHADOW_CASTERS
            || spotSh > SCENE_MAX_SPOT_SHADOW_CASTERS) {
        result.warnings ~= SceneValidationIssue(
            SceneValidationCode.shadowBudgetExceeded,
            "shadow casters exceed budget (dir=" ~ dirSh.to!string
                ~ "/" ~ SCENE_MAX_DIR_SHADOW_CASTERS.to!string
                ~ " point=" ~ pointSh.to!string
                ~ "/" ~ SCENE_MAX_POINT_SHADOW_CASTERS.to!string
                ~ " spot=" ~ spotSh.to!string
                ~ "/" ~ SCENE_MAX_SPOT_SHADOW_CASTERS.to!string ~ ")",
            0);
    }

    return result;
}

private void checkFloatField(
    const ref SchemaTable schema,
    string compName,
    string fieldName,
    float val,
    uint entityId,
    string propKey,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    auto f = schema.findField(compName, fieldName);
    if (f is null)
        return;
    string reason;
    if (!validateFloatRange(*f, val, reason)) {
        result.errors ~= SceneValidationIssue(
            SceneValidationCode.outOfRange,
            propKey ~ "=" ~ val.to!string ~ ": " ~ reason,
            entityId,
            lookupEntitySpan(spans, entityId, propKey));
    }
}

private void checkVec3Field(
    const ref SchemaTable schema,
    string compName,
    string fieldName,
    const float[3] vals,
    uint entityId,
    string propKey,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    auto f = schema.findField(compName, fieldName);
    if (f is null)
        return;
    string reason;
    if (!validateVecRange(*f, vals[], reason)) {
        result.errors ~= SceneValidationIssue(
            SceneValidationCode.outOfRange,
            propKey ~ ": " ~ reason,
            entityId,
            lookupEntitySpan(spans, entityId, propKey));
    }
}

private void checkChoiceField(
    const ref SchemaTable schema,
    string compName,
    string fieldName,
    string val,
    uint entityId,
    string propKey,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    auto f = schema.findField(compName, fieldName);
    if (f is null)
        return;
    string reason;
    if (!validateChoice(*f, val, reason)) {
        result.errors ~= SceneValidationIssue(
            SceneValidationCode.invalidEnum,
            propKey ~ "=" ~ val ~ ": " ~ reason,
            entityId,
            lookupEntitySpan(spans, entityId, propKey));
    }
}

private void validateFogData(
    const ref SceneFogData f,
    const ref SchemaTable schema,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    checkVec3Field(schema, "Fog", "color", f.color, 0, "fog.color", spans, result);
    checkFloatField(schema, "Fog", "density", f.density, 0, "fog.density", spans, result);
    checkFloatField(schema, "Fog", "heightFalloff", f.heightFalloff, 0, "fog.heightFalloff", spans, result);
    checkFloatField(schema, "Fog", "startDistance", f.startDistance, 0, "fog.startDistance", spans, result);
    checkFloatField(schema, "Fog", "maxOpacity", f.maxOpacity, 0, "fog.maxOpacity", spans, result);
}

private void validateMaterialData(
    const ref SceneMaterialData m,
    uint entityId,
    const ref SchemaTable schema,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    if (m.preset.length > 0) {
        MaterialParams mp;
        if (!isValidPresetId(m.preset)) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.invalidEnum,
                "material.preset '" ~ m.preset ~ "' must match [A-Za-z0-9_-]+",
                entityId,
                lookupEntitySpan(spans, entityId, "material.preset"));
        } else if (!materialPresetByName(m.preset, mp)) {
            result.errors ~= SceneValidationIssue(
                SceneValidationCode.invalidEnum,
                "unknown material preset '" ~ m.preset ~ "' (run 'df asset presets')",
                entityId,
                lookupEntitySpan(spans, entityId, "material.preset"));
        }
    }
    checkVec3Field(schema, "Material", "baseColor", m.baseColor, entityId, "material.baseColor", spans, result);
    checkFloatField(schema, "Material", "baseWeight", m.baseWeight, entityId, "material.baseWeight", spans, result);
    checkFloatField(schema, "Material", "baseMetalness", m.baseMetalness, entityId, "material.baseMetalness", spans, result);
    checkFloatField(schema, "Material", "baseDiffuseRoughness", m.baseDiffuseRoughness, entityId, "material.baseDiffuseRoughness", spans, result);
    checkFloatField(schema, "Material", "specularWeight", m.specularWeight, entityId, "material.specularWeight", spans, result);
    checkFloatField(schema, "Material", "specularRoughness", m.specularRoughness, entityId, "material.specularRoughness", spans, result);
    checkVec3Field(schema, "Material", "specularColor", m.specularColor, entityId, "material.specularColor", spans, result);
    checkFloatField(schema, "Material", "specularIor", m.specularIor, entityId, "material.specularIor", spans, result);
    checkFloatField(schema, "Material", "specularAnisotropy", m.specularAnisotropy, entityId, "material.specularAnisotropy", spans, result);
    checkFloatField(schema, "Material", "anisotropyRotation", m.anisotropyRotation, entityId, "material.anisotropyRotation", spans, result);
    checkFloatField(schema, "Material", "coatWeight", m.coatWeight, entityId, "material.coatWeight", spans, result);
    checkVec3Field(schema, "Material", "coatColor", m.coatColor, entityId, "material.coatColor", spans, result);
    checkFloatField(schema, "Material", "coatRoughness", m.coatRoughness, entityId, "material.coatRoughness", spans, result);
    checkFloatField(schema, "Material", "coatIor", m.coatIor, entityId, "material.coatIor", spans, result);
    checkFloatField(schema, "Material", "coatDarkening", m.coatDarkening, entityId, "material.coatDarkening", spans, result);
    checkFloatField(schema, "Material", "fuzzWeight", m.fuzzWeight, entityId, "material.fuzzWeight", spans, result);
    checkVec3Field(schema, "Material", "fuzzColor", m.fuzzColor, entityId, "material.fuzzColor", spans, result);
    checkFloatField(schema, "Material", "fuzzRoughness", m.fuzzRoughness, entityId, "material.fuzzRoughness", spans, result);
    checkFloatField(schema, "Material", "thinFilmWeight", m.thinFilmWeight, entityId, "material.thinFilmWeight", spans, result);
    checkFloatField(schema, "Material", "thinFilmThickness", m.thinFilmThickness, entityId, "material.thinFilmThickness", spans, result);
    checkFloatField(schema, "Material", "thinFilmThicknessMin", m.thinFilmThicknessMin, entityId, "material.thinFilmThicknessMin", spans, result);
    checkFloatField(schema, "Material", "thinFilmIor", m.thinFilmIor, entityId, "material.thinFilmIor", spans, result);
    checkVec3Field(schema, "Material", "emissionColor", m.emissionColor, entityId, "material.emissionColor", spans, result);
    checkFloatField(schema, "Material", "emissionLuminance", m.emissionLuminance, entityId, "material.emissionLuminance", spans, result);
    checkFloatField(schema, "Material", "geometryOpacity", m.geometryOpacity, entityId, "material.geometryOpacity", spans, result);
    checkVec3Field(schema, "Material", "transmissionColor", m.transmissionColor, entityId, "material.transmissionColor", spans, result);
    checkFloatField(schema, "Material", "transmissionWeight", m.transmissionWeight, entityId, "material.transmissionWeight", spans, result);
    checkFloatField(schema, "Material", "transmissionDepth", m.transmissionDepth, entityId, "material.transmissionDepth", spans, result);
    checkFloatField(schema, "Material", "transmissionDispersion", m.transmissionDispersion, entityId, "material.transmissionDispersion", spans, result);
    checkFloatField(schema, "Material", "transmissionThickness", m.transmissionThickness, entityId, "material.transmissionThickness", spans, result);
    checkFloatField(schema, "Material", "subsurfaceWeight", m.subsurfaceWeight, entityId, "material.subsurfaceWeight", spans, result);
    checkVec3Field(schema, "Material", "subsurfaceColor", m.subsurfaceColor, entityId, "material.subsurfaceColor", spans, result);
    checkFloatField(schema, "Material", "subsurfaceRadius", m.subsurfaceRadius, entityId, "material.subsurfaceRadius", spans, result);
    checkVec3Field(schema, "Material", "subsurfaceRadiusScale", m.subsurfaceRadiusScale, entityId, "material.subsurfaceRadiusScale", spans, result);
    checkFloatField(schema, "Material", "subsurfaceAnisotropy", m.subsurfaceAnisotropy, entityId, "material.subsurfaceAnisotropy", spans, result);
}

private void validatePhysicsData(
    const ref ScenePhysicsData p,
    uint entityId,
    const ref SchemaTable schema,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    checkChoiceField(schema, "Physics", "motion", p.motion, entityId, "physics.motion", spans, result);
    checkChoiceField(schema, "Physics", "shape", p.shape, entityId, "physics.shape", spans, result);
    checkFloatField(schema, "Physics", "friction", p.friction, entityId, "physics.friction", spans, result);
    checkFloatField(schema, "Physics", "restitution", p.restitution, entityId, "physics.restitution", spans, result);
    checkFloatField(schema, "Physics", "mass", p.mass, entityId, "physics.mass", spans, result);
    checkFloatField(schema, "Physics", "linearDamping", p.linearDamping, entityId, "physics.linearDamping", spans, result);
    checkFloatField(schema, "Physics", "angularDamping", p.angularDamping, entityId, "physics.angularDamping", spans, result);
    checkFloatField(schema, "Physics", "maxHullVertices", cast(float) p.maxHullVertices, entityId, "physics.maxHullVertices", spans, result);
}

private void validateLightData(
    const ref SceneLightData l,
    uint entityId,
    const ref SchemaTable schema,
    scope const(SceneSourceMap)* spans,
    ref SceneValidationResult result
) {
    checkChoiceField(schema, "Light", "type", l.type, entityId, "light.type", spans, result);
    checkVec3Field(schema, "Light", "color", l.color, entityId, "light.color", spans, result);
    checkFloatField(schema, "Light", "intensity", l.intensity, entityId, "light.intensity", spans, result);
    checkFloatField(schema, "Light", "range", l.range, entityId, "light.range", spans, result);
    checkFloatField(schema, "Light", "innerConeDeg", l.innerConeDeg, entityId, "light.innerConeDeg", spans, result);
    checkFloatField(schema, "Light", "outerConeDeg", l.outerConeDeg, entityId, "light.outerConeDeg", spans, result);
    if (l.type == "spot" && l.innerConeDeg > l.outerConeDeg) {
        result.errors ~= SceneValidationIssue(
            SceneValidationCode.outOfRange,
            "light.innerConeDeg (" ~ l.innerConeDeg.to!string ~ ") > outerConeDeg (" ~ l.outerConeDeg.to!string ~ ")",
            entityId,
            lookupEntitySpan(spans, entityId, "light.innerConeDeg"));
    }
}

/// Clamp excess `castShadows` flags so the scene fits the shadow budget.
/// Returns the number of lights that had shadows disabled.
uint clampShadowBudget(ref SceneFile scene) {
    uint dirSh, pointSh, spotSh;
    uint clamped;
    foreach (ref e; scene.entities) {
        if (!e.hasLight || !e.light.castShadows)
            continue;
        immutable t = e.light.type;
        if (t == "directional") {
            if (dirSh >= SCENE_MAX_DIR_SHADOW_CASTERS) {
                e.light.castShadows = false;
                clamped++;
            } else
                dirSh++;
        } else if (t == "point") {
            if (pointSh >= SCENE_MAX_POINT_SHADOW_CASTERS) {
                e.light.castShadows = false;
                clamped++;
            } else
                pointSh++;
        } else if (t == "spot") {
            if (spotSh >= SCENE_MAX_SPOT_SHADOW_CASTERS) {
                e.light.castShadows = false;
                clamped++;
            } else
                spotSh++;
        }
    }
    return clamped;
}

private void checkStringIndex(
    const ref SceneFile scene,
    int idx,
    uint entityId,
    string field,
    ref SceneValidationResult result,
    scope const(SceneSourceMap)* spans
) {
    if (idx < 0 || idx >= cast(int) scene.strings.length) {
        result.errors ~= SceneValidationIssue(
            SceneValidationCode.badStringIndex,
            field ~ " string index " ~ idx.to!string ~ " out of range",
            entityId,
            lookupEntitySpan(spans, entityId, field));
    }
}

// ---------------------------------------------------------------------------
// Public API (KDL *.dfscene)
// ---------------------------------------------------------------------------

/// Read and parse a `*.dfscene` from disk.
SceneFile loadSceneFile(string path) {
    return parseSceneKdl(readText(path));
}

/// Read and parse a `*.dfscene` from disk, returning exact `SourceSpan`s and parse issues.
SceneKdlParseResult loadSceneFileWithSpans(string path) {
    return parseSceneKdlWithSpans(readText(path), path);
}

/// Parse scene text (`*.dfscene` KDL).
SceneFile parseSceneText(string text) {
    return parseSceneKdl(text);
}

/// Write canonical `.dfscene` KDL to disk.
void saveSceneFile(string path, const ref SceneFile scene) {
    write(path, sceneToKdl(scene));
}

// ---------------------------------------------------------------------------
// Golden & validation tests (also invoked from `dub run --config=test-scene`)
// ---------------------------------------------------------------------------

void runSceneFileGoldenTests() {
    enum golden =
`scene "arena_01"

entity "Sun" pos=(0, 1, 0) {
    mesh "assets/models/crate.asset.json"
    physics static triangleMesh restitution=0.1
}

entity "Lamp" pos=(0, 5, 0) {
    light point color=(1, 0.9, 0.8) intensity=40 range=12 shadows=true
}
`;

    auto a = parseSceneKdl(golden);
    assert(a.meta.name == "arena_01");
    assert(a.meta.units == "meters");
    assert(a.strings.length == 3);
    assert(a.strings[1] == "assets/models/crate.asset.json");
    assert(a.settings.gravity[1] == -9.81f);
    assert(a.settings.iblPreset == "procedural_default");
    assert(a.entities.length == 2);

    assert(a.entities[0].id == 1);
    assert(a.entities[0].hasName && a.entities[0].name == 0);
    assert(a.entities[0].hasVisual && a.entities[0].visual.hasAsset);
    assert(a.entities[0].visual.asset == 1);
    assert(a.entities[0].hasPhysics);
    assert(a.entities[0].physics.shape == "triangleMesh");
    assert(a.entities[0].transform.rot == cast(float[4])[0f, 0f, 0f, 1f]);

    assert(a.entities[1].id == 2);
    assert(a.entities[1].hasLight);
    assert(a.entities[1].light.type == "point");
    assert(a.entities[1].light.castShadows);
    assert(a.entities[1].light.intensity == 40f);

    immutable written = sceneToKdl(a);
    assert(written == golden, "canonical KDL write must match golden exactly");
    assert(sceneToKdl(parseSceneKdl(written)) == golden);

    // Validation: mesh+dynamic
    {
        auto bad = a;
        bad.entities[0].physics.motion = "dynamic";
        auto v = validateScene(bad, false);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.meshDynamicForbidden));
    }

    // Validation: out-of-range PBR float with exact SourceSpan
    {
        auto res = parseSceneKdlWithSpans("scene \"x\"\nentity \"Box\" {\n    material specularRoughness=1.5\n}\n", "test.dfscene");
        assert(res.ok);
        auto v = validateScene(res.scene, false, &res.spans);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.outOfRange && i.span.line == 3));
    }

    // Validation: light UBO overflow
    {
        SceneFile over;
        over.meta.name = "x";
        over.settings = SceneSettingsData.init;
        foreach (i; 0 .. SCENE_MAX_POINT_LIGHTS + 1) {
            SceneEntityData e;
            e.id = cast(uint)(i + 1);
            e.hasLight = true;
            e.light.type = "point";
            over.entities ~= e;
        }
        auto v = validateScene(over, false);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.tooManyPointLights));
    }

    // Shadow budget → warning + clamp
    {
        SceneFile sh;
        sh.meta.name = "x";
        foreach (i; 0 .. SCENE_MAX_POINT_SHADOW_CASTERS + 2) {
            SceneEntityData e;
            e.id = cast(uint)(i + 1);
            e.hasLight = true;
            e.light.type = "point";
            e.light.castShadows = true;
            sh.entities ~= e;
        }
        auto v = validateScene(sh, false);
        assert(v.ok);
        assert(v.warnings.canFind!(i => i.code == SceneValidationCode.shadowBudgetExceeded));
        immutable n = clampShadowBudget(sh);
        assert(n == 2);
        uint still;
        foreach (ref e; sh.entities)
            if (e.hasLight && e.light.castShadows)
                still++;
        assert(still == SCENE_MAX_POINT_SHADOW_CASTERS);
    }

    // Missing asset
    {
        SceneFile miss;
        miss.meta.name = "x";
        miss.strings = ["no/such/asset.asset.json"];
        SceneEntityData e;
        e.id = 1;
        e.hasVisual = true;
        e.visual.hasAsset = true;
        e.visual.asset = 0;
        miss.entities ~= e;
        auto v = validateScene(miss, true);
        assert(!v.ok);
        assert(v.errors.canFind!(i => i.code == SceneValidationCode.missingAsset));
    }

    // OpenPBR material round-trip
    {
        SceneFile opbr;
        opbr.meta.name = "opbr_test";
        SceneEntityData e;
        e.id = 1;
        e.hasMaterial = true;
        e.material.baseColor = [0.2f, 0.4f, 0.8f];
        e.material.baseMetalness = 0.75f;
        e.material.specularRoughness = 0.25f;
        e.material.specularIor = 1.7f;
        e.material.coatWeight = 0.9f;
        e.material.coatRoughness = 0.05f;
        e.material.fuzzWeight = 0.6f;
        e.material.thinFilmWeight = 0.5f;
        e.material.thinFilmThicknessMin = 150.0f;
        e.material.anisotropyRotation = 0.25f;
        e.material.transmissionWeight = 0.85f;
        e.material.transmissionColor = [0.3f, 0.9f, 0.75f];
        e.material.transmissionDepth = 2.0f;
        e.material.transmissionDispersion = 0.5f;
        e.material.transmissionThickness = 0.8f;
        opbr.entities ~= e;
        immutable kdl = sceneToKdl(opbr);
        auto parsed = parseSceneKdl(kdl);
        assert(parsed.entities.length == 1 && parsed.entities[0].hasMaterial);
        assert(parsed.entities[0].material.specularIor == 1.7f);
        assert(parsed.entities[0].material.coatWeight == 0.9f);
        assert(parsed.entities[0].material.fuzzWeight == 0.6f);
        assert(parsed.entities[0].material.thinFilmWeight == 0.5f);
        assert(parsed.entities[0].material.thinFilmThicknessMin == 150.0f);
        assert(parsed.entities[0].material.anisotropyRotation == 0.25f);
        assert(parsed.entities[0].material.transmissionWeight == 0.85f);
        assert(parsed.entities[0].material.transmissionColor[1] == 0.9f);
        assert(parsed.entities[0].material.transmissionDepth == 2.0f);
        assert(parsed.entities[0].material.transmissionDispersion == 0.5f);
        assert(parsed.entities[0].material.transmissionThickness == 0.8f);
        assert(sceneToKdl(parsed) == kdl);
    }
}

@safe unittest {
    runSceneFileGoldenTests();
}

@("sceneFile.fogRoundTrip") unittest {
    SceneFile s;
    s.meta = SceneMeta("f", "meters");
    s.settings.hasFog = true;
    s.settings.fog.color = [0.5f, 0.6f, 0.7f];
    s.settings.fog.density = 0.004f;
    s.settings.fog.heightBase = 10;
    s.settings.fog.heightFalloff = 0.03f;
    s.settings.fog.startDistance = 20;
    s.settings.fog.maxOpacity = 0.9f;

    immutable kdl = sceneToKdl(s);
    auto a = parseSceneKdl(kdl);
    assert(a.settings.hasFog && a.settings.fog.enabled);
    assert(a.settings.fog.density == 0.004f && a.settings.fog.heightBase == 10);
    assert(sceneToKdl(a) == kdl);
}

@("sceneFile.v2ManifestAndPerChunkLights") unittest {
    SceneFile v2;
    v2.schemaVersion = sceneSchemaVersionV2;
    v2.meta = SceneMeta("open_world", "meters");
    v2.strings = ["assets/models/rock.asset.json"];
    v2.hasCellBounds = true;
    v2.cellBounds = SceneCellBounds([-1536, -64, -1536], [1536, 512, 1536]);
    v2.assetLinks ~= SceneAssetLink("0123456789abcdef0123456789abcdef", 0, "model");
    v2.hasChunkManifest = true;
    v2.chunkManifest.cellSize = 256.0f;
    v2.chunkManifest.loadRadius = 512.0f;
    v2.chunkManifest.unloadRadius = 640.0f;
    v2.chunkManifest.chunks ~= SceneChunkDescriptor(
        0, 0, SceneCellBounds([0, -10, 0], [256, 200, 256]),
        "assets/scenes/chunk_0_0.dfscene", "assets/nav/chunk_0_0.navmesh");

    SceneEntityData rock;
    rock.id = 1;
    rock.hasVisual = true;
    rock.visual.hasAsset = true;
    rock.visual.asset = 0;
    rock.visual.hasAssetGuid = true;
    rock.visual.assetGuid = "0123456789abcdef0123456789abcdef";
    v2.entities ~= rock;

    foreach (i; 0 .. 40) {
        SceneEntityData l;
        l.id = cast(uint)(i + 2);
        l.transform.pos = [i < 20 ? 10.0f : 300.0f, 3.0f, 10.0f];
        l.hasLight = true;
        l.light.type = "point";
        v2.entities ~= l;
    }
    auto valOk = validateScene(v2, false);
    assert(valOk.ok, "20 point lights per chunk cell must pass v2 validation");

    SceneFile overChunk = v2;
    foreach (i; 0 .. SCENE_MAX_POINT_LIGHTS - 20 + 1) {
        SceneEntityData l;
        l.id = cast(uint)(100 + i);
        l.transform.pos = [10.0f, 3.0f, 10.0f];
        l.hasLight = true;
        l.light.type = "point";
        overChunk.entities ~= l;
    }
    auto valBad = validateScene(overChunk, false);
    assert(!valBad.ok);
    assert(valBad.errors.canFind!(x => x.code == SceneValidationCode.tooManyPointLights));

    immutable kdl = sceneToKdl(v2);
    auto parsed = parseSceneKdl(kdl);
    assert(parsed.schemaVersion == 2);
    assert(parsed.hasCellBounds);
    assert(parsed.assetLinks.length == 1 && parsed.assetLinks[0].guid == "0123456789abcdef0123456789abcdef");
    assert(parsed.hasChunkManifest && parsed.chunkManifest.chunks.length == 1);
    assert(parsed.chunkManifest.chunks[0].navmeshPath == "assets/nav/chunk_0_0.navmesh");
    assert(parsed.entities[0].visual.hasAssetGuid);
    assert(sceneToKdl(parsed) == kdl);
}

@("scene: parent cycles are rejected")
unittest {
    static SceneFile make(uint[] parents) {
        SceneFile s;
        foreach (i, p; parents) {
            SceneEntityData e;
            e.id = cast(uint) i + 1;
            e.parent = p;
            s.entities ~= e;
        }
        return s;
    }
    auto ok = make([0, 1, 2, 1]);
    assert(validateScene(ok, false).ok);
    auto self = make([1]);
    auto loop = make([0, 4, 2, 3]);
    foreach (bad; [self, loop]) {
        auto v = validateScene(bad, false);
        assert(v.errors.length == 1 && v.errors[0].code == SceneValidationCode.parentCycle);
    }
}
