/// Data model, reflection schema, and validation types for `*.dfscene` files.
module engine.scene.file.types;

import std.json : JSONValue;

import engine.reflect.attrs : attrRange = range, choices;
import engine.reflect.schema : describeStructSchema, SchemaTable;
import engine.scene.kdl : SourceSpan;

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
