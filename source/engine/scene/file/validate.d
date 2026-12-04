/// Scene-level validation and shadow-budget clamping for `SceneFile`.
module engine.scene.file.validate;

import std.conv : to;
import std.file : exists;
import std.math : floor;

import engine.graphics.arch_shape_spec : ArchShapeSpec, isProcShapeUri, parseArchShapeUri;
import engine.reflect.schema : SchemaTable, validateChoice, validateCustomComponentJson;
import engine.scene.file.types;
import engine.scene.file.validate_fields;
import engine.scene.lighting_presets : LightingPreset, lightingPresetByName;
import engine.scene.scene_kdl : SceneSourceMap;

@safe:

/// Validate light UBO limits, mesh+dynamic, string indices, missing assets,
/// parent references, reflection-driven `@range` / `@choices` constraints,
/// and shadow-caster budget (budget overflow -> warning).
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
