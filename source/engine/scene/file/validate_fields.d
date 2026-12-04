/// Field-level and graph validation helpers for `validateScene`.
module engine.scene.file.validate_fields;

import std.conv : to;

import engine.graphics.material_params : MaterialParams;
import engine.graphics.material_presets : materialPresetByName;
import engine.reflect.schema : SchemaTable, validateChoice, validateFloatRange, validateVecRange;
import engine.scene.file.types;
import engine.scene.kdl : SourceSpan;
import engine.scene.scene_kdl : SceneSourceMap;

@safe:

package(engine.scene) SourceSpan lookupEntitySpan(
    scope const(SceneSourceMap)* spans,
    uint entityId,
    string propKey = ""
) @trusted {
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

package(engine.scene) bool isValidPresetId(string s) pure nothrow @nogc {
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

package(engine.scene) void checkParentCycles(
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

package(engine.scene) void checkFloatField(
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

package(engine.scene) void checkVec3Field(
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

package(engine.scene) void checkChoiceField(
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

package(engine.scene) void validateFogData(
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

package(engine.scene) void validateMaterialData(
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

package(engine.scene) void validatePhysicsData(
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

package(engine.scene) void validateLightData(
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

package(engine.scene) void checkStringIndex(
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
